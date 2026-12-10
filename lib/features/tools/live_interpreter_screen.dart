import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';
import 'package:livekit_client/livekit_client.dart' as lk;
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';

import '../../app/theme/aur_colors.dart';
import '../../app/theme/aur_type.dart';
import '../../core/app_controller.dart';
import '../../core/aurel_api_client.dart';
import '../../core/models.dart';
import '../../core/tts_service.dart';
import '../../shared/widgets/aur_background.dart';
import '../../shared/widgets/aur_buttons.dart';
import '../../shared/widgets/aur_common.dart';
import 'interpreter_routing.dart';

const _dataTopic = 'aurel.translate';
const _controlTopic = 'aurel.translate.control';

enum _InterpreterMode { solo, duo }

enum _InterpreterStage { setup, connecting, waiting, live, failed, ended }

class _Language {
  const _Language(this.code, this.name, this.native);
  final String code;
  final String name;
  final String native;
}

const _languages = <_Language>[
  _Language('en-IN', 'English', 'English'),
  _Language('hi-IN', 'Hindi', 'हिन्दी'),
  _Language('te-IN', 'Telugu', 'తెలుగు'),
  _Language('ta-IN', 'Tamil', 'தமிழ்'),
  _Language('bn-IN', 'Bengali', 'বাংলা'),
  _Language('gu-IN', 'Gujarati', 'ગુજરાતી'),
  _Language('kn-IN', 'Kannada', 'ಕನ್ನಡ'),
  _Language('ml-IN', 'Malayalam', 'മലയാളം'),
  _Language('mr-IN', 'Marathi', 'मराठी'),
  _Language('od-IN', 'Odia', 'ଓଡ଼ିଆ'),
  _Language('pa-IN', 'Punjabi', 'ਪੰਜਾਬੀ'),
];

_Language _languageFor(String? code) {
  final normalized = (code ?? '').replaceAll('or-IN', 'od-IN');
  return _languages.firstWhere(
    (language) => language.code == normalized,
    orElse: () => _languages.first,
  );
}

class LiveInterpreterScreen extends StatefulWidget {
  const LiveInterpreterScreen({super.key});

  @override
  State<LiveInterpreterScreen> createState() => _LiveInterpreterScreenState();
}

class _LiveInterpreterScreenState extends State<LiveInterpreterScreen>
    with WidgetsBindingObserver {
  late final AppController _app;
  AurelApiClient? _api;

  _InterpreterMode _mode = _InterpreterMode.solo;
  _InterpreterStage _stage = _InterpreterStage.setup;
  bool _createDuo = true;
  bool _starting = false;
  bool _ending = false;
  bool _muted = false;
  bool _appPaused = false;
  bool _playbackMuted = false;
  bool _agentReady = false;
  bool _peerConnected = false;
  bool _audioEnabled = false;
  bool _reconnectScheduled = false;
  int _reconnectAttempts = 0;
  int _seconds = 0;
  int _lastSeq = 0;
  int _speechEpoch = 0;
  String _myLanguage = 'te-IN';
  String _peerLanguage = 'en-IN';
  String _error = '';
  String _lastWarning = '';
  String? _peerName;
  String _code = '';
  String? _playingSegmentId;
  String? _speakingName;
  _Segment? _latestIncoming;
  _Segment? _latestOutgoing;
  final InterpreterSpeechLedger _speechLedger = InterpreterSpeechLedger();
  final Map<String, int> _lastFinalIndex = <String, int>{};
  final Map<String, int> _recentSegmentAt = <String, int>{};
  String? _playingToken;
  int _playbackTokenCounter = 0;

  final _codeController = TextEditingController();
  final _scrollController = ScrollController();
  final _segments = <_Segment>[];
  final _segmentsById = <String, _Segment>{};
  final _speechQueue = <_SpeechJob>[];
  final _tts = TtsService();

  lk.Room? _room;
  lk.EventsListener<lk.RoomEvent>? _events;
  AurelTranslationSession? _session;
  StreamSubscription<void>? _ttsCompleteSub;
  Completer<void>? _playbackDone;
  Timer? _clock;
  Timer? _readyTimer;
  Timer? _speakerTimer;
  Timer? _expiryTimer;
  Timer? _pingTimer;
  bool _speechWorker = false;

  bool get _solo => _mode == _InterpreterMode.solo;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _app = context.read<AppController>();
    // Incoming speech is the primary channel. Android routes it to connected
    // earbuds when present and falls back to the phone speaker otherwise; the
    // audio toggle remains available to silence it explicitly.
    _audioEnabled = true;
    _ttsCompleteSub = _tts.onPlayerComplete.listen((_) {
      final completer = _playbackDone;
      if (completer != null && !completer.isCompleted) completer.complete();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _clock?.cancel();
    _readyTimer?.cancel();
    _speakerTimer?.cancel();
    _expiryTimer?.cancel();
    _pingTimer?.cancel();
    _ttsCompleteSub?.cancel();
    _codeController.dispose();
    _scrollController.dispose();
    unawaited(_disposeRoom());
    unawaited(_tts.dispose());
    final session = _session;
    if (session != null && !_ending) {
      unawaited(
        _api?.endTranslationSession(session.sessionId) ?? Future<void>.value(),
      );
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!mounted) return;
    if (state == AppLifecycleState.resumed) {
      _appPaused = false;
      _applyMicState();
      return;
    }
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _appPaused = true;
      _interruptSpeech();
      _applyMicState();
    }
  }

  Future<bool> _prepareSession() async {
    if (_starting) return false;
    setState(() {
      _starting = true;
      _error = '';
      _lastWarning = '';
      _segments.clear();
      _segmentsById.clear();
      _speechLedger.clear();
      _lastFinalIndex.clear();
      _recentSegmentAt.clear();
      _latestIncoming = null;
      _latestOutgoing = null;
      _lastSeq = 0;
      _agentReady = false;
      _peerConnected = false;
      _peerName = null;
    });
    try {
      final microphone = await Permission.microphone.status;
      final granted =
          microphone.isGranted ||
          (await Permission.microphone.request()).isGranted;
      if (!granted) {
        _starting = false;
        _fail('Microphone access is required for live interpretation.');
        return false;
      }
      if (defaultTargetPlatform == TargetPlatform.android) {
        try {
          if (!await Permission.bluetoothConnect.isGranted) {
            await Permission.bluetoothConnect.request();
          }
        } catch (_) {}
      }
      if (await _app.deviceService.isCallActive()) {
        _starting = false;
        _fail(
          'A phone call is active. End it before starting the interpreter.',
        );
        return false;
      }
      return true;
    } catch (error) {
      _starting = false;
      _fail('Could not prepare the microphone and audio route.');
      return false;
    }
  }

  Future<void> _startSolo() async {
    if (!await _prepareSession()) return;
    try {
      final api = await _app.apiForRequest();
      final session = await api
          .createTranslationSession(
            mode: 'solo',
            myLanguage: _myLanguage,
            peerLanguage: _peerLanguage,
            displayName: _app.accountName,
          )
          .timeout(const Duration(seconds: 20));
      if (!mounted) {
        unawaited(api.endTranslationSession(session.sessionId));
        return;
      }
      if (session.usage != null) _app.applyAurelUsage(session.usage!);
      await _connectSession(session, api);
    } catch (error) {
      _fail(_messageFor(error));
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  Future<void> _startDuo() async {
    if (!_app.isSignedIn) {
      _showSignIn();
      return;
    }
    if (!await _prepareSession()) return;
    try {
      final api = await _app.apiForRequest();
      final session = await api
          .createTranslationSession(
            mode: 'duo',
            myLanguage: _myLanguage,
            peerLanguage: _peerLanguage,
            displayName: _app.accountName,
          )
          .timeout(const Duration(seconds: 20));
      if (!mounted) {
        unawaited(api.endTranslationSession(session.sessionId));
        return;
      }
      if (session.usage != null) _app.applyAurelUsage(session.usage!);
      await _connectSession(session, api);
    } catch (error) {
      _fail(_messageFor(error));
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  Future<void> _joinDuo() async {
    if (!_app.isSignedIn) {
      _showSignIn();
      return;
    }
    final code = _codeController.text.trim().toUpperCase();
    if (code.length < 6) {
      _fail('Enter the 8-character conversation code.');
      return;
    }
    if (!await _prepareSession()) return;
    try {
      final api = await _app.apiForRequest();
      final session = await api
          .joinTranslationSession(
            code: code,
            myLanguage: _myLanguage,
            displayName: _app.accountName,
          )
          .timeout(const Duration(seconds: 20));
      if (!mounted) {
        unawaited(api.endTranslationSession(session.sessionId));
        return;
      }
      if (session.usage != null) _app.applyAurelUsage(session.usage!);
      await _connectSession(session, api);
    } catch (error) {
      _fail(_messageFor(error));
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  Future<void> _connectSession(
    AurelTranslationSession session,
    AurelApiClient api,
  ) async {
    await _disposeRoom();
    if (!mounted) return;
    _api = api;
    _session = session;
    _code = session.code;
    _myLanguage = session.myLanguage;
    if (session.peerLanguage != null && session.peerLanguage!.isNotEmpty) {
      _peerLanguage = session.peerLanguage!;
    }
    _agentReady = false;
    _reconnectScheduled = false;
    _reconnectAttempts = 0;
    _lastSeq = 0;
    _lastFinalIndex.clear();
    _recentSegmentAt.clear();
    _setStage(
      session.mode == 'duo' && session.role == 'creator'
          ? _InterpreterStage.waiting
          : _InterpreterStage.connecting,
    );
    _clock?.cancel();
    _expiryTimer?.cancel();
    _seconds = 0;
    _clock = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _stage != _InterpreterStage.ended) {
        setState(() => _seconds++);
      }
    });
    final expiresAt = session.expiresAt;
    if (expiresAt != null) {
      final remaining = expiresAt.difference(DateTime.now());
      _expiryTimer = Timer(
        remaining.isNegative ? Duration.zero : remaining,
        () {
          if (!mounted || _ending) return;
          _lastWarning =
              'This interpreter session expired. Start a new one to continue.';
          unawaited(_endSession());
        },
      );
    }

    final room = lk.Room();
    _room = room;
    final events = room.createListener();
    _events = events;
    events.on<lk.RoomConnectedEvent>((_) {
      if (!mounted) return;
      unawaited(_applyMicState());
      scheduleMicrotask(() => _sendControl({'type': 'ping'}));
    });
    events.on<lk.RoomReconnectingEvent>((_) {
      if (!mounted || _ending) return;
      setState(() => _lastWarning = 'Reconnecting to the interpreter…');
    });
    events.on<lk.RoomReconnectedEvent>((_) {
      if (!mounted || _ending) return;
      _reconnectAttempts = 0;
      setState(() => _lastWarning = '');
      _sendControl({'type': 'ping'});
      unawaited(_applyMicState());
    });
    events.on<lk.RoomDisconnectedEvent>((event) {
      if (!mounted || _ending) return;
      if (event.reason == lk.DisconnectReason.clientInitiated) return;
      _scheduleReconnect();
    });
    events.on<lk.DataReceivedEvent>((event) {
      if (event.topic == _dataTopic) _onData(event.data);
    });
    events.on<lk.ParticipantConnectedEvent>((event) {
      if (!mounted || _ending) return;
      if (event.participant.kind == lk.ParticipantKind.AGENT) return;
      _peerName = _participantName(event.participant);
      setState(() {});
    });
    events.on<lk.ParticipantDisconnectedEvent>((event) {
      if (!mounted || _ending) return;
      if (event.participant.kind == lk.ParticipantKind.AGENT) return;
      _peerName = null;
      if (!_solo) {
        _peerConnected = false;
        _setStage(_InterpreterStage.waiting);
        _applyMicState();
      }
    });

    try {
      await room
          .connect(
            session.url,
            session.token,
            connectOptions: const lk.ConnectOptions(autoSubscribe: false),
          )
          .timeout(const Duration(seconds: 35));
      await room.localParticipant?.setMicrophoneEnabled(false);
      if (!mounted) return;
      if (session.mode == 'duo' && session.role == 'creator') {
        _setStage(_InterpreterStage.waiting);
      } else {
        _setStage(_InterpreterStage.connecting);
      }
      _readyTimer?.cancel();
      _readyTimer = Timer(const Duration(seconds: 40), () {
        if (mounted && !_agentReady && _stage != _InterpreterStage.ended) {
          _fail(
            'The interpreter agent did not join in time. Retrying usually fixes this; if it repeats, check the LiveKit agent deployment.',
          );
        }
      });
      _sendControl({'type': 'ping'});
      _pingTimer?.cancel();
      _pingTimer = Timer.periodic(const Duration(seconds: 4), (_) {
        if (!mounted || _ending || _agentReady) return;
        _sendControl({'type': 'ping'});
      });
    } catch (error) {
      _fail('Could not connect the interpreter room. ${_messageFor(error)}');
    }
  }

  Future<void> _tryReconnect() async {
    final current = _session;
    final api = _api ?? await _app.apiForRequest();
    if (current == null) return;
    if (_reconnectAttempts >= 2) {
      _fail(
        'The interpreter connection could not be restored. Check your network and retry.',
      );
      return;
    }
    _reconnectAttempts++;
    if (!mounted) return;
    setState(() {
      _stage = _InterpreterStage.connecting;
      _lastWarning = 'Reconnecting to the interpreter…';
    });
    try {
      final refreshed = await api
          .refreshTranslationSession(
            sessionId: current.sessionId,
            displayName: _app.accountName,
          )
          .timeout(const Duration(seconds: 15));
      if (refreshed.usage != null) _app.applyAurelUsage(refreshed.usage!);
      await _connectSession(refreshed, api);
    } catch (error) {
      _fail('The interpreter connection was lost. ${_messageFor(error)}');
    }
  }

  void _scheduleReconnect() {
    if (_reconnectScheduled || _ending) return;
    _reconnectScheduled = true;
    _interruptSpeech();
    _applyMicState();
    setState(() {
      _stage = _InterpreterStage.connecting;
      _lastWarning = 'Connection lost. Reconnecting…';
    });
    Timer(const Duration(seconds: 2), () {
      _reconnectScheduled = false;
      if (mounted && !_ending) unawaited(_tryReconnect());
    });
  }

  Future<void> _disposeRoom() async {
    _readyTimer?.cancel();
    _readyTimer = null;
    _pingTimer?.cancel();
    _pingTimer = null;
    _expiryTimer?.cancel();
    _expiryTimer = null;
    final listener = _events;
    _events = null;
    if (listener != null) {
      try {
        await listener.dispose();
      } catch (_) {}
    }
    final room = _room;
    _room = null;
    if (room != null) {
      try {
        await room.localParticipant?.setMicrophoneEnabled(false);
      } catch (_) {}
      try {
        await room.disconnect();
      } catch (_) {}
      try {
        await room.dispose();
      } catch (_) {}
    }
  }

  Future<void> _applyMicState() async {
    final room = _room;
    if (room == null) return;
    final shouldEnable =
        !_ending &&
        !_muted &&
        !_appPaused &&
        !_playbackMuted &&
        _agentReady &&
        (_solo || _peerConnected) &&
        (_stage == _InterpreterStage.live ||
            _stage == _InterpreterStage.waiting);
    try {
      await room.localParticipant?.setMicrophoneEnabled(shouldEnable);
    } catch (_) {}
  }

  Future<void> _toggleMute() async {
    setState(() => _muted = !_muted);
    await _applyMicState();
  }

  Future<void> _toggleAudio() async {
    setState(() => _audioEnabled = !_audioEnabled);
    if (!_audioEnabled) {
      _interruptSpeech();
      return;
    }
    final incoming = _latestIncoming;
    if (incoming == null) return;
    if (InterpreterRouting.shouldSpeak(
      solo: _solo,
      role: incoming.role,
      play: incoming.play,
      partial: incoming.partial,
      ambiguous: incoming.ambiguous,
    )) {
      _queueSpeech(incoming, manual: true);
    }
  }

  void _setPlaybackGate(bool active) {
    if (_playbackMuted == active) return;
    _playbackMuted = active;
    unawaited(_applyMicState());
  }

  void _queueSpeech(_Segment segment, {bool manual = false}) {
    if (!_audioEnabled || _ending) return;
    if (!InterpreterRouting.shouldSpeak(
      solo: _solo,
      role: segment.role,
      play: segment.play,
      partial: segment.partial,
      ambiguous: segment.ambiguous,
    )) {
      return;
    }
    final text = segment.translation.trim();
    if (text.isEmpty) return;
    if (_segmentsById[segment.id]?.translation.trim() != text) return;
    if (_playingSegmentId == segment.id ||
        _speechQueue.any((job) => job.segmentId == segment.id)) {
      return;
    }
    if (!_speechLedger.accept(segment.id, manual: manual)) return;

    // Never cut off a sentence that is already being spoken. A newer final
    // replaces only the waiting slot; the current clip finishes cleanly and
    // the freshest translation plays next. This is what keeps the delivered
    // answer complete instead of restarting on every interim/final pair.
    _speechQueue.clear();
    _speechQueue.add(
      _SpeechJob(
        segmentId: segment.id,
        text: text,
        language: segment.targetLanguage ?? _peerLanguage,
      ),
    );
    unawaited(_drainSpeech());
  }

  Future<void> _drainSpeech() async {
    if (_speechWorker) return;
    _speechWorker = true;
    try {
      while (mounted && _audioEnabled && !_ending && _speechQueue.isNotEmpty) {
        final job = _speechQueue.removeAt(0);
        final segment = _segmentsById[job.segmentId];
        if (segment == null || segment.partial) continue;
        if (segment.translation.trim() != job.text.trim()) continue;
        final epoch = _speechEpoch;
        if (mounted) {
          setState(() => _playingSegmentId = job.segmentId);
        }
        // Pause capture for every playback route. Even on earbuds, holding the
        // microphone open while TTS continues can produce self-transcription.
        // The agent also receives an explicit gate message, so the few frames
        // that race the local mute are dropped server-side too.
        _setPlaybackGate(true);
        final token = '${job.segmentId}#${++_playbackTokenCounter}';
        _playingToken = token;
        _sendControl({
          'type': 'playback_started',
          'segment_id': job.segmentId,
          'token': token,
        });
        try {
          final reply = await _api!.interpreterTts(
            text: job.text,
            language: job.language,
          );
          if (!mounted || epoch != _speechEpoch || !_audioEnabled) continue;
          if (reply.usage != null) _app.applyAurelUsage(reply.usage!);
          final completer = Completer<void>();
          _playbackDone = completer;
          await _tts.playBytes(reply.audio, reply.mimeType);
          if (!mounted || epoch != _speechEpoch) continue;
          await completer.future.timeout(
            const Duration(seconds: 45),
            onTimeout: () {},
          );
        } catch (_) {
          if (mounted && epoch == _speechEpoch) {
            showAurToast(
              context,
              'Translated speech could not be played. The text is still available.',
              icon: Icons.volume_off_rounded,
            );
          }
        } finally {
          if (_playingToken == token) {
            _playingToken = null;
            _sendControl({
              'type': 'playback_finished',
              'segment_id': job.segmentId,
              'token': token,
            });
          }
          if (_playbackDone == null || _playbackDone!.isCompleted) {
            _playbackDone = null;
          }
          if (mounted) {
            setState(() => _playingSegmentId = null);
          }
        }
      }
    } finally {
      // Let the speaker tail decay before the microphone reopens.
      if (_speechQueue.isEmpty && _audioEnabled && !_ending) {
        await Future<void>.delayed(const Duration(milliseconds: 320));
      }
      if (mounted) {
        setState(() {
          _playingSegmentId = null;
          _speakingName = null;
        });
      }
      _setPlaybackGate(false);
      _speechWorker = false;
      if (_speechQueue.isNotEmpty && mounted && _audioEnabled && !_ending) {
        unawaited(_drainSpeech());
      }
    }
  }

  void _interruptSpeech() {
    _speechEpoch++;
    _speechQueue.clear();
    final token = _playingToken;
    if (token != null) {
      _playingToken = null;
      _sendControl({'type': 'playback_finished', 'token': token});
    }
    final completer = _playbackDone;
    if (completer != null && !completer.isCompleted) completer.complete();
    _playbackDone = null;
    unawaited(_tts.stop());
    _playingSegmentId = null;
    _setPlaybackGate(false);
    if (mounted) setState(() {});
  }

  void _onData(List<int> bytes) {
    if (!mounted) return;
    final dynamic decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } catch (_) {
      return;
    }
    if (decoded is! Map) return;
    final payload = Map<String, dynamic>.from(decoded);
    final packetSession = payload['session_id']?.toString() ?? '';
    // Older agent builds could not read dispatch metadata and sent an empty
    // session id. Accept those packets instead of timing out the whole screen;
    // a non-empty mismatched id still rejects traffic from another session.
    if (_session != null &&
        packetSession.isNotEmpty &&
        packetSession != _session!.sessionId) {
      return;
    }
    final seq = (payload['seq'] as num?)?.toInt() ?? 0;
    if (seq > 0 && seq <= _lastSeq) return;
    if (seq > 0) _lastSeq = seq;
    final type = payload['type']?.toString() ?? '';
    switch (type) {
      case 'ready':
        _handleReady(payload);
      case 'activity':
        _handleActivity(payload);
      case 'partial':
        _handlePartial(payload);
      case 'segment':
        _handleSegment(payload);
      case 'peer_left':
        _handlePeerLeft(payload);
      case 'error':
        _handleError(payload);
      case 'interrupted':
        _lastWarning = 'Translation queue interrupted.';
        setState(() {});
      default:
        break;
    }
  }

  void _handleReady(Map<String, dynamic> payload) {
    _readyTimer?.cancel();
    _pingTimer?.cancel();
    _pingTimer = null;
    _agentReady = true;
    final my = payload['my_language']?.toString();
    final peer = payload['peer_language']?.toString();
    final count = (payload['participant_count'] as num?)?.toInt() ?? 1;
    if (my != null && my.isNotEmpty) _myLanguage = my;
    if (peer != null && peer.isNotEmpty) _peerLanguage = peer;
    _peerConnected = _solo || count >= 2;
    _reconnectAttempts = 0;
    _lastWarning = '';
    _setStage(
      _peerConnected ? _InterpreterStage.live : _InterpreterStage.waiting,
    );
    unawaited(_applyMicState());
  }

  void _handleActivity(Map<String, dynamic> payload) {
    // A new speaker does not cancel the clip already being spoken. Let the
    // current translated sentence finish; newer finals replace only the
    // pending queue. This removes the choppy start/stop behaviour that made
    // the real response disappear.
    _speakerTimer?.cancel();
    final name = payload['speaker_name']?.toString();
    setState(() => _speakingName = name);
    _speakerTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && _speakingName == name) {
        setState(() => _speakingName = null);
      }
    });
  }

  void _handlePartial(Map<String, dynamic> payload) {
    final id = payload['segment_id']?.toString() ?? '';
    if (id.isEmpty) return;
    final source = payload['source_language']?.toString() ?? _myLanguage;
    final role = _solo ? (source == _myLanguage ? 'self' : 'peer') : 'self';
    final segment = _Segment(
      id: id,
      index: (payload['segment_index'] as num?)?.toInt() ?? 0,
      seq: _lastSeq,
      role: role,
      speakerName: payload['speaker_name']?.toString() ?? 'You',
      sourceLanguage: source,
      targetLanguage: null,
      original: payload['original']?.toString() ?? '',
      translation: '',
      partial: true,
    );
    if (_solo && role == 'peer') {
      _latestOutgoing = null;
      _latestIncoming = null;
    }
    _upsertSegment(segment, replaceFinal: false);
  }

  void _handleSegment(Map<String, dynamic> payload) {
    final id = payload['segment_id']?.toString() ?? '';
    if (id.isEmpty) return;
    final role = payload['role']?.toString() == 'peer' ? 'peer' : 'self';
    final index = (payload['segment_index'] as num?)?.toInt() ?? 0;
    final speakerKey =
        '${payload['speaker_identity'] ?? payload['speaker_name'] ?? role}';
    if (index > 0) {
      final previous = _lastFinalIndex[speakerKey];
      if (previous != null && index <= previous) return;
      _lastFinalIndex[speakerKey] = index;
    }
    final original = payload['original']?.toString() ?? '';
    final target = payload['target_language']?.toString() ?? '';
    final normalised = original
        .toLowerCase()
        .replaceAll(RegExp(r'[^\w\u0900-\u0dff]+'), ' ')
        .trim();
    final dedupeKey = '$role|$target|$normalised';
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (normalised.length >= 12) {
      final previousAt = _recentSegmentAt[dedupeKey];
      if (previousAt != null && nowMs - previousAt <= 3000) return;
      _recentSegmentAt[dedupeKey] = nowMs;
      if (_recentSegmentAt.length > 80) {
        _recentSegmentAt.removeWhere((_, at) => nowMs - at > 15000);
      }
    }
    final segment = _Segment(
      id: id,
      index: index,
      seq: _lastSeq,
      role: role,
      speakerName:
          payload['speaker_name']?.toString() ??
          (role == 'peer' ? 'Other person' : 'You'),
      sourceLanguage: payload['source_language']?.toString() ?? _myLanguage,
      targetLanguage: payload['target_language']?.toString(),
      original: original,
      translation: payload['translation']?.toString() ?? '',
      partial: false,
      ambiguous: payload['ambiguous'] == true,
      play: payload['play']?.toString() ?? 'none',
    );
    if (InterpreterRouting.isIncomingSegment(role: role)) {
      _latestOutgoing = null;
      _latestIncoming = segment;
    }
    if (InterpreterRouting.shouldShowReply(
      solo: _solo,
      role: role,
      partial: segment.partial,
      ambiguous: segment.ambiguous,
      translation: segment.translation,
    )) {
      _latestOutgoing = segment;
    }
    _upsertSegment(segment, replaceFinal: true);
    if (InterpreterRouting.shouldSpeak(
      solo: _solo,
      role: role,
      play: segment.play,
      partial: segment.partial,
      ambiguous: segment.ambiguous,
    )) {
      _queueSpeech(segment);
    }
  }

  void _upsertSegment(_Segment next, {required bool replaceFinal}) {
    final existing = _segmentsById[next.id];
    if (existing != null && !existing.partial && !replaceFinal) return;
    if (existing != null) {
      final index = _segments.indexOf(existing);
      if (index >= 0) {
        _segments[index] = next;
      } else {
        _segments.add(next);
      }
    } else {
      _segments.add(next);
    }
    _segmentsById[next.id] = next;
    _segments.sort(
      (a, b) =>
          a.seq == b.seq ? a.index.compareTo(b.index) : a.seq.compareTo(b.seq),
    );
    setState(() {});
    _scrollToEnd();
  }

  void _handlePeerLeft(Map<String, dynamic> payload) {
    _peerName = null;
    _peerConnected = false;
    _latestIncoming = null;
    _latestOutgoing = null;
    _interruptSpeech();
    if (!_solo) {
      _setStage(_InterpreterStage.waiting);
      _lastWarning = payload['message']?.toString() ?? 'The other person left.';
    }
    _applyMicState();
    setState(() {});
  }

  void _handleError(Map<String, dynamic> payload) {
    final code = payload['code']?.toString() ?? '';
    final message =
        payload['message']?.toString() ?? 'The interpreter reported a problem.';
    if (code == 'peer_missing') {
      if (!_solo) _setStage(_InterpreterStage.waiting);
      return;
    }
    setState(() => _lastWarning = message);
    if (code == 'quota_exceeded' || code == 'language_missing') {
      _interruptSpeech();
    }
    if (mounted) {
      showAurToast(context, message, icon: Icons.error_outline_rounded);
    }
  }

  void _scrollToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scrollController.hasClients) return;
      _scrollController.animateTo(
        _scrollController.position.maxScrollExtent,
        duration: const Duration(milliseconds: 280),
        curve: Curves.easeOutCubic,
      );
    });
  }

  void _sendControl(Map<String, dynamic> payload) {
    final room = _room;
    if (room == null) return;
    unawaited(() async {
      try {
        await room.localParticipant?.publishData(
          utf8.encode(jsonEncode(payload)),
          reliable: true,
          topic: _controlTopic,
        );
      } catch (_) {}
    }());
  }

  Future<void> _endSession({bool fromBack = false}) async {
    if (_ending) return;
    _ending = true;
    _clock?.cancel();
    _readyTimer?.cancel();
    _expiryTimer?.cancel();
    _interruptSpeech();
    final session = _session;
    await _disposeRoom();
    if (session != null) {
      try {
        await _api?.endTranslationSession(session.sessionId);
      } catch (_) {}
    }
    if (!mounted) return;
    _setStage(_InterpreterStage.ended);
    if (fromBack || _stage == _InterpreterStage.setup) {
      context.pop();
      return;
    }
    final duration = formatDuration(Duration(seconds: _seconds));
    final turns = _segments.where((segment) => !segment.partial).length;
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
              Text(
                'Conversation ended',
                style: AurType.display(context, size: 29),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Text(
            'The microphone was released. Audio was processed live and was not stored on the phone.',
            style: AurType.sansStyle(
              context,
              size: 12.5,
              color: context.aur.inkMuted,
              height: 1.55,
            ),
          ),
          const SizedBox(height: 18),
          AurCard(
            padding: const EdgeInsets.all(15),
            child: Row(
              children: [
                _EndMetric(label: 'Duration', value: duration),
                Container(width: 1, height: 32, color: context.aur.hairline),
                _EndMetric(label: 'Turns', value: '$turns'),
                Container(width: 1, height: 32, color: context.aur.hairline),
                _EndMetric(
                  label: _solo ? 'Mode' : 'Room',
                  value: _solo ? 'One phone' : 'Live',
                ),
              ],
            ),
          ),
          const SizedBox(height: 18),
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

  void _fail(String message) {
    _clock?.cancel();
    _readyTimer?.cancel();
    _pingTimer?.cancel();
    _pingTimer = null;
    _interruptSpeech();
    if (!mounted) return;
    setState(() {
      _stage = _InterpreterStage.failed;
      _error = message;
      _starting = false;
    });
    unawaited(_applyMicState());
  }

  String _messageFor(Object error) {
    if (error is AurelApiException) return error.message;
    return 'Could not reach the interpreter backend at ${_app.apiBaseUrl}. Check that it is running and reachable from this phone.';
  }

  void _setStage(_InterpreterStage stage) {
    if (!mounted) return;
    setState(() => _stage = stage);
  }

  void _showSignIn() {
    showAurSheet<void>(
      context: context,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'One account, two phones',
            style: AurType.display(context, size: 30),
          ),
          const SizedBox(height: 8),
          Text(
            'Two-phone interpretation needs a signed-in AUREL account so the session can be secured and routed to the right person.',
            style: AurType.sansStyle(
              context,
              size: 12.5,
              color: context.aur.inkMuted,
              height: 1.55,
            ),
          ),
          const SizedBox(height: 18),
          AurButton(
            label: 'Sign in',
            icon: Icons.person_outline_rounded,
            onTap: () {
              Navigator.of(context).pop();
              context.push('/account?mode=signin&returnTo=/tools/interpreter');
            },
            expand: true,
          ),
        ],
      ),
    );
  }

  String _participantName(lk.RemoteParticipant participant) {
    try {
      final outer = jsonDecode(participant.metadata ?? '{}');
      if (outer is Map) {
        final inner = outer['aurel_translate'];
        if (inner is Map &&
            (inner['name']?.toString().trim().isNotEmpty ?? false)) {
          return inner['name'].toString();
        }
      }
    } catch (_) {}
    return participant.name.isEmpty ? 'The other person' : participant.name;
  }

  @override
  Widget build(BuildContext context) {
    final aur = context.aur;
    return PopScope(
      canPop: _stage == _InterpreterStage.setup || _ending,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop || _ending) return;
        unawaited(_endSession(fromBack: true));
      },
      child: AurelScaffold(
        child: Column(
          children: [
            if (_stage == _InterpreterStage.setup)
              const AurTopBar(showBack: true)
            else
              _LiveTopBar(
                stage: _stage,
                seconds: _seconds,
                audioEnabled: _audioEnabled,
                peerName: _peerName,
                onClose: () => unawaited(_endSession()),
                onAudio: _toggleAudio,
              ),
            Expanded(
              child: switch (_stage) {
                _InterpreterStage.setup => _buildSetup(aur, context),
                _InterpreterStage.connecting => _buildCenteredState(
                  context,
                  title: 'Opening the interpreter',
                  caption:
                      'Creating a secure room, waking the translator and checking the microphone.',
                  icon: Icons.graphic_eq_rounded,
                  spinner: true,
                ),
                _InterpreterStage.waiting => _buildWaiting(context),
                _InterpreterStage.failed => _buildFailed(context),
                _InterpreterStage.ended => _buildCenteredState(
                  context,
                  title: 'Conversation ended',
                  caption: 'The room is closed and the microphone is released.',
                  icon: Icons.check_circle_outline_rounded,
                ),
                _InterpreterStage.live => _buildLive(context),
              },
            ),
            if (_stage == _InterpreterStage.live) _buildControls(context),
          ],
        ),
      ),
    );
  }

  Widget _buildSetup(AurPalette aur, BuildContext context) {
    final signedIn = _app.isSignedIn;
    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 36),
      physics: const BouncingScrollPhysics(),
      children: [
        Text(
          'INTERPRETER',
          style: AurType.label(context, letterSpacing: 2, color: aur.brassText),
        ),
        const SizedBox(height: 10),
        Text(
          'Two voices.\nOne conversation.',
          style: AurType.display(context, size: 43, height: 0.94),
        ),
        const SizedBox(height: 12),
        Text(
          'Speak naturally in your own language. AUREL listens live, translates the meaning with conversation context, and returns the other person’s words in the language you understand.',
          style: AurType.sansStyle(
            context,
            size: 12.5,
            color: aur.inkMuted,
            height: 1.55,
          ),
        ),
        const SizedBox(height: 24),
        AurSectionLabel(
          label: 'How are you talking?',
          trailing: Text(
            'SAME PHONE OR TWO PHONES',
            style: AurType.label(
              context,
              size: 7,
              letterSpacing: 1,
              color: aur.inkFaint,
            ),
          ),
        ),
        _ModeSwitch(
          solo: _solo,
          onChanged: (solo) {
            setState(
              () => _mode = solo ? _InterpreterMode.solo : _InterpreterMode.duo,
            );
          },
        ),
        const SizedBox(height: 18),
        if (_solo) ...[
          _LanguageField(
            label: 'Your language',
            caption: 'You speak this, and receive this language.',
            language: _languageFor(_myLanguage),
            onTap: () => _pickLanguage(
              title: 'Your language',
              current: _myLanguage,
              onSelected: (code) => setState(() => _myLanguage = code),
            ),
          ),
          const SizedBox(height: 10),
          _LanguageField(
            label: 'The other person',
            caption: 'They do not need the app. AUREL detects their speech.',
            language: _languageFor(_peerLanguage),
            onTap: () => _pickLanguage(
              title: 'The other person’s language',
              current: _peerLanguage,
              onSelected: (code) => setState(() => _peerLanguage = code),
            ),
          ),
          const SizedBox(height: 16),
          _AudioToggle(
            value: _audioEnabled,
            hasEarbuds: _app.hasDevice,
            route: _app.hasDevice ? _app.device.name : 'Phone speaker',
            onChanged: (value) => setState(() => _audioEnabled = value),
          ),
          const SizedBox(height: 18),
          AurCard(
            color: aur.brass.withValues(alpha: 0.07),
            borderColor: aur.brass.withValues(alpha: 0.18),
            padding: const EdgeInsets.all(15),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.hearing_rounded, size: 19, color: aur.brass),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'One-phone mode uses one microphone for both people. Direction follows the language AUREL hears. If a phrase is genuinely ambiguous, it is marked instead of played confidently in the wrong direction.',
                    style: AurType.sansStyle(
                      context,
                      size: 11,
                      color: aur.inkMuted,
                      height: 1.5,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 22),
          AurButton(
            label: 'Start interpreting',
            icon: Icons.graphic_eq_rounded,
            loading: _starting,
            onTap: _startSolo,
            expand: true,
          ),
        ] else ...[
          _DuoSwitch(
            create: _createDuo,
            onChanged: (create) => setState(() => _createDuo = create),
          ),
          const SizedBox(height: 14),
          if (!signedIn)
            AurCard(
              color: aur.brass.withValues(alpha: 0.07),
              borderColor: aur.brass.withValues(alpha: 0.2),
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Sign in for two phones',
                    style: AurType.display(context, size: 24),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Both people join one short-lived room. Each phone chooses its own language and audio output.',
                    style: AurType.sansStyle(
                      context,
                      size: 11.5,
                      color: aur.inkMuted,
                      height: 1.5,
                    ),
                  ),
                  const SizedBox(height: 12),
                  AurButton(
                    label: 'Sign in or create an account',
                    icon: Icons.person_outline_rounded,
                    style: AurButtonStyle.secondary,
                    onTap: _showSignIn,
                    small: true,
                  ),
                ],
              ),
            )
          else ...[
            if (!_createDuo)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: TextField(
                  controller: _codeController,
                  textCapitalization: TextCapitalization.characters,
                  maxLength: 8,
                  style: AurType.monoStyle(context, size: 22, color: aur.ink),
                  decoration: InputDecoration(
                    labelText: 'Conversation code',
                    hintText: 'ABCD2345',
                    counterText: '',
                    prefixIcon: Icon(Icons.key_rounded, color: aur.brass),
                  ),
                  onChanged: (_) => setState(() {}),
                ),
              ),
            _LanguageField(
              label: _createDuo ? 'Your language' : 'Your language',
              caption: _createDuo
                  ? 'You will speak and receive this language.'
                  : 'Your phone will receive translations in this language.',
              language: _languageFor(_myLanguage),
              onTap: () => _pickLanguage(
                title: 'Your language',
                current: _myLanguage,
                onSelected: (code) => setState(() => _myLanguage = code),
              ),
            ),
            if (_createDuo) ...[
              const SizedBox(height: 10),
              _LanguageField(
                label: 'Their language',
                caption:
                    'A starting guess. Their phone can choose another language.',
                language: _languageFor(_peerLanguage),
                onTap: () => _pickLanguage(
                  title: 'Their language',
                  current: _peerLanguage,
                  onSelected: (code) => setState(() => _peerLanguage = code),
                ),
              ),
            ],
            const SizedBox(height: 16),
            _AudioToggle(
              value: _audioEnabled,
              hasEarbuds: _app.hasDevice,
              route: _app.hasDevice ? _app.device.name : 'Phone speaker',
              onChanged: (value) => setState(() => _audioEnabled = value),
            ),
            const SizedBox(height: 18),
            AurCard(
              color: aur.surface.withValues(alpha: 0.55),
              padding: const EdgeInsets.all(15),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    _createDuo
                        ? Icons.people_outline_rounded
                        : Icons.link_rounded,
                    size: 19,
                    color: aur.brass,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      _createDuo
                          ? 'Start a room, then read the 8-character code to the other person. The code expires after two hours and can only admit one second person.'
                          : 'Enter the code from the other person’s phone. The host’s language is exchanged securely through the room.',
                      style: AurType.sansStyle(
                        context,
                        size: 11,
                        color: aur.inkMuted,
                        height: 1.5,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 20),
            AurButton(
              label: _createDuo
                  ? 'Create conversation code'
                  : 'Join conversation',
              icon: _createDuo ? Icons.add_link_rounded : Icons.login_rounded,
              loading: _starting,
              onTap: _createDuo ? _createDuoRoom : _joinDuoRoom,
              expand: true,
            ),
          ],
        ],
        const SizedBox(height: 18),
        Center(
          child: Text(
            'LIVE STT + CONTEXT TRANSLATION  ·  NO RAW AUDIO STORED',
            style: AurType.label(
              context,
              size: 6.7,
              letterSpacing: 0.9,
              color: aur.inkFaint,
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _createDuoRoom() => _startDuo();

  Future<void> _joinDuoRoom() => _joinDuo();

  Widget _buildWaiting(BuildContext context) {
    final aur = context.aur;
    final creator = _session?.role == 'creator';
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(24, 24, 24, 32),
      child: Column(
        children: [
          const SizedBox(height: 16),
          Container(
            width: 64,
            height: 64,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: aur.brass.withValues(alpha: 0.12),
              border: Border.all(color: aur.brass.withValues(alpha: 0.25)),
            ),
            child: Icon(Icons.people_alt_outlined, size: 27, color: aur.brass),
          ),
          const SizedBox(height: 20),
          Text(
            creator
                ? 'Waiting for the other phone'
                : 'Joining the conversation',
            textAlign: TextAlign.center,
            style: AurType.display(context, size: 33, height: 1.02),
          ),
          const SizedBox(height: 8),
          Text(
            creator
                ? 'Share this code. They open Interpreter → Two phones → Join, enter the code, and choose their language.'
                : 'The room is open. Keep this screen visible while the connection finishes.',
            textAlign: TextAlign.center,
            style: AurType.sansStyle(
              context,
              size: 12,
              color: aur.inkMuted,
              height: 1.55,
            ),
          ),
          if (creator && _code.isNotEmpty) ...[
            const SizedBox(height: 26),
            GestureDetector(
              onTap: () {
                Clipboard.setData(ClipboardData(text: _code));
                showAurToast(context, 'Code copied', icon: Icons.copy_rounded);
              },
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(vertical: 22),
                decoration: BoxDecoration(
                  color: aur.surface.withValues(alpha: 0.72),
                  borderRadius: BorderRadius.circular(22),
                  border: Border.all(color: aur.brass.withValues(alpha: 0.25)),
                ),
                child: Column(
                  children: [
                    Text(
                      'CONVERSATION CODE',
                      style: AurType.label(
                        context,
                        size: 7.2,
                        letterSpacing: 1.5,
                        color: aur.inkFaint,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      _code.split('').join(' '),
                      style: AurType.monoStyle(
                        context,
                        size: 30,
                        color: aur.brassText,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      'TAP TO COPY',
                      style: AurType.label(
                        context,
                        size: 6.8,
                        letterSpacing: 1.2,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
          const SizedBox(height: 22),
          _WaitingStatus(
            text: _agentReady
                ? (creator
                      ? 'Room ready · waiting for the second person'
                      : 'Connected · waiting for the host')
                : 'Opening the secure interpreter room…',
          ),
          if (_lastWarning.isNotEmpty) ...[
            const SizedBox(height: 14),
            Text(
              _lastWarning,
              textAlign: TextAlign.center,
              style: AurType.sansStyle(
                context,
                size: 11,
                color: aur.inkMuted,
                height: 1.5,
              ),
            ),
          ],
          const SizedBox(height: 26),
          Row(
            children: [
              Expanded(
                child: AurButton(
                  label: 'Cancel',
                  style: AurButtonStyle.secondary,
                  onTap: () => unawaited(_endSession()),
                  small: true,
                ),
              ),
              if (creator) ...[
                const SizedBox(width: 10),
                Expanded(
                  child: AurButton(
                    label: 'Copy code',
                    icon: Icons.copy_rounded,
                    onTap: () {
                      Clipboard.setData(ClipboardData(text: _code));
                      showAurToast(
                        context,
                        'Code copied',
                        icon: Icons.copy_rounded,
                      );
                    },
                    small: true,
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 18),
          Text(
            'The microphone is released until both phones are present.',
            textAlign: TextAlign.center,
            style: AurType.sansStyle(context, size: 10, color: aur.inkFaint),
          ),
        ],
      ),
    );
  }

  Widget _buildFailed(BuildContext context) {
    final aur = context.aur;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(24, 36, 24, 32),
      child: Column(
        children: [
          Icon(Icons.cloud_off_rounded, size: 38, color: aur.danger),
          const SizedBox(height: 18),
          Text(
            'Interpreter stopped',
            style: AurType.display(context, size: 35),
          ),
          const SizedBox(height: 10),
          Text(
            _error,
            textAlign: TextAlign.center,
            style: AurType.sansStyle(
              context,
              size: 12.5,
              color: aur.inkMuted,
              height: 1.55,
            ),
          ),
          const SizedBox(height: 22),
          Row(
            children: [
              Expanded(
                child: AurButton(
                  label: 'Retry',
                  icon: Icons.refresh_rounded,
                  onTap: () {
                    if (_session != null) {
                      _reconnectAttempts = 0;
                      unawaited(_tryReconnect());
                    } else {
                      setState(() => _stage = _InterpreterStage.setup);
                    }
                  },
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: AurButton(
                  label: 'Close',
                  style: AurButtonStyle.secondary,
                  onTap: () => unawaited(_endSession()),
                ),
              ),
            ],
          ),
          const SizedBox(height: 18),
          Text(
            _app.apiBaseUrl,
            style: AurType.monoStyle(context, size: 8, color: aur.inkFaint),
          ),
        ],
      ),
    );
  }

  Widget _buildCenteredState(
    BuildContext context, {
    required String title,
    required String caption,
    required IconData icon,
    bool spinner = false,
  }) {
    final aur = context.aur;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (spinner)
              SizedBox(
                width: 54,
                height: 54,
                child: CircularProgressIndicator(
                  strokeWidth: 1.6,
                  color: aur.brass,
                ),
              )
            else
              Icon(icon, size: 42, color: aur.brass),
            const SizedBox(height: 22),
            Text(
              title,
              textAlign: TextAlign.center,
              style: AurType.display(context, size: 34, height: 1.02),
            ),
            const SizedBox(height: 10),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 340),
              child: Text(
                caption,
                textAlign: TextAlign.center,
                style: AurType.sansStyle(
                  context,
                  size: 12,
                  color: aur.inkMuted,
                  height: 1.55,
                ),
              ),
            ),
            if (_lastWarning.isNotEmpty) ...[
              const SizedBox(height: 16),
              Text(
                _lastWarning,
                textAlign: TextAlign.center,
                style: AurType.sansStyle(
                  context,
                  size: 11,
                  color: aur.brassText,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildLive(BuildContext context) {
    final aur = context.aur;
    return Column(
      children: [
        if (_lastWarning.isNotEmpty)
          Container(
            margin: const EdgeInsets.fromLTRB(16, 4, 16, 2),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: aur.brass.withValues(alpha: 0.09),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: aur.brass.withValues(alpha: 0.18)),
            ),
            child: Row(
              children: [
                Icon(Icons.info_outline_rounded, size: 15, color: aur.brass),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _lastWarning,
                    style: AurType.sansStyle(
                      context,
                      size: 10.5,
                      color: aur.inkMuted,
                      height: 1.4,
                    ),
                  ),
                ),
                InkWell(
                  onTap: () => setState(() => _lastWarning = ''),
                  child: Icon(
                    Icons.close_rounded,
                    size: 15,
                    color: aur.inkFaint,
                  ),
                ),
              ],
            ),
          ),
        if (_speakingName != null && _speakingName!.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 7, bottom: 2),
            child: Text(
              '${_speakingName!.toUpperCase()} IS SPEAKING',
              style: AurType.label(
                context,
                size: 7,
                letterSpacing: 1.3,
                color: aur.brassText,
              ),
            ),
          ),
        if (_solo && _latestOutgoing != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: _ShowReplyCard(
              segment: _latestOutgoing!,
              language: _languageFor(
                _latestOutgoing!.targetLanguage ?? _peerLanguage,
              ).name,
              onClear: () => setState(() => _latestOutgoing = null),
            ),
          ),
        if (_playingSegmentId != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Material(
              color: aur.brass.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(14),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () {
                  _interruptSpeech();
                  unawaited(_applyMicState());
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 11,
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.mic_rounded, size: 17, color: aur.brassText),
                      const SizedBox(width: 9),
                      Expanded(
                        child: Text(
                          'AUREL is speaking · tap to cut in and speak',
                          style: AurType.sansStyle(
                            context,
                            size: 11.5,
                            weight: FontWeight.w500,
                            color: aur.brassText,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        Expanded(
          child: _segments.isEmpty
              ? _buildEmptyConversation(context)
              : ListView.builder(
                  controller: _scrollController,
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
                  physics: const BouncingScrollPhysics(),
                  itemCount: _segments.length,
                  itemBuilder: (context, index) {
                    final segment = _segments[index];
                    return _SegmentCard(
                      segment: segment,
                      targetLanguage: _targetLabel(segment),
                      playing: _playingSegmentId == segment.id,
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildEmptyConversation(BuildContext context) {
    final aur = context.aur;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.record_voice_over_outlined, size: 35, color: aur.brass),
            const SizedBox(height: 16),
            Text(
              'Start speaking',
              textAlign: TextAlign.center,
              style: AurType.display(context, size: 34),
            ),
            const SizedBox(height: 8),
            Text(
              _solo
                  ? 'Talk naturally. Both languages are detected from the one microphone.'
                  : 'Each person speaks into their own phone. Translations arrive in the language you chose.',
              textAlign: TextAlign.center,
              style: AurType.sansStyle(
                context,
                size: 12,
                color: aur.inkMuted,
                height: 1.55,
              ),
            ),
            const SizedBox(height: 16),
            AurChip(
              label: _agentReady ? 'LISTENING' : 'CONNECTING',
              color: _agentReady ? aur.success : aur.brass,
              leadingDot: true,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildControls(BuildContext context) {
    final aur = context.aur;
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 4, 16, 12),
      padding: const EdgeInsets.fromLTRB(10, 9, 10, 9),
      decoration: BoxDecoration(
        color: aur.surface.withValues(alpha: 0.86),
        borderRadius: BorderRadius.circular(25),
        border: Border.all(color: aur.hairline.withValues(alpha: 0.9)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: aur.isDark ? 0.32 : 0.07),
            blurRadius: 22,
            offset: const Offset(0, 9),
          ),
        ],
      ),
      child: Row(
        children: [
          _RoundControl(
            icon: _muted ? Icons.mic_off_rounded : Icons.mic_none_rounded,
            label: _muted ? 'Unmute' : 'Mute',
            tint: _muted ? aur.danger : aur.inkMuted,
            onTap: _toggleMute,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: GestureDetector(
              onTap: () => unawaited(_endSession()),
              child: Container(
                height: 52,
                decoration: BoxDecoration(
                  gradient: const LinearGradient(
                    colors: [Color(0xFFF09A8A), Color(0xFFD96553)],
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                  ),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const Icon(
                      Icons.call_end_rounded,
                      size: 18,
                      color: Colors.white,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      'End',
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
          _RoundControl(
            icon: _audioEnabled
                ? Icons.volume_up_rounded
                : Icons.volume_off_rounded,
            label: _audioEnabled ? 'Audio' : 'Text',
            tint: _audioEnabled ? aur.brass : aur.inkFaint,
            onTap: _toggleAudio,
          ),
        ],
      ),
    );
  }

  String _targetLabel(_Segment segment) {
    final source = _languageFor(segment.sourceLanguage).name;
    final fallback = segment.mine ? _peerLanguage : _myLanguage;
    final target = _languageFor(segment.targetLanguage ?? fallback).name;
    return '$source → $target';
  }

  Future<void> _pickLanguage({
    required String title,
    required String current,
    required ValueChanged<String> onSelected,
  }) async {
    final selected = await showAurSheet<String>(
      context: context,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: AurType.display(context, size: 30)),
          const SizedBox(height: 12),
          ..._languages.map(
            (language) => ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(
                language.code == current
                    ? Icons.radio_button_checked_rounded
                    : Icons.radio_button_unchecked_rounded,
                size: 19,
                color: language.code == current
                    ? context.aur.brass
                    : context.aur.inkFaint,
              ),
              title: Text(
                language.name,
                style: AurType.sansStyle(
                  context,
                  size: 14,
                  weight: FontWeight.w500,
                ),
              ),
              subtitle: Text(
                language.native,
                style: AurType.sansStyle(
                  context,
                  size: 11,
                  color: context.aur.inkMuted,
                ),
              ),
              onTap: () => Navigator.of(context).pop(language.code),
            ),
          ),
        ],
      ),
    );
    if (selected != null) onSelected(selected);
  }
}

// ---------------------------------------------------------------------------
// Data models
// ---------------------------------------------------------------------------

class _Segment {
  const _Segment({
    required this.id,
    required this.index,
    required this.seq,
    required this.role,
    required this.speakerName,
    required this.sourceLanguage,
    required this.targetLanguage,
    required this.original,
    required this.translation,
    required this.partial,
    this.ambiguous = false,
    this.play = 'none',
  });

  final String id;
  final int index;
  final int seq;
  final String role;
  final String speakerName;
  final String sourceLanguage;
  final String? targetLanguage;
  final String original;
  final String translation;
  final bool partial;
  final bool ambiguous;
  final String play;

  bool get mine => role == 'self';
}

class _SpeechJob {
  const _SpeechJob({
    required this.segmentId,
    required this.text,
    required this.language,
  });
  final String segmentId;
  final String text;
  final String language;
}

// ---------------------------------------------------------------------------
// Widgets
// ---------------------------------------------------------------------------

class _ShowReplyCard extends StatelessWidget {
  const _ShowReplyCard({
    required this.segment,
    required this.language,
    required this.onClear,
  });

  final _Segment segment;
  final String language;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    const ink = Color(0xFF13110D);
    final label = 'Show this to them. $language. ${segment.translation}';
    return Semantics(
      liveRegion: true,
      label: label,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(18, 14, 12, 18),
        decoration: BoxDecoration(
          color: const Color(0xFFF3EFE6),
          borderRadius: BorderRadius.circular(22),
          border: Border.all(
            color: context.aur.brass.withValues(alpha: 0.55),
            width: 1.2,
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.22),
              blurRadius: 24,
              offset: const Offset(0, 10),
            ),
          ],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(
                  Icons.chat_bubble_outline_rounded,
                  size: 16,
                  color: Color(0xFF6A5526),
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    'SHOW THIS TO THEM · ${language.toUpperCase()}',
                    style: const TextStyle(
                      color: Color(0xFF6A5526),
                      fontSize: 9,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 1.2,
                    ),
                  ),
                ),
                IconButton(
                  onPressed: onClear,
                  tooltip: 'Clear translated reply',
                  constraints: const BoxConstraints.tightFor(
                    width: 44,
                    height: 44,
                  ),
                  icon: const Icon(
                    Icons.close_rounded,
                    size: 19,
                    color: Color(0xFF6A5526),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              segment.translation,
              maxLines: 6,
              overflow: TextOverflow.ellipsis,
              style: AurType.display(
                context,
                size: 27,
                height: 1.08,
              ).copyWith(color: ink),
            ),
          ],
        ),
      ),
    );
  }
}

class _LiveTopBar extends StatelessWidget {
  const _LiveTopBar({
    required this.stage,
    required this.seconds,
    required this.audioEnabled,
    required this.peerName,
    required this.onClose,
    required this.onAudio,
  });

  final _InterpreterStage stage;
  final int seconds;
  final bool audioEnabled;
  final String? peerName;
  final VoidCallback onClose;
  final VoidCallback onAudio;

  @override
  Widget build(BuildContext context) {
    final aur = context.aur;
    final live = stage == _InterpreterStage.live;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
      child: Row(
        children: [
          GlassIconButton(
            icon: Icons.close_rounded,
            tooltip: 'End conversation',
            size: 40,
            onTap: onClose,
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
                        color: live ? aur.success : aur.brass,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 7),
                    Text(
                      'INTERPRETER',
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
                      formatDuration(Duration(seconds: seconds)),
                      style: AurType.monoStyle(
                        context,
                        size: 10.5,
                        color: aur.inkMuted,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  live
                      ? (peerName == null || peerName!.isEmpty
                            ? 'LIVE · SPEAK NATURALLY'
                            : 'LIVE · WITH ${peerName!.toUpperCase()}')
                      : 'CONNECTING',
                  style: AurType.label(
                    context,
                    size: 6.8,
                    letterSpacing: 1.2,
                    color: aur.inkFaint,
                  ),
                ),
              ],
            ),
          ),
          GlassIconButton(
            icon: audioEnabled
                ? Icons.volume_up_rounded
                : Icons.volume_off_rounded,
            tooltip: audioEnabled
                ? 'Mute translated speech'
                : 'Play translated speech',
            size: 40,
            color: audioEnabled ? aur.brass : aur.inkMuted,
            onTap: onAudio,
          ),
        ],
      ),
    );
  }
}

class _ModeSwitch extends StatelessWidget {
  const _ModeSwitch({required this.solo, required this.onChanged});
  final bool solo;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final aur = context.aur;
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: aur.surface.withValues(alpha: 0.65),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: aur.hairline),
      ),
      child: Row(
        children: [
          _ModeOption(
            selected: solo,
            icon: Icons.phone_android_rounded,
            title: 'One phone',
            caption: 'Other person has no app',
            onTap: () => onChanged(true),
          ),
          _ModeOption(
            selected: !solo,
            icon: Icons.people_outline_rounded,
            title: 'Two phones',
            caption: 'Each person hears their language',
            onTap: () => onChanged(false),
          ),
        ],
      ),
    );
  }
}

class _ModeOption extends StatelessWidget {
  const _ModeOption({
    required this.selected,
    required this.icon,
    required this.title,
    required this.caption,
    required this.onTap,
  });

  final bool selected;
  final IconData icon;
  final String title;
  final String caption;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final aur = context.aur;
    return Expanded(
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          padding: const EdgeInsets.fromLTRB(10, 11, 10, 10),
          decoration: BoxDecoration(
            color: selected ? aur.ink : Colors.transparent,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            children: [
              Icon(icon, size: 20, color: selected ? aur.bg : aur.inkMuted),
              const SizedBox(height: 6),
              Text(
                title,
                textAlign: TextAlign.center,
                style: AurType.sansStyle(
                  context,
                  size: 11.5,
                  weight: FontWeight.w600,
                  color: selected ? aur.bg : aur.ink,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                caption,
                textAlign: TextAlign.center,
                maxLines: 2,
                style: AurType.sansStyle(
                  context,
                  size: 8.5,
                  color: selected
                      ? aur.bg.withValues(alpha: 0.62)
                      : aur.inkFaint,
                  height: 1.3,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DuoSwitch extends StatelessWidget {
  const _DuoSwitch({required this.create, required this.onChanged});
  final bool create;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final aur = context.aur;
    return Row(
      children: [
        Expanded(
          child: _SmallSegment(
            selected: create,
            label: 'Create a room',
            icon: Icons.add_link_rounded,
            onTap: () => onChanged(true),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: _SmallSegment(
            selected: !create,
            label: 'Join with code',
            icon: Icons.login_rounded,
            onTap: () => onChanged(false),
          ),
        ),
        const SizedBox(width: 8),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(7),
            border: Border.all(color: aur.hairline),
          ),
          child: Text(
            'SECURE',
            style: AurType.label(
              context,
              size: 6.5,
              letterSpacing: 1,
              color: aur.inkFaint,
            ),
          ),
        ),
      ],
    );
  }
}

class _SmallSegment extends StatelessWidget {
  const _SmallSegment({
    required this.selected,
    required this.label,
    required this.icon,
    required this.onTap,
  });
  final bool selected;
  final String label;
  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final aur = context.aur;
    return Material(
      color: selected ? aur.brass.withValues(alpha: 0.13) : Colors.transparent,
      shape: StadiumBorder(
        side: BorderSide(
          color: selected ? aur.brass.withValues(alpha: 0.35) : aur.hairline,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                icon,
                size: 15,
                color: selected ? aur.brassText : aur.inkMuted,
              ),
              const SizedBox(width: 5),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AurType.sansStyle(
                    context,
                    size: 10.5,
                    weight: FontWeight.w500,
                    color: selected ? aur.brassText : aur.inkMuted,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _LanguageField extends StatelessWidget {
  const _LanguageField({
    required this.label,
    required this.caption,
    required this.language,
    required this.onTap,
  });

  final String label;
  final String caption;
  final _Language language;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final aur = context.aur;
    return AurCard(
      padding: const EdgeInsets.fromLTRB(15, 12, 13, 12),
      onTap: onTap,
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label.toUpperCase(),
                  style: AurType.label(
                    context,
                    size: 6.8,
                    letterSpacing: 1.2,
                    color: aur.inkFaint,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  '${language.name} · ${language.native}',
                  style: AurType.sansStyle(
                    context,
                    size: 14,
                    weight: FontWeight.w500,
                    color: aur.ink,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  caption,
                  style: AurType.sansStyle(
                    context,
                    size: 9.8,
                    color: aur.inkMuted,
                    height: 1.35,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          Icon(Icons.keyboard_arrow_down_rounded, size: 21, color: aur.brass),
        ],
      ),
    );
  }
}

class _AudioToggle extends StatelessWidget {
  const _AudioToggle({
    required this.value,
    required this.hasEarbuds,
    required this.route,
    required this.onChanged,
  });

  final bool value;
  final bool hasEarbuds;
  final String route;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final aur = context.aur;
    return Container(
      padding: const EdgeInsets.fromLTRB(13, 11, 8, 11),
      decoration: BoxDecoration(
        color: aur.surface.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: aur.hairline),
      ),
      child: Row(
        children: [
          Icon(
            value ? Icons.volume_up_rounded : Icons.volume_off_rounded,
            size: 19,
            color: value ? aur.brass : aur.inkFaint,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Speak translations aloud',
                  style: AurType.sansStyle(
                    context,
                    size: 12,
                    weight: FontWeight.w500,
                    color: aur.ink,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  hasEarbuds
                      ? 'Through $route · microphone pauses only for phone-speaker playback'
                      : 'Through the phone speaker · microphone pauses while it speaks',
                  style: AurType.sansStyle(
                    context,
                    size: 9.3,
                    color: aur.inkMuted,
                    height: 1.35,
                  ),
                ),
              ],
            ),
          ),
          Switch.adaptive(
            value: value,
            onChanged: onChanged,
            activeTrackColor: aur.brass,
          ),
        ],
      ),
    );
  }
}

class _WaitingStatus extends StatelessWidget {
  const _WaitingStatus({required this.text});
  final String text;

  @override
  Widget build(BuildContext context) {
    final aur = context.aur;
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        SizedBox(
          width: 13,
          height: 13,
          child: CircularProgressIndicator(strokeWidth: 1.4, color: aur.brass),
        ),
        const SizedBox(width: 9),
        Flexible(
          child: Text(
            text,
            style: AurType.sansStyle(context, size: 11, color: aur.inkMuted),
          ),
        ),
      ],
    );
  }
}

class _SegmentCard extends StatelessWidget {
  const _SegmentCard({
    required this.segment,
    required this.targetLanguage,
    required this.playing,
  });

  final _Segment segment;
  final String targetLanguage;
  final bool playing;

  @override
  Widget build(BuildContext context) {
    final aur = context.aur;
    final mine = segment.mine;
    final accent = mine ? aur.inkMuted : aur.brass;
    final original = segment.original.trim();
    final translation = segment.translation.trim();
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        width: double.infinity,
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.fromLTRB(14, 11, 14, 12),
        decoration: BoxDecoration(
          color: mine
              ? aur.surface.withValues(alpha: 0.42)
              : aur.brass.withValues(alpha: 0.065),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: mine
                ? aur.hairline.withValues(alpha: 0.8)
                : aur.brass.withValues(alpha: 0.2),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 5,
                  height: 5,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: segment.partial ? aur.brass : accent,
                  ),
                ),
                const SizedBox(width: 7),
                Text(
                  (mine ? 'YOU' : segment.speakerName).toUpperCase(),
                  style: AurType.label(
                    context,
                    size: 6.8,
                    letterSpacing: 1.2,
                    color: segment.partial ? aur.brassText : accent,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    targetLanguage,
                    style: AurType.label(
                      context,
                      size: 6.2,
                      letterSpacing: 0.8,
                      color: aur.inkFaint,
                    ),
                  ),
                ),
                if (playing)
                  Icon(Icons.volume_up_rounded, size: 14, color: aur.brass)
                else if (segment.partial)
                  Text(
                    'LIVE',
                    style: AurType.label(
                      context,
                      size: 6.2,
                      letterSpacing: 1,
                      color: aur.brass,
                    ),
                  ),
                if (segment.ambiguous) ...[
                  const SizedBox(width: 6),
                  Text(
                    'UNCERTAIN',
                    style: AurType.label(
                      context,
                      size: 5.8,
                      letterSpacing: 0.8,
                      color: aur.danger,
                    ),
                  ),
                ],
              ],
            ),
            if (original.isNotEmpty) ...[
              const SizedBox(height: 5),
              Text(
                original,
                style: AurType.sansStyle(
                  context,
                  size: 10.5,
                  color: aur.inkMuted,
                  height: 1.4,
                ),
              ),
            ],
            const SizedBox(height: 5),
            if (segment.partial && translation.isEmpty)
              Text(
                'Translating when the thought is complete…',
                style: AurType.serifText(
                  context,
                  size: 13,
                  style: FontStyle.italic,
                  color: aur.inkFaint,
                ),
              )
            else
              Text(
                translation,
                style: AurType.serifText(context, size: 18, height: 1.32),
              ),
            if (!mine && !segment.partial && translation.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  playing ? 'Playing in your language' : 'You hear this',
                  style: AurType.sansStyle(
                    context,
                    size: 8.6,
                    color: aur.inkFaint,
                  ),
                ),
              ),
            if (mine && !segment.partial && translation.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  'They hear this',
                  style: AurType.sansStyle(
                    context,
                    size: 8.6,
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

class _EndMetric extends StatelessWidget {
  const _EndMetric({required this.label, required this.value});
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

class _RoundControl extends StatelessWidget {
  const _RoundControl({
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
      borderRadius: BorderRadius.circular(15),
      child: SizedBox(
        width: 59,
        height: 52,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 20, color: tint),
            const SizedBox(height: 3),
            Text(
              label,
              style: AurType.sansStyle(context, size: 8.2, color: aur.inkFaint),
            ),
          ],
        ),
      ),
    );
  }
}
