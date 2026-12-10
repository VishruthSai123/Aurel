/// One and only one observable state for AUREL Eyes.
enum VisionPhase {
  idle,
  arming,
  listening,
  finalizing,
  transcribing,
  analyzing,
  speaking,
  error,
}

typedef VisionPhaseTransition =
    void Function(VisionPhase from, VisionPhase to, String reason);

/// Explicit press-to-talk state machine for AUREL Eyes.
///
/// The recorder is armed on press. A release during arming is remembered, so
/// the recorder cannot be left hot if the native microphone starts a little
/// late. All other transitions are one-way and idempotent.
class VisionStateMachine {
  VisionStateMachine({this.onTransition});

  final VisionPhaseTransition? onTransition;

  VisionPhase _phase = VisionPhase.idle;
  bool _releasePending = false;

  VisionPhase get phase => _phase;
  bool get releasePending => _releasePending;
  bool get isBusy =>
      _phase == VisionPhase.arming ||
      _phase == VisionPhase.listening ||
      _phase == VisionPhase.finalizing ||
      _phase == VisionPhase.transcribing ||
      _phase == VisionPhase.analyzing;
  bool get canArm =>
      _phase == VisionPhase.idle ||
      _phase == VisionPhase.error ||
      _phase == VisionPhase.speaking;
  bool get canAnalyze =>
      _phase == VisionPhase.idle ||
      _phase == VisionPhase.error ||
      _phase == VisionPhase.finalizing ||
      _phase == VisionPhase.transcribing;

  void _set(VisionPhase next, String reason) {
    if (_phase == next) return;
    final previous = _phase;
    _phase = next;
    onTransition?.call(previous, next, reason);
  }

  void arm() {
    if (!canArm) return;
    _releasePending = false;
    _set(VisionPhase.arming, 'press');
  }

  void armed() {
    if (_phase == VisionPhase.arming) {
      _set(VisionPhase.listening, 'recorder live');
    }
  }

  /// Called on pointer release. If the recorder is still arming, remember the
  /// release and let [armed] trigger the finalization path.
  void requestRelease() {
    if (_phase == VisionPhase.arming) {
      _releasePending = true;
      return;
    }
    if (_phase == VisionPhase.listening) {
      _set(VisionPhase.finalizing, 'release');
    }
  }

  bool consumeReleasePending() {
    if (!_releasePending) return false;
    _releasePending = false;
    return true;
  }

  void transcriptionStarted() {
    if (_phase == VisionPhase.finalizing) {
      _set(VisionPhase.transcribing, 'transcription started');
    }
  }

  void analysisStarted() {
    if (canAnalyze) {
      _set(VisionPhase.analyzing, 'analysis started');
    }
  }

  void speakingStarted() {
    if (_phase == VisionPhase.analyzing ||
        _phase == VisionPhase.error ||
        _phase == VisionPhase.idle) {
      _set(VisionPhase.speaking, 'speech started');
    }
  }

  void finish() {
    _releasePending = false;
    if (_phase != VisionPhase.idle) {
      _set(VisionPhase.idle, 'finished');
    }
  }

  void fail(String reason) {
    _releasePending = false;
    if (_phase != VisionPhase.error) {
      _set(VisionPhase.error, reason);
    }
  }
}
