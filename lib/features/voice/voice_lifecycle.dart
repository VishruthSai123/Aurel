import 'dart:async';

/// Explicit live-conversation states. The audio pipeline and the UI both read
/// this state machine so microphone, STT, playback and interruption decisions
/// cannot drift into contradictory combinations.
enum VoicePhase {
  idle,
  connecting,
  listening,
  speechDetected,
  processing,
  generatingResponse,
  speaking,
  interruptionCandidate,
  interrupted,
  resumingListening,
  recovering,
  muted,
  error,
  ended,
}

/// The agent's conversational state reported by LiveKit.
enum VoiceAgentTurn { initializing, idle, listening, thinking, speaking }

typedef VoiceTransition =
    void Function(VoicePhase from, VoicePhase to, String reason);

/// Pure state machine for the live voice screen.
///
/// Normal STT is not a client concern: LiveKit's agent pipeline holds STT
/// events while the agent is speaking and only releases them after the
/// adaptive interruption detector accepts a genuine user barge-in. This class
/// mirrors those authoritative transitions. The screen additionally closes
/// the microphone track for the whole spoken answer to guarantee that TTS can
/// never be transcribed as a second turn; the explicit Interrupt button opens
/// the mic again.
class VoiceLifecycle {
  VoiceLifecycle({this.onTransition});

  final VoiceTransition? onTransition;

  VoicePhase _phase = VoicePhase.idle;
  bool _muted = false;
  bool _hasConversation = false;
  bool _userOverlappedAgent = false;

  VoicePhase get phase => _phase;
  bool get muted => _muted;
  bool get hasConversation => _hasConversation;

  bool get isAgentSpeaking =>
      _phase == VoicePhase.speaking ||
      _phase == VoicePhase.interruptionCandidate;

  bool get isLive =>
      _phase == VoicePhase.listening ||
      _phase == VoicePhase.speechDetected ||
      _phase == VoicePhase.processing ||
      _phase == VoicePhase.generatingResponse ||
      _phase == VoicePhase.speaking ||
      _phase == VoicePhase.interruptionCandidate ||
      _phase == VoicePhase.interrupted ||
      _phase == VoicePhase.resumingListening;

  void _set(VoicePhase next, String reason) {
    if (_phase == next) return;
    final previous = _phase;
    _phase = next;
    onTransition?.call(previous, next, reason);
  }

  void start() {
    _userOverlappedAgent = false;
    _hasConversation = false;
    _set(VoicePhase.connecting, 'session start');
  }

  void sessionStarted({required bool muted}) {
    _muted = muted;
    _set(muted ? VoicePhase.muted : VoicePhase.listening, 'session connected');
  }

  void setMuted(bool value) {
    _muted = value;
    if (value) {
      if (_phase == VoicePhase.connecting ||
          _phase == VoicePhase.listening ||
          _phase == VoicePhase.speechDetected ||
          _phase == VoicePhase.processing ||
          _phase == VoicePhase.resumingListening) {
        _set(VoicePhase.muted, 'microphone muted');
      }
    } else if (_phase == VoicePhase.muted) {
      _set(VoicePhase.listening, 'microphone unmuted');
    }
  }

  /// Called when the local participant is confirmed as an active speaker.
  void userSpeechStarted() {
    switch (_phase) {
      case VoicePhase.speaking:
        _userOverlappedAgent = true;
        _set(VoicePhase.interruptionCandidate, 'user speech over agent');
      case VoicePhase.listening:
      case VoicePhase.resumingListening:
        _set(VoicePhase.speechDetected, 'user speech detected');
      case VoicePhase.interrupted:
        _set(VoicePhase.speechDetected, 'user resumed speaking');
      default:
        break;
    }
  }

  /// Called when local speech activity has stopped.
  void userSpeechEnded() {
    if (_phase == VoicePhase.speechDetected ||
        _phase == VoicePhase.interruptionCandidate) {
      _set(VoicePhase.processing, 'user finished speaking');
    }
  }

  /// A short noise/echo burst was rejected before it became a candidate.
  void interruptionCandidateRejected() {
    if (_phase == VoicePhase.interruptionCandidate) {
      _userOverlappedAgent = false;
      _set(VoicePhase.speaking, 'interruption candidate rejected');
    }
  }

  void manualInterrupt() {
    if (_phase == VoicePhase.speaking ||
        _phase == VoicePhase.interruptionCandidate ||
        _phase == VoicePhase.generatingResponse) {
      _userOverlappedAgent = true;
      _set(VoicePhase.interrupted, 'manual interrupt');
    }
  }

  void applyAgentTurn(
    VoiceAgentTurn turn, {
    required bool connected,
    required bool hasConversation,
  }) {
    _hasConversation = _hasConversation || hasConversation;
    if (!connected) return;

    switch (turn) {
      case VoiceAgentTurn.speaking:
        _userOverlappedAgent = false;
        _set(VoicePhase.speaking, 'agent speaking');
      case VoiceAgentTurn.thinking:
        if (_userOverlappedAgent) {
          _set(VoicePhase.interrupted, 'barge-in accepted');
        } else {
          _set(VoicePhase.generatingResponse, 'agent generating response');
        }
      case VoiceAgentTurn.listening:
        if (_phase == VoicePhase.speechDetected) {
          // The local speaker is still talking; wait for the active-speaker
          // event to close the turn instead of flipping to listening early.
          return;
        }
        if (_phase == VoicePhase.speaking ||
            _phase == VoicePhase.interruptionCandidate ||
            _phase == VoicePhase.interrupted ||
            _phase == VoicePhase.generatingResponse ||
            _phase == VoicePhase.processing) {
          _set(VoicePhase.resumingListening, 'agent playback finished');
        } else {
          _set(
            _muted ? VoicePhase.muted : VoicePhase.listening,
            _phase == VoicePhase.recovering ? 'recovered' : 'agent listening',
          );
        }
      case VoiceAgentTurn.initializing:
        // Keep the existing state; the agent is still waking up.
        return;
      case VoiceAgentTurn.idle:
        if (_phase == VoicePhase.ended || _phase == VoicePhase.speechDetected) {
          return;
        }
        _set(_muted ? VoicePhase.muted : VoicePhase.listening, 'agent ready');
    }
  }

  /// Playback has stopped and the output device has had a moment to drain.
  void playbackSettled() {
    if (_phase == VoicePhase.resumingListening ||
        _phase == VoicePhase.interrupted) {
      _userOverlappedAgent = false;
      _set(
        _muted ? VoicePhase.muted : VoicePhase.listening,
        'playback settled',
      );
    }
  }

  void beginRecovery(String reason) {
    if (_phase == VoicePhase.ended || _phase == VoicePhase.error) return;
    _set(VoicePhase.recovering, reason);
  }

  void recoverySucceeded({required bool muted}) {
    _muted = muted;
    _userOverlappedAgent = false;
    _set(muted ? VoicePhase.muted : VoicePhase.listening, 'recovered');
  }

  void fail(String reason) {
    _set(VoicePhase.error, reason);
  }

  void end() {
    _set(VoicePhase.ended, 'session ended');
  }

  void backToIdle() {
    _userOverlappedAgent = false;
    _set(VoicePhase.idle, 'session reset');
  }
}

/// Stages that can stall while opening a live voice session.
enum VoiceStartStage { token, room, audio }

enum VoiceFailureKind {
  backendUnreachable,
  authRequired,
  quotaExceeded,
  livekitUnavailable,
  tokenRejected,
  agentUnavailable,
  microphoneDenied,
  audioRoute,
  timedOut,
  unknown,
}

extension VoiceFailureKindLabel on VoiceFailureKind {
  String get label => switch (this) {
    VoiceFailureKind.backendUnreachable => 'BACKEND UNREACHABLE',
    VoiceFailureKind.authRequired => 'SIGN-IN REQUIRED',
    VoiceFailureKind.quotaExceeded => 'USAGE LIMIT',
    VoiceFailureKind.livekitUnavailable => 'LIVEKIT UNREACHABLE',
    VoiceFailureKind.tokenRejected => 'ROOM TOKEN REJECTED',
    VoiceFailureKind.agentUnavailable => 'VOICE AGENT UNAVAILABLE',
    VoiceFailureKind.microphoneDenied => 'MICROPHONE BLOCKED',
    VoiceFailureKind.audioRoute => 'AUDIO ROUTE FAILED',
    VoiceFailureKind.timedOut => 'CONNECTION TIMED OUT',
    VoiceFailureKind.unknown => 'CONNECTION FAILED',
  };
}

class VoiceFailure {
  const VoiceFailure(this.kind, this.message);

  final VoiceFailureKind kind;
  final String message;

  String get label => kind.label;
}

/// One startup budget split into stages. The stage durations add up to less
/// than [total], leaving a small teardown margin inside the hard deadline.
class VoiceStartupBudget {
  const VoiceStartupBudget({
    this.token = const Duration(seconds: 12),
    this.room = const Duration(seconds: 22),
    this.agentJoin = const Duration(seconds: 15),
    this.audio = const Duration(seconds: 8),
    this.total = const Duration(seconds: 45),
  });

  final Duration token;
  final Duration room;
  final Duration agentJoin;
  final Duration audio;
  final Duration total;

  bool get fitsInsideTotal =>
      token + room + audio <= total && agentJoin <= total;
}

/// Converts a low-level start failure into a short, actionable product error.
/// Nothing here exposes a raw provider or LiveKit exception to the UI.
VoiceFailure classifyVoiceStartFailure({
  required VoiceStartStage stage,
  required bool timedOut,
  required bool roomConnected,
  required bool agentJoined,
  String? apiCode,
  String? apiMessage,
}) {
  final code = (apiCode ?? '').toLowerCase();
  final message = (apiMessage ?? '').trim();

  if (stage == VoiceStartStage.token) {
    if (code == 'quota_exceeded') {
      return VoiceFailure(
        VoiceFailureKind.quotaExceeded,
        message.isEmpty
            ? 'Your voice allowance is used up. Open Plans to continue.'
            : message,
      );
    }
    if (code == 'session_active') {
      return VoiceFailure(
        VoiceFailureKind.quotaExceeded,
        message.isEmpty
            ? 'A voice session is still open. Retry to close it and start again.'
            : message,
      );
    }
    if (code == 'auth_required' ||
        code == 'unauthorized' ||
        code == 'invalid_token') {
      return VoiceFailure(
        VoiceFailureKind.authRequired,
        message.isEmpty
            ? 'Sign in again before starting a live conversation.'
            : message,
      );
    }
    if (timedOut) {
      return const VoiceFailure(
        VoiceFailureKind.backendUnreachable,
        'The AUREL backend did not answer in time. Check that it is running and reachable, then retry.',
      );
    }
    return VoiceFailure(
      VoiceFailureKind.backendUnreachable,
      message.isEmpty
          ? 'The AUREL backend could not issue a voice token. Retry in a moment.'
          : message,
    );
  }

  if (stage == VoiceStartStage.room) {
    if (timedOut && roomConnected && !agentJoined) {
      return const VoiceFailure(
        VoiceFailureKind.agentUnavailable,
        'The room opened, but the AUREL voice agent did not join. Start the backend agent and retry.',
      );
    }
    if (timedOut && !roomConnected) {
      return const VoiceFailure(
        VoiceFailureKind.livekitUnavailable,
        'LiveKit did not open the room in time. Check the network and LiveKit configuration, then retry.',
      );
    }
    if (roomConnected && !agentJoined) {
      return const VoiceFailure(
        VoiceFailureKind.agentUnavailable,
        'The room opened, but the AUREL voice agent did not join. Start the backend agent and retry.',
      );
    }
    if (!roomConnected) {
      return const VoiceFailure(
        VoiceFailureKind.tokenRejected,
        'LiveKit could not accept the room connection. Retry; if it persists, check the LiveKit key and secret.',
      );
    }
    return VoiceFailure(
      VoiceFailureKind.unknown,
      message.isEmpty
          ? 'The voice room connected, but startup did not finish. Retry.'
          : message,
    );
  }

  return const VoiceFailure(
    VoiceFailureKind.audioRoute,
    'The room connected, but the microphone or audio route could not start. Check microphone permission and Bluetooth, then retry.',
  );
}

/// Debounces active-speaker signals so a click, keyboard tap or one-word
/// background noise cannot even enter the interruption-candidate state.
class InterruptionGate {
  InterruptionGate({
    this.minSpeech = const Duration(milliseconds: 800),
    this.minAudioLevel = 0.02,
  });

  final Duration minSpeech;
  final double minAudioLevel;

  DateTime? _speechStartedAt;

  bool update({
    required bool speaking,
    required double audioLevel,
    required DateTime now,
  }) {
    if (!speaking || audioLevel < minAudioLevel) {
      _speechStartedAt = null;
      return false;
    }
    _speechStartedAt ??= now;
    return now.difference(_speechStartedAt!) >= minSpeech;
  }

  void reset() {
    _speechStartedAt = null;
  }
}

/// Small helper that owns the single short timer used to let the remote audio
/// device drain after LiveKit reports that playout finished.
class PlaybackSettleGate {
  PlaybackSettleGate({this.settle = const Duration(milliseconds: 180)});

  final Duration settle;
  Timer? _timer;

  void schedule(void Function() onSettled) {
    _timer?.cancel();
    _timer = Timer(settle, onSettled);
  }

  void cancel() {
    _timer?.cancel();
    _timer = null;
  }

  void dispose() {
    _timer?.cancel();
    _timer = null;
  }
}
