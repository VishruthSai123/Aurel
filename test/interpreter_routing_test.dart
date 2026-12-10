import 'package:aurel/features/tools/interpreter_routing.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('solo interpreter routing', () {
    test('peer final speech is spoken exactly through the receive path', () {
      expect(
        InterpreterRouting.shouldSpeak(
          solo: true,
          role: 'peer',
          play: 'receive',
          partial: false,
          ambiguous: false,
        ),
        isTrue,
      );
    });

    test('the user reply is never spoken, even with the legacy speaker flag', () {
      expect(
        InterpreterRouting.shouldSpeak(
          solo: true,
          role: 'self',
          play: 'speaker',
          partial: false,
          ambiguous: false,
        ),
        isFalse,
      );
      expect(
        InterpreterRouting.shouldSpeak(
          solo: true,
          role: 'self',
          play: 'receive',
          partial: false,
          ambiguous: false,
        ),
        isFalse,
      );
    });

    test('partial and ambiguous segments are never spoken', () {
      expect(
        InterpreterRouting.shouldSpeak(
          solo: true,
          role: 'peer',
          play: 'receive',
          partial: true,
          ambiguous: false,
        ),
        isFalse,
      );
      expect(
        InterpreterRouting.shouldSpeak(
          solo: true,
          role: 'peer',
          play: 'receive',
          partial: false,
          ambiguous: true,
        ),
        isFalse,
      );
    });

    test('the latest outgoing reply drives the show-this card', () {
      expect(
        InterpreterRouting.shouldShowReply(
          solo: true,
          role: 'self',
          partial: false,
          ambiguous: false,
          translation: 'Where is the market?',
        ),
        isTrue,
      );
      expect(
        InterpreterRouting.shouldShowReply(
          solo: true,
          role: 'peer',
          partial: false,
          ambiguous: false,
          translation: 'Where is the market?',
        ),
        isFalse,
      );
      expect(
        InterpreterRouting.shouldShowReply(
          solo: true,
          role: 'self',
          partial: false,
          ambiguous: true,
          translation: 'Where is the market?',
        ),
        isFalse,
      );
    });
  });

  group('interpreter playback ledger', () {
    test('a final segment is accepted once and duplicates are ignored', () {
      final ledger = InterpreterSpeechLedger();
      expect(ledger.accept('seg_1'), isTrue);
      expect(ledger.accept('seg_1'), isFalse);
      expect(ledger.accept('seg_2'), isTrue);
    });

    test('manual replay can reuse the latest incoming segment', () {
      final ledger = InterpreterSpeechLedger();
      expect(ledger.accept('seg_1'), isTrue);
      expect(ledger.accept('seg_1'), isFalse);
      expect(ledger.accept('seg_1', manual: true), isTrue);
    });

    test('a newer final interrupts an older clip but not itself', () {
      expect(
        InterpreterRouting.shouldInterruptForNewer(
          playingSegmentId: 'seg_1',
          nextSegmentId: 'seg_2',
        ),
        isTrue,
      );
      expect(
        InterpreterRouting.shouldInterruptForNewer(
          playingSegmentId: 'seg_1',
          nextSegmentId: 'seg_1',
        ),
        isFalse,
      );
      expect(
        InterpreterRouting.shouldInterruptForNewer(
          playingSegmentId: null,
          nextSegmentId: 'seg_2',
        ),
        isFalse,
      );
    });
  });

  group('duo interpreter routing', () {
    test('legacy self speaker output remains available in duo mode', () {
      expect(
        InterpreterRouting.shouldSpeak(
          solo: false,
          role: 'self',
          play: 'speaker',
          partial: false,
          ambiguous: false,
        ),
        isTrue,
      );
      expect(
        InterpreterRouting.shouldSpeak(
          solo: false,
          role: 'peer',
          play: 'receive',
          partial: false,
          ambiguous: false,
        ),
        isTrue,
      );
    });

    test('the show-this card is solo-only', () {
      expect(
        InterpreterRouting.shouldShowReply(
          solo: false,
          role: 'self',
          partial: false,
          ambiguous: false,
          translation: 'Hello',
        ),
        isFalse,
      );
    });
  });
}
