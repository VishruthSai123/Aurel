/// Pure routing rules for the one-phone and two-phone interpreter.
///
/// Solo mode has one microphone and two people. Incoming peer speech is the
/// only direction that may be spoken. The AUREL user's reply is display-only
/// so the translation can be shown to the other person without leaking audio.
class InterpreterRouting {
  const InterpreterRouting._();

  static bool shouldSpeak({
    required bool solo,
    required String role,
    required String play,
    required bool partial,
    required bool ambiguous,
  }) {
    if (partial || ambiguous) return false;
    if (role == 'peer') return play == 'receive';
    // Legacy two-phone servers could ask a phone to speak its own outbound
    // turn. Solo mode must never take that path.
    return !solo && play == 'speaker';
  }

  static bool shouldShowReply({
    required bool solo,
    required String role,
    required bool partial,
    required bool ambiguous,
    required String translation,
  }) {
    return solo &&
        role == 'self' &&
        !partial &&
        !ambiguous &&
        translation.trim().isNotEmpty;
  }

  static bool isIncomingSegment({required String role}) => role == 'peer';

  static bool shouldInterruptForNewer({
    required String? playingSegmentId,
    required String nextSegmentId,
  }) {
    return playingSegmentId != null && playingSegmentId != nextSegmentId;
  }
}

/// Keeps a final segment from playing twice automatically.
///
/// Manual replay (the audio toggle) is allowed to reuse the latest incoming
/// segment. Automatic delivery is accepted once per segment id.
class InterpreterSpeechLedger {
  final Set<String> _accepted = <String>{};

  bool accept(String segmentId, {bool manual = false}) {
    if (!manual && _accepted.contains(segmentId)) return false;
    _accepted.add(segmentId);
    return true;
  }

  void clear() => _accepted.clear();
}
