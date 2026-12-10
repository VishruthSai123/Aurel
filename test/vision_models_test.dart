import 'package:aurel/features/vision/vision_models.dart';
import 'package:flutter_test/flutter_test.dart';

VisionObject _object({
  String label = 'chair',
  double distance = 2.0,
  String zone = 'center',
  String confidence = 'medium',
  int stable = 800,
}) {
  return VisionObject(
    id: 1,
    label: label,
    score: 0.9,
    left: 0.2,
    top: 0.3,
    right: 0.5,
    bottom: 0.8,
    bearingDeg: 0,
    distanceM: distance,
    distanceRange: '1.8 to 2.2 metres',
    distanceConfidence: confidence,
    zone: zone,
    heightZone: 'middle',
    stableMs: stable,
    hits: 5,
  );
}

void main() {
  test('summarises a stable object with distance and direction', () {
    final scene = VisionScene(
      timestampMs: DateTime.now().millisecondsSinceEpoch,
      width: 480,
      height: 640,
      fps: 12,
      torch: false,
      light: 'ok',
      objects: [_object(zone: 'left')],
      cameraReady: true,
      detectorReady: true,
    );

    final summary = sceneSummary(scene);
    expect(summary, contains('Chair'));
    expect(summary, contains('2'));
    expect(summary, contains('left'));
    expect(summary, isNot(contains('You can say')));
    expect(summary, isNot(contains('light is low')));
  });

  test('does not invent an object when the scene is empty', () {
    final scene = VisionScene(
      timestampMs: DateTime.now().millisecondsSinceEpoch,
      width: 480,
      height: 640,
      fps: 8,
      torch: false,
      light: 'ok',
      objects: const [],
      cameraReady: true,
      detectorReady: true,
    );

    expect(sceneSummary(scene), contains('Nothing recognised'));
  });

  test('finds a phone synonym', () {
    final scene = VisionScene(
      timestampMs: DateTime.now().millisecondsSinceEpoch,
      width: 480,
      height: 640,
      fps: 8,
      torch: false,
      light: 'ok',
      objects: [_object(label: 'cell phone', distance: 0.9)],
      cameraReady: true,
      detectorReady: true,
    );

    expect(scene.bestFor('phone')?.label, 'cell phone');
    expect(findAnswer(scene, 'phone'), contains('phone'));
  });

  test('recognises Indian currency text without claiming authenticity', () {
    const result = VisionOcrResult(
      text: 'RESERVE BANK OF INDIA 500',
      lines: ['RESERVE BANK OF INDIA 500'],
      language: 'en',
      characters: 28,
    );
    expect(result.currencyDenomination, '500');
    expect(result.looksLikeMedicine, isFalse);
  });

  test('recognises a medicine label', () {
    const result = VisionOcrResult(
      text: 'Paracetamol 500 mg tablet',
      lines: ['Paracetamol 500 mg tablet'],
      language: 'en',
      characters: 28,
    );
    expect(result.looksLikeMedicine, isTrue);
  });

  test('pretty labels are spoken naturally', () {
    expect(prettyLabel('dining table'), 'table');
    expect(prettyLabel('cell phone'), 'phone');
    expect(labelHindi('chair'), 'कुर्सी');
  });

  test('Eyes intent matching is ordered and whole-word safe', () {
    expect(classifyVisionIntent('Stop'), VisionIntent.stop);
    expect(classifyVisionIntent('be quiet please'), VisionIntent.stop);
    expect(classifyVisionIntent('say that again'), VisionIntent.repeat);
    expect(classifyVisionIntent('read this label'), VisionIntent.readText);
    expect(
      classifyVisionIntent('I already know it'),
      isNot(VisionIntent.readText),
    );
    expect(classifyVisionIntent('how many people are here'), VisionIntent.countPeople);
    expect(classifyVisionIntent('is it clear to walk'), VisionIntent.safety);
    expect(classifyVisionIntent('where is the chair'), VisionIntent.findObject);
    expect(classifyVisionIntent('is there a bottle'), VisionIntent.findObject);
    expect(
      classifyVisionIntent('what do you see'),
      VisionIntent.describeScene,
    );
    expect(
      classifyVisionIntent('describe what is in front of me'),
      VisionIntent.describeScene,
    );
    expect(
      classifyVisionIntent('somewhere quiet'),
      VisionIntent.stop,
    );
    expect(
      classifyVisionIntent('tell me a story'),
      VisionIntent.describeScene,
    );
  });

  test('release-time scene rejects stale or not-ready frames', () {
    VisionScene frame({required int ageMs, bool ready = true}) => VisionScene(
      timestampMs: DateTime.now().millisecondsSinceEpoch - ageMs,
      width: 480,
      height: 640,
      fps: 12,
      torch: false,
      light: 'ok',
      objects: [_object()],
      cameraReady: ready,
      detectorReady: true,
    );

    final now = DateTime.now().millisecondsSinceEpoch;
    expect(isSceneFresh(frame(ageMs: 250), nowMs: now), isTrue);
    expect(isSceneFresh(frame(ageMs: 1999), nowMs: now), isTrue);
    expect(isSceneFresh(frame(ageMs: 2200), nowMs: now), isFalse);
    expect(isSceneFresh(frame(ageMs: 100, ready: false), nowMs: now), isFalse);
    expect(isSceneFresh(null, nowMs: now), isFalse);
  });

  test('Eyes intent matching handles Hindi questions', () {
    expect(classifyVisionIntent('रुको'), VisionIntent.stop);
    expect(classifyVisionIntent('दोहराओ'), VisionIntent.repeat);
    expect(classifyVisionIntent('यह पढ़ो'), VisionIntent.readText);
    expect(classifyVisionIntent('कितने लोग हैं'), VisionIntent.countPeople);
    expect(classifyVisionIntent('रास्ता साफ है'), VisionIntent.safety);
    expect(classifyVisionIntent('कुर्सी कहाँ है'), VisionIntent.findObject);
    expect(classifyVisionIntent('सामने क्या है'), VisionIntent.describeScene);
    expect(classifyVisionIntent('हिंदी में बोलो'), VisionIntent.languageHindi);
  });
}
