import 'dart:math' as math;

String prettyLabel(String raw) {
  final label = raw.toLowerCase().trim();
  return switch (label) {
    'cell phone' => 'phone',
    'dining table' => 'table',
    'couch' => 'sofa',
    'tv' => 'television',
    'potted plant' => 'plant',
    'hair drier' => 'hair dryer',
    'sports ball' => 'ball',
    'wine glass' => 'glass',
    _ => label,
  };
}

String labelHindi(String raw) {
  final label = raw.toLowerCase().trim();
  return switch (label) {
    'person' => 'व्यक्ति',
    'chair' => 'कुर्सी',
    'dining table' => 'मेज़',
    'table' => 'मेज़',
    'couch' => 'सोफ़ा',
    'bed' => 'बिस्तर',
    'bottle' => 'बोतल',
    'cup' => 'कप',
    'bowl' => 'कटोरा',
    'book' => 'किताब',
    'laptop' => 'लैपटॉप',
    'cell phone' => 'फ़ोन',
    'phone' => 'फ़ोन',
    'tv' || 'television' => 'टीवी',
    'backpack' => 'बैग',
    'handbag' => 'बैग',
    'car' => 'कार',
    'motorcycle' => 'मोटरसाइकिल',
    'bicycle' => 'साइकिल',
    'bus' => 'बस',
    'truck' => 'ट्रक',
    'dog' => 'कुत्ता',
    'cat' => 'बिल्ली',
    'door' => 'दरवाज़ा',
    'stairs' => 'सीढ़ियाँ',
    'keys' => 'चाबियाँ',
    _ => prettyLabel(raw),
  };
}

class VisionObject {
  const VisionObject({
    required this.id,
    required this.label,
    required this.score,
    required this.left,
    required this.top,
    required this.right,
    required this.bottom,
    required this.bearingDeg,
    required this.distanceM,
    required this.distanceRange,
    required this.distanceConfidence,
    required this.zone,
    required this.heightZone,
    required this.stableMs,
    required this.hits,
  });

  final int id;
  final String label;
  final double score;
  final double left;
  final double top;
  final double right;
  final double bottom;
  final double bearingDeg;
  final double distanceM;
  final String distanceRange;
  final String distanceConfidence;
  final String zone;
  final String heightZone;
  final int stableMs;
  final int hits;

  bool get isStable => stableMs >= 300;
  String get displayLabel => prettyLabel(label);
  String get hindiLabel => labelHindi(label);

  String positionPhrase({bool hindi = false}) {
    if (hindi) {
      return switch (zone) {
        'far_left' => 'आपके बहुत बाएँ',
        'left' => 'आपके बाएँ',
        'far_right' => 'आपके बहुत दाएँ',
        'right' => 'आपके दाएँ',
        _ => 'सामने',
      };
    }
    return switch (zone) {
      'far_left' => 'far to your left',
      'left' => 'to your left',
      'far_right' => 'far to your right',
      'right' => 'to your right',
      _ => 'ahead',
    };
  }

  String distanceWords({bool feet = false, bool hindi = false}) {
    if (distanceConfidence == 'very_low') {
      return hindi ? 'पास' : 'nearby';
    }
    if (distanceM < 0.55) {
      return hindi ? 'बहुत पास' : 'very close';
    }
    final value = feet ? distanceM * 3.28084 : distanceM;
    final rounded = value < 1
        ? (value * 10).round() / 10
        : value < 5
        ? (value * 2).round() / 2
        : value.roundToDouble();
    final text = rounded == rounded.roundToDouble()
        ? rounded.toInt().toString()
        : rounded.toStringAsFixed(1);
    if (hindi) return 'लगभग $text ${feet ? 'फ़ीट' : 'मीटर'}';
    return 'about $text ${feet ? 'feet' : 'metres'}';
  }

  String spoken({bool feet = false, bool hindi = false}) {
    final name = hindi ? hindiLabel : displayLabel;
    final distance = distanceWords(feet: feet, hindi: hindi);
    final position = positionPhrase(hindi: hindi);
    return '$name, $distance $position';
  }

  String details({bool feet = false}) {
    final height = switch (heightZone) {
      'low' => 'low',
      'high' => 'high up',
      _ => 'at middle height',
    };
    return '${displayLabel[0].toUpperCase()}${displayLabel.substring(1)} · '
        '${distanceWords(feet: feet)} · $height · ${positionPhrase()}';
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'label': label,
        'score': score,
        'left': left,
        'top': top,
        'right': right,
        'bottom': bottom,
        'bearing_deg': bearingDeg,
        'distance_m': distanceM,
        'distance_range': distanceRange,
        'distance_confidence': distanceConfidence,
        'zone': zone,
        'height_zone': heightZone,
        'stable_ms': stableMs,
        'hits': hits,
      };

  factory VisionObject.fromJson(Map<String, dynamic> json) => VisionObject(
        id: (json['id'] as num?)?.toInt() ?? 0,
        label: (json['label'] as String? ?? 'object').toLowerCase(),
        score: (json['score'] as num?)?.toDouble() ?? 0,
        left: (json['left'] as num?)?.toDouble() ?? 0,
        top: (json['top'] as num?)?.toDouble() ?? 0,
        right: (json['right'] as num?)?.toDouble() ?? 0,
        bottom: (json['bottom'] as num?)?.toDouble() ?? 0,
        bearingDeg: (json['bearing_deg'] as num?)?.toDouble() ?? 0,
        distanceM: (json['distance_m'] as num?)?.toDouble() ?? 0,
        distanceRange: json['distance_range'] as String? ?? 'distance unknown',
        distanceConfidence:
            json['distance_confidence'] as String? ?? 'very_low',
        zone: json['zone'] as String? ?? 'center',
        heightZone: json['height_zone'] as String? ?? 'middle',
        stableMs: (json['stable_ms'] as num?)?.toInt() ?? 0,
        hits: (json['hits'] as num?)?.toInt() ?? 0,
      );
}

class VisionScene {
  const VisionScene({
    required this.timestampMs,
    required this.width,
    required this.height,
    required this.fps,
    required this.torch,
    required this.light,
    required this.objects,
    required this.cameraReady,
    required this.detectorReady,
  });

  final int timestampMs;
  final int width;
  final int height;
  final double fps;
  final bool torch;
  final String light;
  final List<VisionObject> objects;
  final bool cameraReady;
  final bool detectorReady;

  bool get isUsable => objects.isNotEmpty;
  bool get isDark => light == 'low' || light == 'dim';

  DateTime get capturedAt =>
      DateTime.now().subtract(Duration(milliseconds: DateTime.now().millisecondsSinceEpoch - timestampMs));

  VisionObject? bestFor(String query) {
    final normalized = query.toLowerCase().trim();
    final matches = objects.where((object) {
      final label = object.label.toLowerCase();
      if (label == normalized || label.contains(normalized)) return true;
      return switch (normalized) {
        'phone' || 'mobile' || 'cellphone' => label == 'cell phone',
        'table' => label == 'dining table',
        'sofa' => label == 'couch',
        'tv' || 'television' => label == 'tv',
        'people' || 'person' => label == 'person',
        _ => false,
      };
    }).toList();
    if (matches.isEmpty) return null;
    matches.sort((a, b) {
      final aCenter = (a.bearingDeg.abs() / 45).clamp(0.0, 1.0);
      final bCenter = (b.bearingDeg.abs() / 45).clamp(0.0, 1.0);
      final aScore = aCenter * 0.35 + a.distanceM * 0.08 + (1 - a.score) * 0.4;
      final bScore = bCenter * 0.35 + b.distanceM * 0.08 + (1 - b.score) * 0.4;
      return aScore.compareTo(bScore);
    });
    return matches.first;
  }

  factory VisionScene.fromJson(Map<String, dynamic> json) => VisionScene(
        timestampMs: (json['timestamp_ms'] as num?)?.toInt() ?? 0,
        width: (json['width'] as num?)?.toInt() ?? 640,
        height: (json['height'] as num?)?.toInt() ?? 480,
        fps: (json['fps'] as num?)?.toDouble() ?? 0,
        torch: json['torch'] as bool? ?? false,
        light: json['light'] as String? ?? 'unknown',
        objects: ((json['objects'] as List?) ?? const [])
            .whereType<Map>()
            .map((e) => VisionObject.fromJson(Map<String, dynamic>.from(e)))
            .toList(),
        cameraReady: json['camera_ready'] as bool? ?? false,
        detectorReady: json['detector_ready'] as bool? ?? false,
      );
}

/// A release-time scene is only useful if it was captured by a ready camera
/// within the last two seconds. Older frames are rejected instead of producing
/// an answer about a scene the user has already left.
bool isSceneFresh(
  VisionScene? scene, {
  required int nowMs,
  Duration maxAge = const Duration(seconds: 2),
}) {
  if (scene == null || !scene.cameraReady) return false;
  return nowMs - scene.timestampMs <= maxAge.inMilliseconds;
}

class VisionOcrResult {
  const VisionOcrResult({
    required this.text,
    required this.lines,
    required this.language,
    required this.characters,
  });

  final String text;
  final List<String> lines;
  final String language;
  final int characters;

  bool get isEmpty => text.trim().isEmpty;

  String get currencyDenomination {
    final normalized = text.toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
    final hasBank = normalized.contains('reserve bank of india') ||
        normalized.contains('भारतीय रिज़र्व बैंक') ||
        normalized.contains('भारतीय रिजर्व बैंक');
    const digits = ['2000', '500', '200', '100', '50', '20', '10'];
    for (final value in digits) {
      if (normalized.contains(value)) return value;
    }
    const hindiDigits = {
      '२०००': '2000',
      '५००': '500',
      '२००': '200',
      '१००': '100',
      '५०': '50',
      '२०': '20',
      '१०': '10',
    };
    for (final entry in hindiDigits.entries) {
      if (normalized.contains(entry.key)) return entry.value;
    }
    if (hasBank) return 'a rupee note';
    return '';
  }

  bool get looksLikeMedicine {
    final normalized = text.toLowerCase();
    return normalized.contains('tablet') ||
        normalized.contains('capsule') ||
        normalized.contains('syrup') ||
        normalized.contains('mg') ||
        normalized.contains('dose') ||
        normalized.contains('dosage') ||
        normalized.contains('prescription');
  }

  factory VisionOcrResult.fromJson(Map<String, dynamic> json) => VisionOcrResult(
        text: json['text'] as String? ?? '',
        lines: ((json['lines'] as List?) ?? const [])
            .whereType<String>()
            .toList(),
        language: json['language'] as String? ?? 'en',
        characters: (json['characters'] as num?)?.toInt() ?? 0,
      );
}

class VisionBarcodeResult {
  const VisionBarcodeResult({required this.values, required this.formats});

  final List<String> values;
  final List<String> formats;

  bool get isEmpty => values.isEmpty;

  factory VisionBarcodeResult.fromJson(Map<String, dynamic> json) =>
      VisionBarcodeResult(
        values: ((json['values'] as List?) ?? const [])
            .whereType<String>()
            .toList(),
        formats: ((json['formats'] as List?) ?? const [])
            .whereType<String>()
            .toList(),
      );
}

class VisionSettings {
  const VisionSettings({
    this.speechEnabled = true,
    this.language = 'en-IN',
  });

  final bool speechEnabled;
  final String language;

  bool get hindi => language.startsWith('hi');

  VisionSettings copyWith({
    bool? speechEnabled,
    String? language,
  }) =>
      VisionSettings(
        speechEnabled: speechEnabled ?? this.speechEnabled,
        language: language ?? this.language,
      );
}

class VisionLogEntry {
  const VisionLogEntry({
    required this.fromUser,
    required this.text,
    required this.at,
  });

  final bool fromUser;
  final String text;
  final DateTime at;
}

String sceneSummary(
  VisionScene? scene, {
  bool detailed = false,
  bool feet = false,
  bool hindi = false,
}) {
  if (scene == null || !scene.cameraReady) {
    return hindi ? 'कैमरा शुरू हो रहा है।' : 'Camera is starting.';
  }
  final stable = scene.objects.where((o) => o.isStable).toList();
  final usable = stable.isNotEmpty ? stable : scene.objects;
  if (usable.isEmpty) {
    return hindi
        ? 'सामने कोई पहचानी वस्तु नहीं दिख रही। फ़ोन धीरे-धीरे घुमाइए।'
        : 'Nothing recognised ahead. Move the phone slowly.';
  }
  final ordered = [...usable]..sort((a, b) {
      final aCenter = (a.bearingDeg.abs() / 45).clamp(0.0, 1.0);
      final bCenter = (b.bearingDeg.abs() / 45).clamp(0.0, 1.0);
      final aScore = aCenter * 0.4 +
          (a.distanceM / 8).clamp(0.0, 1.0) * 0.25 +
          (1 - a.score) * 0.35;
      final bScore = bCenter * 0.4 +
          (b.distanceM / 8).clamp(0.0, 1.0) * 0.25 +
          (1 - b.score) * 0.35;
      return aScore.compareTo(bScore);
    });
  final count = detailed ? math.min(4, ordered.length) : math.min(2, ordered.length);
  final seen = <String>{};
  final parts = <String>[];
  for (final object in ordered) {
    if (!seen.add(object.label)) continue;
    parts.add(object.spoken(feet: feet, hindi: hindi));
    if (parts.length >= count) break;
  }
  if (parts.isEmpty) {
    return hindi ? 'सामने कुछ नहीं दिख रहा।' : 'Nothing ahead.';
  }
  final separator = hindi ? '। ' : '. ';
  var sentence = parts.join(separator);
  if (!sentence.endsWith('।') && !sentence.endsWith('.')) {
    sentence = '$sentence${hindi ? '।' : '.'}';
  }
  return hindi
      ? sentence
      : '${sentence[0].toUpperCase()}${sentence.substring(1)}';
}

enum VisionIntent {
  stop,
  repeat,
  readText,
  languageHindi,
  languageEnglish,
  countPeople,
  safety,
  findObject,
  describeScene,
}

/// Deterministic, ordered intent matching for AUREL Eyes.
///
/// English uses whole-word matches so "already" never triggers "read" and
/// "somewhere" never triggers "where". Hindi uses phrase containment because
/// word boundaries are not reliable across scripts. Unmatched speech is a
/// scene question, not a generic chatbot fallback.
VisionIntent classifyVisionIntent(String input) {
  final text = input
      .toLowerCase()
      .replaceAll(RegExp(r'[^\w\s\u0900-\u097F]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (text.isEmpty) return VisionIntent.describeScene;

  bool word(String value) => RegExp(
    r'\b' + RegExp.escape(value) + r'\b',
    caseSensitive: false,
  ).hasMatch(text);

  bool phrase(String value) => text.contains(value);

  if (word('stop') ||
      word('quiet') ||
      word('cancel') ||
      phrase('be quiet') ||
      phrase('रुको') ||
      phrase('चुप') ||
      phrase('बंद')) {
    return VisionIntent.stop;
  }
  if (word('repeat') ||
      phrase('say that again') ||
      phrase('फिर से') ||
      phrase('दोहराओ')) {
    return VisionIntent.repeat;
  }
  if (word('read') ||
      phrase('read this') ||
      phrase('read the') ||
      phrase('what does it say') ||
      phrase('what is written') ||
      phrase('पढ़ो') ||
      phrase('पढ़िए') ||
      phrase('लिखा')) {
    return VisionIntent.readText;
  }
  if (word('hindi') || phrase('हिंदी') || phrase('हिन्दी')) {
    return VisionIntent.languageHindi;
  }
  if (word('english') || phrase('अंग्रेज़ी') || phrase('अंग्रेजी')) {
    return VisionIntent.languageEnglish;
  }
  if (phrase('how many people') ||
      phrase('count people') ||
      phrase('कितने लोग')) {
    return VisionIntent.countPeople;
  }
  if (phrase('is it clear') ||
      phrase('can i walk') ||
      phrase('safe to walk') ||
      phrase('anything in my way') ||
      word('obstacle') ||
      word('obstacles') ||
      phrase('रास्ता साफ') ||
      phrase('रास्ता साफ़') ||
      phrase('बाधा')) {
    return VisionIntent.safety;
  }

  // These two phrases are scene descriptions even though they contain
  // "do you see". Check them before the object-finding branch.
  if (phrase('what do you see') || phrase('what can you see')) {
    return VisionIntent.describeScene;
  }
  if (word('where') ||
      phrase('how far') ||
      word('find') ||
      phrase('is there') ||
      phrase('do you see') ||
      phrase('can you see') ||
      phrase('कहाँ') ||
      phrase('कहां') ||
      phrase('कितनी दूर')) {
    return VisionIntent.findObject;
  }
  if (phrase('what is in front') ||
      phrase('what s in front') ||
      phrase('whats in front') ||
      phrase('look around') ||
      word('scan') ||
      word('describe') ||
      phrase('what is this') ||
      phrase('what s this') ||
      phrase('सामने क्या') ||
      phrase('क्या दिख')) {
    return VisionIntent.describeScene;
  }
  return VisionIntent.describeScene;
}

String findAnswer(
  VisionScene? scene,
  String query, {
  bool feet = false,
  bool hindi = false,
}) {
  if (scene == null || !scene.cameraReady) {
    return hindi ? 'कैमरा शुरू हो रहा है।' : 'Camera is starting.';
  }
  final object = scene.bestFor(query);
  if (object == null) {
    return hindi
        ? '$query नहीं दिख रहा। फ़ोन धीरे-धीरे घुमाइए।'
        : 'I don\'t see $query. Move the phone slowly.';
  }
  return hindi
      ? '${object.hindiLabel}, ${object.distanceWords(hindi: true)} ${object.positionPhrase(hindi: true)}।'
      : '${object.displayLabel}, ${object.distanceWords(feet: feet)} ${object.positionPhrase()}.';
}
