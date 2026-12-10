import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:livekit_client/livekit_client.dart' as lk;
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';

import '../../app/theme/aur_colors.dart';
import '../../app/theme/aur_type.dart';
import '../../core/app_controller.dart';
import '../../core/aurel_api_client.dart';
import '../../core/aurel_languages.dart';
import '../../core/models.dart';
import '../../shared/widgets/aur_background.dart';
import '../../shared/widgets/aur_buttons.dart';
import '../../shared/widgets/aur_common.dart';
import '../../shared/widgets/aur_orb.dart';
import '../../shared/widgets/aur_waveform.dart';
import 'voice_lifecycle.dart';

class LiveVoiceSessionScreen extends StatefulWidget {
  const LiveVoiceSessionScreen({super.key});

  @override
  State<LiveVoiceSessionScreen> createState() => _LiveVoiceSessionScreenState();
}

class _LiveVoiceSessionScreenState extends State<LiveVoiceSessionScreen>
    with WidgetsBindingObserver {
  late final AppController _app;
  late final VoiceLifecycle _lifecycle;
  final InterruptionGate _interruptionGate = InterruptionGate();
  final PlaybackSettleGate _playbackSettle = PlaybackSettleGate();

  AurelApiClient? _api;
  lk.Session? _session;
  lk.EventsListener<lk.RoomEvent>? _roomListener;
  lk.SessionError? _lastSessionError;

  String? _sessionId;
  String? _roomName;
  String _error = '';
  String _languageNotice = '';
  String _conversationLanguage = 'en-IN';
  bool _muted = false;
  bool _ending = false;
  bool _starting = false;
  bool _tearingDown = false;
  bool _recoveryInFlight = false;
  bool _manualInterruptPending = false;
  bool _agentSpeaking = false;
  Future<void>? _teardownFuture;
  bool _localSpeaking = false;
  bool _showTranscript = true;
  int _seconds = 0;
  int _recoveryAttempts = 0;
  int _startEpoch = 0;
  VoiceFailureKind _errorKind = VoiceFailureKind.unknown;

  static const VoiceStartupBudget _startupBudget = VoiceStartupBudget();

  Timer? _timer;
  Timer? _candidateTimer;
  Timer? _candidateVerdictTimer;
  Timer? _recoveryTimer;
  Timer? _interruptWatchdog;
  Timer? _startupWatchdog;
  Timer? _agentJoinTimer;
  Timer? _micResumeTimer;

  bool get _agentReady {
    final session = _session;
    if (session == null) return false;
    return session.agent.agentState != null ||
        session.room.agentParticipants.isNotEmpty;
  }

  VoicePhase get _phase => _lifecycle.phase;

  @override
  void initState() {
    super.initState();
    _app = context.read<AppController>();
    _lifecycle = VoiceLifecycle(
      onTransition: (from, to, reason) {
        debugPrint('[aurel.voice] ${from.name} -> ${to.name} ($reason)');
        if (mounted) setState(() {});
      },
    );
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => _start());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    _candidateTimer?.cancel();
    _candidateVerdictTimer?.cancel();
    _recoveryTimer?.cancel();
    _interruptWatchdog?.cancel();
    _startupWatchdog?.cancel();
    _agentJoinTimer?.cancel();
    _micResumeTimer?.cancel();
    _playbackSettle.dispose();
    final listener = _roomListener;
    _roomListener = null;
    if (listener != null) unawaited(listener.dispose());
    final session = _session;
    _session = null;
    session?.removeListener(_onSessionChanged);
    if (session != null) {
      unawaited(() async {
        try {
          await session.end().timeout(const Duration(seconds: 3));
        } catch (_) {}
      }());
    }
    final sid = _sessionId;
    final api = _api;
    _sessionId = null;
    if (sid != null && api != null) {
      unawaited(() async {
        try {
          final usage = await api.endVoiceSession(sid);
          if (usage != null) _app.applyAurelUsage(usage);
        } catch (_) {}
      }());
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || _ending || _session == null) {
      return;
    }
    final room = _session!.room;
    if (room.connectionState == lk.ConnectionState.disconnected) {
      _scheduleRecovery('App resumed with no room connection');
    } else {
      unawaited(_applyMicState());
      _syncFromSession();
    }
  }

  Future<bool> _ensureAudioPermissions() async {
    if (kIsWeb) return true;
    try {
      final current = await Permission.microphone.status;
      final micGranted =
          current.isGranted ||
          (await Permission.microphone.request()).isGranted;
      if (micGranted && defaultTargetPlatform == TargetPlatform.android) {
        // Needed on Android 12+ so the WebRTC audio switch can hand routing to
        // a connected Bluetooth headset. Do not fail the session if the user
        // declines; the phone microphone/speaker still work.
        try {
          if (!await Permission.bluetoothConnect.isGranted) {
            await Permission.bluetoothConnect.request();
          }
        } catch (_) {}
      }
      return micGranted;
    } catch (_) {
      return false;
    }
  }

  Future<void> _start({bool recovering = false}) async {
    if (!mounted || _ending || _starting) return;
    _starting = true;
    final epoch = ++_startEpoch;
    _startupWatchdog?.cancel();
    _startupWatchdog = Timer(_startupBudget.total, () {
      if (!mounted || epoch != _startEpoch) return;
      if (_phase == VoicePhase.connecting || _phase == VoicePhase.recovering) {
        _fail(
          'The live session did not open within '
          '${_startupBudget.total.inSeconds} seconds. Check the backend and '
          'network, then retry.',
          kind: VoiceFailureKind.timedOut,
        );
      }
    });
    try {
      await _startInner(recovering: recovering, epoch: epoch);
    } finally {
      if (epoch == _startEpoch) {
        _starting = false;
      }
    }
  }

  Future<void> _startInner({
    required bool recovering,
    required int epoch,
  }) async {
    if (!mounted || _ending) return;
    if (recovering) {
      _lifecycle.beginRecovery('Reconnecting the live audio session');
    } else {
      _muted = false;
      _seconds = 0;
      _recoveryAttempts = 0;
      _languageNotice = '';
      _error = '';
      _errorKind = VoiceFailureKind.unknown;
      _lifecycle.start();
    }
    _playbackSettle.cancel();
    _candidateTimer?.cancel();
    _candidateVerdictTimer?.cancel();
    _recoveryTimer?.cancel();
    _agentJoinTimer?.cancel();

    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      if (_phase != VoicePhase.error && _phase != VoicePhase.ended) {
        setState(() => _seconds++);
      }
    });

    final mic = await _ensureAudioPermissions();
    if (!mounted || epoch != _startEpoch) return;
    if (!mic) {
      _fail(
        'Microphone access is required for a live conversation. '
        'Allow it in Settings and retry.',
        kind: VoiceFailureKind.microphoneDenied,
      );
      return;
    }
    if (await _app.deviceService.isCallActive()) {
      if (!mounted || epoch != _startEpoch) return;
      _fail(
        'A phone call is active. End the call before starting a live conversation.',
        kind: VoiceFailureKind.audioRoute,
      );
      return;
    }

    // LiveKit owns the communication audio session here: it requests focus,
    // sets MODE_IN_COMMUNICATION and routes to a connected Bluetooth headset
    // before falling back to the phone speaker. Requesting focus from our own
    // diagnostics plugin first can block that hand-off, so leave it alone.

    await _disposeSession(endRemote: true);
    if (!mounted || _ending || epoch != _startEpoch) return;

    final requestedLanguage = AurelLanguages.code(_app.settings.language);
    _conversationLanguage = requestedLanguage;
    final startup = Stopwatch()..start();
    var stage = VoiceStartStage.token;
    lk.Session? session;

    try {
      debugPrint('[aurel.voice] start attempt=$epoch stage=token');
      final token = await (() async {
        final api = await _app.apiForRequest();
        _api = api;
        return api.fetchVoiceToken(language: requestedLanguage);
      })().timeout(_startupBudget.token);
      _lastSessionError = null;
      if (!mounted || _ending || epoch != _startEpoch) return;
      if (token.usage != null) _app.applyAurelUsage(token.usage!);
      _sessionId = token.sessionId;
      _roomName = token.room;
      final effective = AurelLanguages.supportsCode(token.language)
          ? token.language
          : requestedLanguage;
      _conversationLanguage = effective;
      _languageNotice = effective == requestedLanguage
          ? ''
          : 'Live voice is using ${AurelLanguages.name(effective)}.';
      debugPrint(
        '[aurel.voice] start token ok in ${startup.elapsedMilliseconds}ms',
      );

      stage = VoiceStartStage.room;
      final room = lk.Room(
        roomOptions: const lk.RoomOptions(
          defaultAudioCaptureOptions: lk.AudioCaptureOptions(
            echoCancellation: true,
            noiseSuppression: true,
            autoGainControl: true,
            highPassFilter: true,
            voiceIsolation: true,
            typingNoiseDetection: true,
          ),
        ),
      );
      final created = lk.Session.fromConfigurableTokenSource(
        lk.CustomTokenSource((options) async {
          return lk.TokenSourceResponse(
            serverUrl: token.url,
            participantToken: token.token,
            participantName: 'AUREL listener',
            roomName: token.room,
          );
        }),
        options: lk.SessionOptions(
          room: room,
          preConnectAudio: false,
          agentConnectTimeout: const Duration(seconds: 15),
        ),
      );
      session = created;
      _session = created;
      created.addListener(_onSessionChanged);
      debugPrint('[aurel.voice] start attempt=$epoch stage=room');
      await created.start().timeout(_startupBudget.room);
      if (!mounted || _ending || epoch != _startEpoch) {
        await _closeLocalSession(created);
        return;
      }
      debugPrint(
        '[aurel.voice] start room ok in ${startup.elapsedMilliseconds}ms',
      );

      stage = VoiceStartStage.audio;
      _agentJoinTimer?.cancel();
      if (!_agentReady) {
        _agentJoinTimer = Timer(_startupBudget.agentJoin, () {
          if (!mounted || epoch != _startEpoch || _ending) return;
          if (!_agentReady &&
              (_phase == VoicePhase.connecting ||
                  _phase == VoicePhase.recovering)) {
            _fail(
              'The room opened, but the AUREL voice agent did not join. '
              'Start the backend agent and retry.',
              kind: VoiceFailureKind.agentUnavailable,
            );
          }
        });
      }
      await created.room.startAudio().timeout(_startupBudget.audio);
      if (!mounted || _ending || epoch != _startEpoch) {
        await _closeLocalSession(created);
        return;
      }
      _bindRoom(created.room);
      await _applyMicState(failFast: true);
      if (!mounted || _ending || epoch != _startEpoch) {
        await _closeLocalSession(created);
        return;
      }
      debugPrint(
        '[aurel.voice] start audio ok in ${startup.elapsedMilliseconds}ms '
        'agentReady=$_agentReady',
      );
      _onSessionChanged();
    } catch (error) {
      if (!mounted || _ending || epoch != _startEpoch) {
        if (session != null) await _closeLocalSession(session);
        return;
      }
      final roomConnected =
          session?.room.connectionState == lk.ConnectionState.connected;
      final agentJoined = _agentReady;
      final failure = classifyVoiceStartFailure(
        stage: stage,
        timedOut: error is TimeoutException,
        roomConnected: roomConnected,
        agentJoined: agentJoined,
        apiCode: error is AurelApiException ? error.code : null,
        apiMessage: error is AurelApiException ? error.message : null,
      );
      debugPrint(
        '[aurel.voice] start failed stage=${stage.name} '
        'in ${startup.elapsedMilliseconds}ms kind=${failure.kind.name}',
      );
      if (recovering && _recoveryAttempts < 3) {
        await _disposeSession(endRemote: true);
        if (!mounted || _ending || epoch != _startEpoch) return;
        _lifecycle.beginRecovery('Retrying the live audio session');
        _ensureRecoveryTimer();
        return;
      }
      // Surface the typed error immediately. _fail also starts teardown in the
      // background, so a slow /voice/end call cannot hold the spinner open.
      _fail(failure.message, kind: failure.kind);
    }
  }

  Future<void> _closeLocalSession(lk.Session session) async {
    try {
      session.removeListener(_onSessionChanged);
    } catch (_) {}
    try {
      await session.end().timeout(const Duration(seconds: 4));
    } catch (_) {}
  }

  void _bindRoom(lk.Room room) {
    final listener = _roomListener;
    if (listener != null) unawaited(listener.dispose());
    final next = room.createListener();
    _roomListener = next;
    next.listen(_onRoomEvent);
  }

  void _onRoomEvent(lk.RoomEvent event) {
    if (_tearingDown || _ending) return;
    if (event is lk.RoomReconnectingEvent) {
      _scheduleRecovery('Network changed; reconnecting');
      return;
    }
    if (event is lk.RoomReconnectedEvent) {
      _recoveryTimer?.cancel();
      _recoveryAttempts = 0;
      _lastSessionError = null;
      final room = _session?.room;
      if (room == null) return;
      if (room.agentParticipants.isEmpty) {
        _scheduleRecovery('Voice agent is rejoining');
      } else {
        unawaited(_applyMicState());
        _syncFromSession();
      }
      return;
    }
    if (event is lk.RoomDisconnectedEvent) {
      _scheduleRecovery('Voice room disconnected');
      return;
    }
    if (event is lk.ParticipantDisconnectedEvent) {
      if (event.participant.kind == lk.ParticipantKind.AGENT) {
        _scheduleRecovery('Voice agent disconnected');
      }
      return;
    }
    if (event is lk.ActiveSpeakersChangedEvent) {
      _onActiveSpeakers(event.speakers);
      return;
    }
    if (event is lk.ParticipantAttributesChanged) {
      if (event.participant.kind == lk.ParticipantKind.AGENT) {
        final language = event.attributes['aurel.language'];
        if (language != null && AurelLanguages.supportsCode(language)) {
          if (mounted) setState(() => _conversationLanguage = language);
        }
      }
      return;
    }
    if (event is lk.TrackSubscribedEvent) {
      if (event.participant.kind == lk.ParticipantKind.AGENT &&
          event.track is lk.RemoteAudioTrack) {
        unawaited(_restoreAgentPlayback());
      }
    }
  }

  void _onActiveSpeakers(List<lk.Participant> speakers) {
    final session = _session;
    if (session == null ||
        session.room.connectionState != lk.ConnectionState.connected) {
      return;
    }
    final local = session.room.localParticipant;
    if (local == null) return;
    final localActive = speakers.any(
      (participant) => participant.identity == local.identity,
    );
    if (!localActive) {
      final wasLocalSpeaking = _localSpeaking;
      _localSpeaking = false;
      _candidateTimer?.cancel();
      _candidateTimer = null;
      _interruptionGate.reset();
      if (wasLocalSpeaking) {
        if (_phase == VoicePhase.interruptionCandidate) {
          _scheduleCandidateVerdict();
        } else if (_phase == VoicePhase.speechDetected) {
          _lifecycle.userSpeechEnded();
        }
      }
      return;
    }

    _localSpeaking = true;
    _candidateVerdictTimer?.cancel();
    _candidateVerdictTimer = null;
    // The mic is intentionally closed while AUREL speaks. Ignore residual
    // level events instead of showing a barge-in candidate that cannot be used.
    if (_agentSpeaking) return;
    _interruptionGate.update(
      speaking: true,
      audioLevel: local.audioLevel,
      now: DateTime.now(),
    );

    if (_phase == VoicePhase.listening ||
        _phase == VoicePhase.resumingListening) {
      _lifecycle.userSpeechStarted();
      return;
    }
    if (_phase != VoicePhase.speaking || _candidateTimer != null) return;

    // The confirmation window is deliberately longer than a click, a key tap
    // or a single background word. The agent's adaptive interruption detector
    // remains the final authority; this only mirrors a likely barge-in in the
    // UI and never sends an interrupt on its own.
    _candidateTimer = Timer(_interruptionGate.minSpeech, () {
      _candidateTimer = null;
      if (!mounted || !_localSpeaking || !_interruptionGateReady(local)) {
        return;
      }
      if (_phase != VoicePhase.speaking) return;
      debugPrint('[aurel.voice] interruption candidate confirmed');
      _lifecycle.userSpeechStarted();
    });
  }

  bool _interruptionGateReady(lk.LocalParticipant local) {
    return _interruptionGate.update(
      speaking: true,
      audioLevel: local.audioLevel,
      now: DateTime.now(),
    );
  }

  void _scheduleCandidateVerdict() {
    _candidateVerdictTimer?.cancel();
    _candidateVerdictTimer = Timer(const Duration(milliseconds: 1200), () {
      if (!mounted) return;
      if (_phase == VoicePhase.interruptionCandidate) {
        debugPrint('[aurel.voice] no barge-in verdict; treating as noise');
        _lifecycle.interruptionCandidateRejected();
      }
    });
  }

  void _onSessionChanged() {
    if (!mounted || _session == null || _tearingDown) return;
    final session = _session!;
    final sessionError = session.error;
    if (sessionError != null && !identical(sessionError, _lastSessionError)) {
      _lastSessionError = sessionError;
      if (sessionError.kind == lk.SessionErrorKind.connection) {
        _scheduleRecovery(sessionError.message);
        return;
      }
      debugPrint(
        '[aurel.voice] non-fatal session error: ${sessionError.message}',
      );
    }
    final connected = session.connectionState == lk.ConnectionState.connected;
    if (!connected) {
      if (_starting ||
          session.connectionState == lk.ConnectionState.connecting) {
        // A session that is still opening is not a dropped session. Treating
        // the normal connect phase as a failure used to create a second room
        // while the first agent was already greeting.
        setState(() {});
        return;
      }
      if (session.connectionState == lk.ConnectionState.reconnecting) {
        _scheduleRecovery('Reconnecting the voice room');
      } else if (!_ending) {
        _scheduleRecovery('Voice room is disconnected');
      }
      return;
    }

    final agentState = session.agent.agentState;
    if (agentState == null) {
      setState(() {});
      return;
    }
    _agentJoinTimer?.cancel();

    final speaking =
        agentState == lk.AgentState.speaking && !_manualInterruptPending;
    if (speaking != _agentSpeaking) {
      _agentSpeaking = speaking;
      _micResumeTimer?.cancel();
      if (speaking) {
        unawaited(_applyMicState());
      } else {
        // A short tail guard keeps the last few buffered TTS frames out of STT
        // after the agent's state flips to listening.
        _micResumeTimer = Timer(const Duration(milliseconds: 450), () {
          if (mounted && !_agentSpeaking) unawaited(_applyMicState());
        });
      }
    }

    if (_manualInterruptPending) {
      if (agentState == lk.AgentState.speaking) {
        // The agent state attribute can still say "speaking" for a few
        // hundred milliseconds after an interrupt request. Keep local
        // playback gated until the server acknowledges the stop.
        setState(() {});
        return;
      }
      _manualInterruptPending = false;
    }

    if (_phase == VoicePhase.recovering) {
      _recoveryAttempts = 0;
      _recoveryTimer?.cancel();
      if (agentState == lk.AgentState.idle) {
        _lifecycle.recoverySucceeded(muted: _muted);
        setState(() {});
        return;
      }
    }
    _lifecycle.applyAgentTurn(
      _mapAgentState(agentState),
      connected: true,
      hasConversation: session.messages.isNotEmpty,
    );
    if (_phase == VoicePhase.speaking) {
      _candidateVerdictTimer?.cancel();
      unawaited(_restoreAgentPlayback());
    }
    if (_phase == VoicePhase.resumingListening) {
      _playbackSettle.schedule(() {
        if (!mounted) return;
        _lifecycle.playbackSettled();
        unawaited(_restoreAgentPlayback());
      });
    }
    if (_phase != VoicePhase.connecting && _phase != VoicePhase.recovering) {
      _startupWatchdog?.cancel();
      _agentJoinTimer?.cancel();
    }
    setState(() {});
  }

  void _syncFromSession() {
    if (!mounted) return;
    _onSessionChanged();
  }

  VoiceAgentTurn _mapAgentState(lk.AgentState state) => switch (state) {
    lk.AgentState.initializing => VoiceAgentTurn.initializing,
    lk.AgentState.idle => VoiceAgentTurn.idle,
    lk.AgentState.listening => VoiceAgentTurn.listening,
    lk.AgentState.thinking => VoiceAgentTurn.thinking,
    lk.AgentState.speaking => VoiceAgentTurn.speaking,
  };

  void _scheduleRecovery(String reason) {
    if (_ending || _starting || _tearingDown || !mounted) return;
    if (_phase == VoicePhase.error || _phase == VoicePhase.ended) return;
    if (_phase != VoicePhase.recovering) {
      debugPrint('[aurel.voice] recovery: $reason');
      _manualInterruptPending = false;
      _candidateTimer?.cancel();
      _candidateVerdictTimer?.cancel();
      _interruptWatchdog?.cancel();
      _playbackSettle.cancel();
      _interruptionGate.reset();
      _localSpeaking = false;
      _error = '';
      _lifecycle.beginRecovery(reason);
      unawaited(_silenceAgentPlayback());
    }
    _ensureRecoveryTimer();
  }

  void _ensureRecoveryTimer() {
    _recoveryTimer?.cancel();
    final connection = _session?.room.connectionState;
    final delay = connection == lk.ConnectionState.reconnecting
        ? const Duration(seconds: 9)
        : Duration(milliseconds: 700 * (1 << _recoveryAttempts.clamp(0, 3)));
    _recoveryTimer = Timer(delay, () => unawaited(_recoverNow()));
  }

  Future<void> _recoverNow() async {
    if (_ending || !mounted || _phase == VoicePhase.error) return;
    final session = _session;
    final room = session?.room;
    if (room != null &&
        room.connectionState == lk.ConnectionState.connected &&
        room.agentParticipants.isNotEmpty) {
      _recoveryAttempts = 0;
      await _applyMicState();
      _syncFromSession();
      return;
    }
    if (_recoveryInFlight) return;
    if (_starting) {
      // Another start owns the state machine. Try again after its own
      // watchdog or failure path has had time to settle.
      _ensureRecoveryTimer();
      return;
    }
    _recoveryAttempts += 1;
    if (_recoveryAttempts > 3) {
      _fail(
        'The live session could not reconnect after three attempts. '
        'Check your network and retry.',
        kind: VoiceFailureKind.timedOut,
      );
      return;
    }
    _recoveryInFlight = true;
    try {
      await _start(recovering: true);
    } finally {
      _recoveryInFlight = false;
    }
  }

  Future<void> _disposeSession({required bool endRemote}) {
    final pending = _teardownFuture;
    if (pending != null) return pending;
    final future = _disposeSessionInner(endRemote: endRemote);
    _teardownFuture = future;
    return future.whenComplete(() {
      if (identical(_teardownFuture, future)) _teardownFuture = null;
    });
  }

  Future<void> _disposeSessionInner({required bool endRemote}) async {
    _tearingDown = true;
    _agentJoinTimer?.cancel();
    _agentJoinTimer = null;
    // Capture identity and credentials before any await so a fast retry cannot
    // cause the old teardown to end the new backend session.
    final session = _session;
    final sid = _sessionId;
    final api = _api;
    _session = null;
    _sessionId = null;
    try {
      _playbackSettle.cancel();
      _candidateTimer?.cancel();
      _candidateVerdictTimer?.cancel();
      final listener = _roomListener;
      _roomListener = null;
      if (listener != null) {
        try {
          await listener.dispose();
        } catch (_) {}
      }
      session?.removeListener(_onSessionChanged);
      if (session != null) {
        try {
          await session.end().timeout(const Duration(seconds: 4));
        } catch (_) {}
      }
      if (endRemote && sid != null && api != null) {
        try {
          final usage = await api.endVoiceSession(sid);
          if (usage != null) _app.applyAurelUsage(usage);
        } catch (_) {}
      }
    } finally {
      _tearingDown = false;
    }
  }

  void _fail(
    String message, {
    VoiceFailureKind kind = VoiceFailureKind.unknown,
  }) {
    _startEpoch++;
    _starting = false;
    _recoveryInFlight = false;
    _timer?.cancel();
    _recoveryTimer?.cancel();
    _candidateTimer?.cancel();
    _candidateVerdictTimer?.cancel();
    _interruptWatchdog?.cancel();
    _startupWatchdog?.cancel();
    _agentJoinTimer?.cancel();
    _manualInterruptPending = false;
    _playbackSettle.cancel();
    _errorKind = kind;
    _lifecycle.fail(message);
    if (mounted) setState(() => _error = message);
    unawaited(_disposeSession(endRemote: true));
  }

  Future<void> _applyMicState({bool failFast = false}) async {
    final session = _session;
    if (session == null) return;
    final room = session.room;
    if (room.connectionState != lk.ConnectionState.connected) return;
    final local = room.localParticipant;
    if (local == null) return;
    // The microphone track is closed for the whole spoken answer. That is the
    // strongest echo guard: the agent cannot transcribe its own TTS, so a
    // single answer can never become a second phantom turn. The explicit
    // Interrupt button opens the mic again when the listener wants to talk.
    final shouldEnable = !_muted && !_agentSpeaking;
    try {
      await local.setMicrophoneEnabled(shouldEnable);
      debugPrint('[aurel.voice] microphone enabled=$shouldEnable');
    } catch (error) {
      debugPrint('[aurel.voice] could not set microphone state: $error');
      if (failFast) {
        throw StateError('The microphone could not be enabled.');
      }
      if (!mounted) return;
      setState(() {
        _muted = false;
        _lifecycle.setMuted(false);
      });
    }
  }

  Future<void> _silenceAgentPlayback() async {
    final track = _session?.agent.audioTrack;
    if (track == null) return;
    try {
      await track.disable();
      debugPrint('[aurel.voice] local playback gate closed');
    } catch (error) {
      debugPrint('[aurel.voice] could not close playback gate: $error');
    }
  }

  Future<void> _restoreAgentPlayback() async {
    final track = _session?.agent.audioTrack;
    if (track == null) return;
    try {
      await track.enable();
    } catch (error) {
      debugPrint('[aurel.voice] could not open playback gate: $error');
    }
  }

  Future<void> _toggleMute() async {
    final session = _session;
    if (session == null) return;
    // User mute and the automatic speaking gate are separate. Unmuting while
    // AUREL is still speaking keeps the track closed until playback settles.
    final next = !_muted;
    setState(() {
      _muted = next;
      _lifecycle.setMuted(next);
    });
    try {
      await _applyMicState();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _muted = !next;
        _lifecycle.setMuted(!next);
      });
    }
  }

  Future<void> _interrupt() async {
    final session = _session;
    if (session == null) return;
    if (_phase != VoicePhase.speaking &&
        _phase != VoicePhase.interruptionCandidate &&
        _phase != VoicePhase.generatingResponse) {
      return;
    }
    _candidateTimer?.cancel();
    _candidateVerdictTimer?.cancel();
    _manualInterruptPending = true;
    _lifecycle.manualInterrupt();
    await _silenceAgentPlayback();
    if (!mounted) return;
    setState(() {});

    _interruptWatchdog?.cancel();
    _interruptWatchdog = Timer(const Duration(milliseconds: 2800), () {
      if (!mounted) return;
      final agentState = _session?.agent.agentState;
      if (_manualInterruptPending &&
          _phase == VoicePhase.interrupted &&
          agentState == lk.AgentState.speaking) {
        debugPrint('[aurel.voice] interrupt did not reach the agent');
        _manualInterruptPending = false;
        _agentSpeaking = true;
        unawaited(_applyMicState());
        _lifecycle.applyAgentTurn(
          VoiceAgentTurn.speaking,
          connected: true,
          hasConversation: true,
        );
        unawaited(_restoreAgentPlayback());
        showAurToast(
          context,
          'AUREL did not stop. Try interrupting again.',
          icon: Icons.error_outline_rounded,
        );
      }
    });

    try {
      await session.room.localParticipant?.publishData(
        utf8.encode(jsonEncode({'type': 'interrupt'})),
        reliable: true,
        topic: 'aurel.control',
      );
      // The user explicitly took the floor. Open the mic now instead of
      // waiting for the agent attribute to catch up; the playback gate below
      // already silenced the local TTS track.
      _agentSpeaking = false;
      _micResumeTimer?.cancel();
      _micResumeTimer = Timer(const Duration(milliseconds: 180), () {
        if (mounted && !_agentSpeaking) unawaited(_applyMicState());
      });
      if (mounted) {
        showAurToast(
          context,
          'Interrupt sent',
          icon: Icons.stop_circle_outlined,
        );
      }
    } catch (_) {
      _manualInterruptPending = false;
      if (mounted) {
        _agentSpeaking = true;
        unawaited(_applyMicState());
        _lifecycle.applyAgentTurn(
          VoiceAgentTurn.speaking,
          connected: true,
          hasConversation: true,
        );
        unawaited(_restoreAgentPlayback());
        showAurToast(
          context,
          'Could not interrupt the agent',
          icon: Icons.error_outline_rounded,
        );
      }
    }
  }

  Future<void> _pickLanguage() async {
    final session = _session;
    final current = _conversationLanguage;
    await showAurSheet<void>(
      context: context,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Spoken language', style: AurType.display(context, size: 30)),
          const SizedBox(height: 8),
          Text(
            session == null
                ? 'The selected language is saved for the next live session.'
                : 'Switching language updates AUREL’s speech recognition and voice '
                      'for this session. The conversation language never changes by itself.',
            style: AurType.sansStyle(
              context,
              size: 11.5,
              color: context.aur.inkMuted,
              height: 1.5,
            ),
          ),
          const SizedBox(height: 16),
          ...AurelLanguages.supported.map((language) {
            final selected = language.code == current;
            return Padding(
              padding: const EdgeInsets.only(bottom: 7),
              child: AurCard(
                onTap: () {
                  Navigator.of(context).pop();
                  unawaited(_switchLanguage(language.code));
                },
                padding: const EdgeInsets.symmetric(
                  horizontal: 15,
                  vertical: 13,
                ),
                color: selected
                    ? context.aur.brass.withValues(alpha: 0.08)
                    : null,
                borderColor: selected
                    ? context.aur.brass.withValues(alpha: 0.3)
                    : null,
                child: Row(
                  children: [
                    Text(
                      language.name,
                      style: AurType.sansStyle(
                        context,
                        size: 13,
                        weight: selected ? FontWeight.w600 : FontWeight.w400,
                        color: selected
                            ? context.aur.brassText
                            : context.aur.ink,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      language.code,
                      style: AurType.monoStyle(
                        context,
                        size: 8,
                        color: context.aur.inkFaint,
                      ),
                    ),
                    if (selected) ...[
                      const SizedBox(width: 8),
                      Icon(
                        Icons.check_rounded,
                        size: 16,
                        color: context.aur.brass,
                      ),
                    ],
                  ],
                ),
              ),
            );
          }),
        ],
      ),
    );
  }

  Future<void> _switchLanguage(String code) async {
    if (!AurelLanguages.supportsCode(code) || code == _conversationLanguage) {
      return;
    }
    final previous = _conversationLanguage;
    _app.updateSettings(_app.settings.copyWith(language: code));
    setState(() {
      _conversationLanguage = code;
      _languageNotice = '';
    });
    final session = _session;
    if (session == null) return;
    if (_phase == VoicePhase.speaking ||
        _phase == VoicePhase.interruptionCandidate) {
      _lifecycle.manualInterrupt();
      await _silenceAgentPlayback();
    }
    try {
      await session.room.localParticipant?.publishData(
        utf8.encode(jsonEncode({'type': 'set_language', 'language': code})),
        reliable: true,
        topic: 'aurel.control',
      );
      if (mounted) {
        showAurToast(
          context,
          'Language: ${AurelLanguages.name(code)}',
          icon: Icons.translate_rounded,
        );
      }
    } catch (_) {
      _app.updateSettings(_app.settings.copyWith(language: previous));
      if (mounted) {
        setState(() {
          _conversationLanguage = previous;
        });
        showAurToast(
          context,
          'Could not change the spoken language',
          icon: Icons.error_outline_rounded,
        );
      }
    }
  }

  Future<void> _openTypedFallback() async {
    final controller = TextEditingController();
    await showAurSheet<void>(
      context: context,
      child: StatefulBuilder(
        builder: (context, setSheetState) {
          final aur = context.aur;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Type to AUREL', style: AurType.display(context, size: 30)),
              const SizedBox(height: 8),
              Text(
                'Your text goes to the same live session. AUREL will answer with voice.',
                style: AurType.sansStyle(
                  context,
                  size: 12,
                  color: aur.inkMuted,
                  height: 1.5,
                ),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: controller,
                autofocus: true,
                minLines: 2,
                maxLines: 4,
                style: AurType.sansStyle(context, size: 14),
                decoration: const InputDecoration(
                  hintText: 'What do you want to say?',
                ),
                onChanged: (_) => setSheetState(() {}),
              ),
              const SizedBox(height: 16),
              AurButton(
                label: 'Send',
                icon: Icons.arrow_upward_rounded,
                enabled: controller.text.trim().isNotEmpty && _session != null,
                onTap: () async {
                  final text = controller.text.trim();
                  if (text.isEmpty || _session == null) return;
                  Navigator.of(context).pop();
                  try {
                    await _session!.sendText(text);
                  } catch (_) {}
                },
                expand: true,
              ),
            ],
          );
        },
      ),
    );
    controller.dispose();
  }

  Future<void> _endSession() async {
    if (_ending) return;
    final wasLive = _lifecycle.isLive || _phase == VoicePhase.muted;
    final duration = formatDuration(Duration(seconds: _seconds));
    final turns = _turns;
    _ending = true;
    _manualInterruptPending = false;
    _timer?.cancel();
    _candidateTimer?.cancel();
    _candidateVerdictTimer?.cancel();
    _recoveryTimer?.cancel();
    _interruptWatchdog?.cancel();
    _startupWatchdog?.cancel();
    _agentJoinTimer?.cancel();
    _lifecycle.end();
    await _disposeSession(endRemote: true);
    if (!mounted) return;
    if (!wasLive) {
      // A failed or cancelled connection never became a real session. Do not
      // show a summary that implies audio was exchanged.
      context.pop();
      return;
    }

    setState(() {});
    await showAurSheet<void>(
      context: context,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: context.aur.brass.withValues(alpha: 0.12),
                ),
                child: Icon(
                  Icons.check_rounded,
                  size: 19,
                  color: context.aur.brass,
                ),
              ),
              const SizedBox(width: 12),
              Text('Session ended', style: AurType.display(context, size: 31)),
            ],
          ),
          const SizedBox(height: 16),
          Text(
            'The microphone was released. This was a real live session using LiveKit and Sarvam.',
            style: AurType.sansStyle(
              context,
              size: 12.5,
              color: context.aur.inkMuted,
              height: 1.5,
            ),
          ),
          const SizedBox(height: 18),
          AurCard(
            padding: const EdgeInsets.all(15),
            child: Row(
              children: [
                _Metric(label: 'Duration', value: duration),
                Container(width: 1, height: 32, color: context.aur.hairline),
                _Metric(label: 'Turns', value: '$turns'),
                Container(width: 1, height: 32, color: context.aur.hairline),
                _Metric(label: 'Room', value: _roomName == null ? '—' : 'Live'),
              ],
            ),
          ),
          const SizedBox(height: 16),
          AurButton(
            label: 'Done',
            onTap: () => Navigator.of(context).pop(),
            expand: true,
          ),
        ],
      ),
    );
    if (mounted) context.pop();
  }

  List<_TranscriptLine> get _transcriptLines {
    final session = _session;
    if (session == null) return const [];
    final lines = <_TranscriptLine>[];
    for (final message in session.messages) {
      final text = message.content.text.trim();
      if (text.isEmpty) continue;
      final isUser =
          message.content is lk.UserTranscript ||
          message.content is lk.UserInput;
      lines.add(_TranscriptLine(text: text, user: isUser));
    }
    return lines;
  }

  int get _turns => _transcriptLines.where((line) => line.user).length;

  OrbState get _orbState => switch (_phase) {
    VoicePhase.idle => OrbState.idle,
    VoicePhase.connecting || VoicePhase.recovering => OrbState.connecting,
    VoicePhase.listening || VoicePhase.speechDetected => OrbState.listening,
    VoicePhase.processing || VoicePhase.generatingResponse => OrbState.thinking,
    VoicePhase.speaking ||
    VoicePhase.interruptionCandidate => OrbState.speaking,
    VoicePhase.interrupted ||
    VoicePhase.resumingListening => OrbState.interrupted,
    VoicePhase.muted => OrbState.muted,
    VoicePhase.error || VoicePhase.ended => OrbState.idle,
  };

  String get _stateTitle => switch (_phase) {
    VoicePhase.idle => 'Live session',
    VoicePhase.connecting => 'Connecting',
    VoicePhase.listening => 'I’m listening',
    VoicePhase.speechDetected => 'I hear you',
    VoicePhase.processing => 'One moment',
    VoicePhase.generatingResponse => 'Thinking',
    VoicePhase.speaking => 'AUREL is speaking',
    VoicePhase.interruptionCandidate => 'Listening to you',
    VoicePhase.interrupted => 'Go ahead',
    VoicePhase.resumingListening => 'Listening again',
    VoicePhase.recovering => 'Reconnecting',
    VoicePhase.muted => 'Microphone muted',
    VoicePhase.error => 'Session dropped',
    VoicePhase.ended => 'Session ended',
  };

  String get _stateCaption => switch (_phase) {
    VoicePhase.idle => 'Ready when you are.',
    VoicePhase.connecting => 'Opening a secure room and waking the agent…',
    VoicePhase.listening => 'Speak naturally. Your microphone is live.',
    VoicePhase.speechDetected => 'Take your time. I’ll wait until you finish.',
    VoicePhase.processing => 'Turning that into a short spoken answer.',
    VoicePhase.generatingResponse =>
      'Composing the answer in ${AurelLanguages.name(_conversationLanguage)}.',
    VoicePhase.speaking =>
      'The mic is off while AUREL speaks. Tap Interrupt to talk.',
    VoicePhase.interruptionCandidate => 'Tap Interrupt to take the microphone.',
    VoicePhase.interrupted => 'Output stopped. Nothing stale will play.',
    VoicePhase.resumingListening => 'Playback finished. Microphone is live.',
    VoicePhase.recovering =>
      'The audio session is being restored. Stay on this screen.',
    VoicePhase.muted => 'Unmute when you’re ready.',
    VoicePhase.error => _error,
    VoicePhase.ended => 'The live session has ended.',
  };

  @override
  Widget build(BuildContext context) {
    final aur = context.aur;
    final app = context.watch<AppController>();
    final lines = _transcriptLines;
    final visible = lines.length > 5 ? lines.sublist(lines.length - 5) : lines;
    final route = app.hasDevice ? app.device.name : 'Phone speaker';
    final timer = formatDuration(Duration(seconds: _seconds));
    final languageName = AurelLanguages.name(
      _conversationLanguage,
    ).toUpperCase();

    return PopScope(
      canPop: _ending,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) _endSession();
      },
      child: AurelScaffold(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
              child: Row(
                children: [
                  GlassIconButton(
                    icon: Icons.close_rounded,
                    tooltip: 'End live session',
                    size: 40,
                    onTap: _endSession,
                  ),
                  Expanded(
                    child: Column(
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Container(
                              width: 5,
                              height: 5,
                              decoration: BoxDecoration(
                                color:
                                    _phase == VoicePhase.error ||
                                        _phase == VoicePhase.recovering
                                    ? aur.danger
                                    : aur.success,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 7),
                            Text(
                              'AUREL LIVE',
                              style: AurType.label(
                                context,
                                size: 8,
                                letterSpacing: 1.8,
                                color: aur.ink,
                              ),
                            ),
                            Container(
                              width: 1,
                              height: 10,
                              margin: const EdgeInsets.symmetric(horizontal: 9),
                              color: aur.hairline,
                            ),
                            Text(
                              timer,
                              style: AurType.monoStyle(
                                context,
                                size: 10.5,
                                color: aur.inkMuted,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        InkWell(
                          onTap: _pickLanguage,
                          borderRadius: BorderRadius.circular(8),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(
                                  Icons.translate_rounded,
                                  size: 9,
                                  color: aur.inkFaint,
                                ),
                                const SizedBox(width: 4),
                                Flexible(
                                  child: Text(
                                    '$languageName - ${route.toUpperCase()}',
                                    style: AurType.label(
                                      context,
                                      size: 6.8,
                                      letterSpacing: 1.2,
                                      color: aur.inkFaint,
                                    ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        if (_languageNotice.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 2),
                            child: Text(
                              _languageNotice,
                              style: AurType.sansStyle(
                                context,
                                size: 8,
                                color: aur.danger,
                              ),
                              textAlign: TextAlign.center,
                            ),
                          ),
                      ],
                    ),
                  ),
                  GlassIconButton(
                    icon: _showTranscript
                        ? Icons.notes_rounded
                        : Icons.notes_outlined,
                    tooltip: 'Toggle transcript',
                    size: 40,
                    color: _showTranscript ? aur.brass : aur.inkMuted,
                    onTap: () =>
                        setState(() => _showTranscript = !_showTranscript),
                  ),
                ],
              ),
            ),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(24, 8, 24, 8),
                physics: const BouncingScrollPhysics(),
                child: Column(
                  children: [
                    const SizedBox(height: 10),
                    AurOrb(
                      state: _orbState,
                      size: 250,
                      label:
                          _phase == VoicePhase.speaking ||
                              _phase == VoicePhase.interruptionCandidate
                          ? 'Tap to interrupt'
                          : (_phase == VoicePhase.listening ? 'Live' : null),
                      onTap: switch (_phase) {
                        VoicePhase.speaking ||
                        VoicePhase.interruptionCandidate => _interrupt,
                        VoicePhase.muted => _toggleMute,
                        VoicePhase.error => _start,
                        _ => null,
                      },
                    ),
                    const SizedBox(height: 12),
                    if (_phase == VoicePhase.error) ...[
                      AurChip(
                        label: _errorKind.label,
                        color: aur.danger,
                        leadingDot: true,
                      ),
                      const SizedBox(height: 10),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 340),
                        child: Text(
                          _error,
                          textAlign: TextAlign.center,
                          style: AurType.sansStyle(
                            context,
                            size: 11,
                            color: aur.inkMuted,
                            height: 1.5,
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        _app.apiBaseUrl,
                        textAlign: TextAlign.center,
                        style: AurType.monoStyle(
                          context,
                          size: 8,
                          color: aur.inkFaint,
                        ),
                      ),
                      const SizedBox(height: 12),
                      Wrap(
                        alignment: WrapAlignment.center,
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          AurButton(
                            label: 'Retry',
                            icon: Icons.refresh_rounded,
                            onTap: _start,
                            small: true,
                          ),
                          AurButton(
                            label: 'Diagnostics',
                            style: AurButtonStyle.secondary,
                            onTap: () => context.push('/device/diagnostics'),
                            small: true,
                          ),
                          AurButton(
                            label: 'Demo instead',
                            style: AurButtonStyle.secondary,
                            onTap: () => context.pushReplacement('/session'),
                            small: true,
                          ),
                        ],
                      ),
                    ] else
                      AnimatedSwitcher(
                        duration: const Duration(milliseconds: 240),
                        child: Column(
                          key: ValueKey(_phase),
                          children: [
                            Text(
                              _stateTitle,
                              textAlign: TextAlign.center,
                              style: AurType.display(
                                context,
                                size: 31,
                                height: 1.02,
                              ),
                            ),
                            const SizedBox(height: 7),
                            ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 340),
                              child: Text(
                                _stateCaption,
                                textAlign: TextAlign.center,
                                style: AurType.sansStyle(
                                  context,
                                  size: 11.5,
                                  color: aur.inkMuted,
                                  height: 1.5,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    if (_phase == VoicePhase.recovering) ...[
                      const SizedBox(height: 10),
                      AurChip(
                        label: 'RECONNECTING',
                        color: aur.brass,
                        leadingDot: true,
                      ),
                    ],
                    if (_phase == VoicePhase.speaking ||
                        _phase == VoicePhase.interruptionCandidate) ...[
                      const SizedBox(height: 14),
                      _InterruptPill(onTap: _interrupt),
                    ],
                    if (_showTranscript && visible.isNotEmpty) ...[
                      const SizedBox(height: 20),
                      _LiveTranscriptCard(lines: visible),
                    ],
                    if (_phase == VoicePhase.listening && visible.isEmpty) ...[
                      const SizedBox(height: 18),
                      Text(
                        'Your real transcript will appear here.',
                        style: AurType.sansStyle(
                          context,
                          size: 10,
                          color: aur.inkFaint,
                        ),
                      ),
                    ],
                    const SizedBox(height: 18),
                  ],
                ),
              ),
            ),
            Container(
              margin: const EdgeInsets.fromLTRB(16, 4, 16, 16),
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
              decoration: BoxDecoration(
                color: aur.surface.withValues(alpha: 0.82),
                borderRadius: BorderRadius.circular(26),
                border: Border.all(color: aur.hairline.withValues(alpha: 0.9)),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(
                      alpha: aur.isDark ? 0.35 : 0.08,
                    ),
                    blurRadius: 24,
                    offset: const Offset(0, 10),
                  ),
                ],
              ),
              child: Row(
                children: [
                  _Control(
                    icon: _muted
                        ? Icons.mic_off_rounded
                        : Icons.mic_none_rounded,
                    label: _muted ? 'Unmute' : 'Mute',
                    tint: _muted ? aur.danger : aur.inkMuted,
                    onTap: _toggleMute,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: GestureDetector(
                      onTap: _endSession,
                      child: Container(
                        height: 54,
                        decoration: BoxDecoration(
                          gradient: const LinearGradient(
                            colors: [Color(0xFFF09A8A), Color(0xFFD96553)],
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                          ),
                          borderRadius: BorderRadius.circular(17),
                          boxShadow: [
                            BoxShadow(
                              color: const Color(
                                0xFFD96553,
                              ).withValues(alpha: 0.24),
                              blurRadius: 18,
                              offset: const Offset(0, 6),
                            ),
                          ],
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            const Icon(
                              Icons.call_end_rounded,
                              size: 19,
                              color: Colors.white,
                            ),
                            const SizedBox(width: 8),
                            Text(
                              'End session',
                              style: AurType.sansStyle(
                                context,
                                size: 13,
                                weight: FontWeight.w600,
                                color: Colors.white,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  if (_phase == VoicePhase.speaking ||
                      _phase == VoicePhase.interruptionCandidate ||
                      _phase == VoicePhase.generatingResponse)
                    _Control(
                      icon: Icons.front_hand_rounded,
                      label: 'Interrupt',
                      tint: aur.brass,
                      onTap: _interrupt,
                    )
                  else
                    _Control(
                      icon: Icons.keyboard_alt_outlined,
                      label: 'Type',
                      tint: aur.inkMuted,
                      onTap: _openTypedFallback,
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(
                _phase == VoicePhase.error
                    ? 'CHECK BACKEND · MIC RELEASED'
                    : 'SARVAM STT + TTS  ·  MIC OFF WHILE SPEAKING  ·  TAP INTERRUPT TO TALK',
                style: AurType.label(
                  context,
                  size: 6.4,
                  letterSpacing: 0.9,
                  color: aur.inkFaint,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TranscriptLine {
  const _TranscriptLine({required this.text, required this.user});
  final String text;
  final bool user;
}

class _LiveTranscriptCard extends StatelessWidget {
  const _LiveTranscriptCard({required this.lines});
  final List<_TranscriptLine> lines;

  @override
  Widget build(BuildContext context) {
    final aur = context.aur;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(15, 12, 15, 13),
      decoration: BoxDecoration(
        color: aur.surface.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: aur.hairline.withValues(alpha: 0.8)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                'LIVE TRANSCRIPT',
                style: AurType.label(context, size: 7.2, letterSpacing: 1.3),
              ),
              const Spacer(),
              Text(
                'LIVEKIT',
                style: AurType.label(
                  context,
                  size: 6.8,
                  letterSpacing: 1,
                  color: aur.inkFaint,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          ...lines.map((line) {
            return Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    line.user ? 'YOU' : 'AUREL',
                    style: AurType.label(
                      context,
                      size: 6.6,
                      letterSpacing: 1.2,
                      color: line.user ? aur.inkFaint : aur.brass,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    line.text,
                    style: line.user
                        ? AurType.sansStyle(context, size: 11.5, height: 1.4)
                        : AurType.serifText(context, size: 16, height: 1.35),
                  ),
                ],
              ),
            );
          }),
        ],
      ),
    );
  }
}

class _InterruptPill extends StatelessWidget {
  const _InterruptPill({required this.onTap});
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final aur = context.aur;
    return Material(
      color: aur.brass.withValues(alpha: 0.12),
      shape: StadiumBorder(
        side: BorderSide(color: aur.brass.withValues(alpha: 0.25)),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 28,
                child: AurWaveform(
                  height: 15,
                  barCount: 7,
                  barWidth: 2,
                  gap: 2,
                  color: aur.brass,
                  minHeightFactor: 0.2,
                ),
              ),
              const SizedBox(width: 10),
              Text(
                'Interrupt AUREL',
                style: AurType.sansStyle(
                  context,
                  size: 12,
                  weight: FontWeight.w500,
                  color: aur.brassText,
                ),
              ),
              const SizedBox(width: 8),
              Icon(Icons.stop_circle_outlined, size: 16, color: aur.brass),
            ],
          ),
        ),
      ),
    );
  }
}

class _Control extends StatelessWidget {
  const _Control({
    required this.icon,
    required this.label,
    required this.tint,
    required this.onTap,
  });
  final IconData icon;
  final String label;
  final Color tint;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final aur = context.aur;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(16),
      child: SizedBox(
        width: 62,
        height: 54,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 20, color: tint),
            const SizedBox(height: 3),
            Text(
              label,
              style: AurType.sansStyle(context, size: 8.5, color: aur.inkFaint),
            ),
          ],
        ),
      ),
    );
  }
}

class _Metric extends StatelessWidget {
  const _Metric({required this.label, required this.value});
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: Column(
        children: [
          Text(
            value,
            style: AurType.monoStyle(context, size: 13, color: context.aur.ink),
          ),
          const SizedBox(height: 4),
          Text(
            label.toUpperCase(),
            style: AurType.label(context, size: 6.8, letterSpacing: 1),
          ),
        ],
      ),
    );
  }
}
