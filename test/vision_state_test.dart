import 'package:aurel/features/vision/vision_state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('full hold cycle resolves through every phase once', () {
    final transitions = <String>[];
    final state = VisionStateMachine(
      onTransition: (from, to, reason) {
        transitions.add('${from.name}>${to.name}');
      },
    );

    state.arm();
    state.armed();
    state.requestRelease();
    state.transcriptionStarted();
    state.analysisStarted();
    state.speakingStarted();
    state.finish();

    expect(state.phase, VisionPhase.idle);
    expect(transitions, [
      'idle>arming',
      'arming>listening',
      'listening>finalizing',
      'finalizing>transcribing',
      'transcribing>analyzing',
      'analyzing>speaking',
      'speaking>idle',
    ]);
  });

  test('release while arming is remembered and finalizes once', () {
    final state = VisionStateMachine();
    state.arm();
    state.requestRelease();

    expect(state.phase, VisionPhase.arming);
    expect(state.releasePending, isTrue);

    state.armed();
    expect(state.phase, VisionPhase.listening);
    expect(state.consumeReleasePending(), isTrue);

    state.requestRelease();
    expect(state.phase, VisionPhase.finalizing);

    // A duplicate release is idempotent.
    state.requestRelease();
    state.requestRelease();
    expect(state.phase, VisionPhase.finalizing);
  });

  test('cancel during arming cannot leave a hot microphone phase', () {
    final state = VisionStateMachine();
    state.arm();
    state.requestRelease();
    state.finish();

    expect(state.phase, VisionPhase.idle);
    expect(state.releasePending, isFalse);
    expect(state.isBusy, isFalse);
  });

  test('errors stop the state machine and allow a clean re-arm', () {
    final state = VisionStateMachine();
    state.arm();
    state.fail('microphone denied');
    expect(state.phase, VisionPhase.error);

    state.fail('duplicate');
    expect(state.phase, VisionPhase.error);

    state.arm();
    expect(state.phase, VisionPhase.arming);
  });

  test('a quick tap can analyze without ever listening', () {
    final state = VisionStateMachine();
    state.analysisStarted();
    expect(state.phase, VisionPhase.analyzing);
    state.speakingStarted();
    state.finish();
    expect(state.phase, VisionPhase.idle);
  });
}
