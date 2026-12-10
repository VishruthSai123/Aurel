import 'package:aurel/features/voice/voice_lifecycle.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('VoiceStartupBudget', () {
    test('stages fit inside the hard 45 second deadline', () {
      const budget = VoiceStartupBudget();
      expect(budget.fitsInsideTotal, isTrue);
      expect(budget.token, const Duration(seconds: 12));
      expect(budget.room, const Duration(seconds: 22));
      expect(budget.agentJoin, const Duration(seconds: 15));
      expect(budget.audio, const Duration(seconds: 8));
      expect(budget.total, const Duration(seconds: 45));
      expect(
        budget.token + budget.room + budget.audio,
        lessThanOrEqualTo(budget.total),
      );
    });
  });

  group('classifyVoiceStartFailure', () {
    test('token timeout is a backend reachability failure', () {
      final failure = classifyVoiceStartFailure(
        stage: VoiceStartStage.token,
        timedOut: true,
        roomConnected: false,
        agentJoined: false,
      );

      expect(failure.kind, VoiceFailureKind.backendUnreachable);
      expect(failure.label, 'BACKEND UNREACHABLE');
      expect(failure.message, contains('backend'));
      expect(failure.message, isNot(contains('Exception')));
    });

    test('quota and auth codes keep the server explanation', () {
      final quota = classifyVoiceStartFailure(
        stage: VoiceStartStage.token,
        timedOut: false,
        roomConnected: false,
        agentJoined: false,
        apiCode: 'quota_exceeded',
        apiMessage: 'Your voice minutes are finished.',
      );
      expect(quota.kind, VoiceFailureKind.quotaExceeded);
      expect(quota.message, 'Your voice minutes are finished.');

      final auth = classifyVoiceStartFailure(
        stage: VoiceStartStage.token,
        timedOut: false,
        roomConnected: false,
        agentJoined: false,
        apiCode: 'unauthorized',
      );
      expect(auth.kind, VoiceFailureKind.authRequired);
      expect(auth.label, 'SIGN-IN REQUIRED');
    });

    test('room connected without an agent is an agent failure', () {
      final failure = classifyVoiceStartFailure(
        stage: VoiceStartStage.room,
        timedOut: true,
        roomConnected: true,
        agentJoined: false,
      );

      expect(failure.kind, VoiceFailureKind.agentUnavailable);
      expect(failure.message, contains('agent did not join'));
    });

    test('room connection timeout is a LiveKit failure', () {
      final failure = classifyVoiceStartFailure(
        stage: VoiceStartStage.room,
        timedOut: true,
        roomConnected: false,
        agentJoined: false,
      );

      expect(failure.kind, VoiceFailureKind.livekitUnavailable);
      expect(failure.message, contains('LiveKit'));
    });

    test('audio startup failure is an audio-route failure', () {
      final failure = classifyVoiceStartFailure(
        stage: VoiceStartStage.audio,
        timedOut: false,
        roomConnected: true,
        agentJoined: true,
      );

      expect(failure.kind, VoiceFailureKind.audioRoute);
      expect(failure.label, 'AUDIO ROUTE FAILED');
    });
  });

  group('VoiceLifecycle startup resolution', () {
    test('connecting can resolve to error and then restart cleanly', () {
      final lifecycle = VoiceLifecycle();
      lifecycle.start();
      expect(lifecycle.phase, VoicePhase.connecting);

      lifecycle.applyAgentTurn(
        VoiceAgentTurn.initializing,
        connected: true,
        hasConversation: false,
      );
      expect(lifecycle.phase, VoicePhase.connecting);

      lifecycle.fail('agent unavailable');
      expect(lifecycle.phase, VoicePhase.error);

      lifecycle.start();
      expect(lifecycle.phase, VoicePhase.connecting);
      lifecycle.sessionStarted(muted: false);
      expect(lifecycle.phase, VoicePhase.listening);
    });
  });
}
