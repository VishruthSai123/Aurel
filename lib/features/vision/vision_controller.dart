import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/aurel_api_client.dart';
import '../../core/aurel_device_service.dart';
import '../../core/tts_service.dart';
import 'vision_models.dart';
import 'vision_state.dart';

/// Blind-first AUREL Eyes controller.
///
/// Interaction is deliberately push-to-talk: hold anywhere on the screen to
/// open one speech session, speak, and release to submit. There is no wake
/// word, no always-on recognizer loop and no microphone follow-up.
class VisionController extends ChangeNotifier {
  VisionController({
    Future<AurelApiClient> Function()? apiProvider,
    void Function(AurelUsage usage)? onUsage,
    AurelDeviceService? deviceService,
    this.defaultLanguage = 'en-IN',
    void Function(String language)? onLanguageChanged,
  }) : _apiProvider = apiProvider,
       _onUsage = onUsage,
       _device = deviceService,
       _onLanguageChanged = onLanguageChanged {
    _state = VisionStateMachine(
      onTransition: (from, to, reason) {
        debugPrint('[aurel.eyes] ${from.name} -> ${to.name} ($reason)');
        _safeNotify();
      },
    );
  }

  static const _methods = MethodChannel('ai.aurel.vision/methods');
  static const _events = EventChannel('ai.aurel.vision/events');

  final Future<AurelApiClient> Function()? _apiProvider;
  final void Function(AurelUsage usage)? _onUsage;
  final AurelDeviceService? _device;
  final void Function(String language)? _onLanguageChanged;
  final String defaultLanguage;
  final TtsService _tts = TtsService();
  final LinkedHashMap<String, TtsReply> _ttsCache = LinkedHashMap();

  VisionScene? scene;
  VisionOcrResult? lastOcr;
  VisionSettings settings = const VisionSettings();
  String status = 'idle';
  String? statusMessage;
  String? error;
  String? voiceError;
  String? liveTranscript;
  bool micBlocked = false;
  bool busy = false;
  bool started = false;
  bool cameraReady = false;
  bool detectorReady = false;
  String? lastSpoken;
  final List<VisionLogEntry> log = [];

  bool _disposed = false;
  bool _settingsLoaded = false;
  bool _remoteSpeech = false;
  bool _holding = false;
  bool _recordingActive = false;
  bool _micGranted = false;
  int _speechGeneration = 0;
  int _listenEpoch = 0;
  int _lastSceneUiAt = 0;
  VisionScene? _answerScene;
  late final VisionStateMachine _state;
  StreamSubscription<dynamic>? _eventsSub;
  Timer? _pollTimer;
  Timer? _speechWatchdog;

  bool get isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  VisionPhase get phase => _state.phase;
  bool get listening => phase == VisionPhase.listening;
  bool get transcribing => phase == VisionPhase.transcribing;
  bool get speaking => phase == VisionPhase.speaking;
  bool get processing => phase == VisionPhase.analyzing;
  bool get torchOn => scene?.torch == true;
  String get lightLevel => scene?.light ?? 'unknown';
  bool get hindi => settings.hindi;
  VisionScene? get answerScene => _answerScene;

  void initialize() {
    _loadSettings();
    if (!isAndroid) {
      error = 'AUREL Eyes is available on Android.';
      _safeNotify();
      return;
    }
    _eventsSub ??= _events.receiveBroadcastStream().listen(
      _onEvent,
      onError: (Object event) {
        error = 'Vision channel error: $event';
        _safeNotify();
      },
    );
  }

  Future<void> _loadSettings() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      settings = VisionSettings(
        speechEnabled: prefs.getBool('aurel.vision.speech') ?? true,
        language: prefs.getString('aurel.vision.language') ?? defaultLanguage,
      );
      _settingsLoaded = true;
      if (!_disposed) _safeNotify();
    } catch (_) {}
  }

  Future<void> _persistSettings() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('aurel.vision.speech', settings.speechEnabled);
      await prefs.setString('aurel.vision.language', settings.language);
    } catch (_) {}
  }

  Future<bool> ensureCameraPermission() async {
    if (!isAndroid) return false;
    try {
      var status = await Permission.camera.status;
      if (!status.isGranted) {
        status = await Permission.camera.request();
      }
      if (!status.isGranted) {
        error = status.isPermanentlyDenied
            ? 'Camera is blocked. Open Android Settings → Apps → AUREL → Permissions → Camera.'
            : 'Camera permission is required for AUREL Eyes.';
        _safeNotify();
        return false;
      }
      return true;
    } catch (e) {
      error = 'Could not request camera permission: $e';
      _safeNotify();
      return false;
    }
  }

  Future<bool> _ensureMicrophonePermission() async {
    if (!isAndroid) return false;
    if (_micGranted) return true;
    try {
      var status = await Permission.microphone.status;
      if (!status.isGranted) {
        status = await Permission.microphone.request();
      }
      if (!status.isGranted) {
        _micGranted = false;
        micBlocked = true;
        voiceError =
            'Microphone permission is required for hold-to-talk. '
            'Allow it in Android Settings.';
        return false;
      }
      _micGranted = true;
      micBlocked = false;
      return true;
    } catch (e) {
      _micGranted = false;
      micBlocked = true;
      voiceError = 'Could not request microphone permission: $e';
      return false;
    }
  }

  Future<void> start() async {
    initialize();
    if (!_settingsLoaded) await _loadSettings();
    if (!isAndroid) return;
    if (!await ensureCameraPermission()) {
      _state.fail('camera permission denied');
      await _speakError(
        error ??
            'Camera permission is required. Allow it in Android Settings, then '
                'hold the screen again.',
      );
      return;
    }
    final micReady = await _ensureMicrophonePermission();
    _micGranted = micReady;
    try {
      await _methods.invokeMethod<bool>('start');
      started = true;
      error = null;
      voiceError = micReady ? null : voiceError;
      await _methods.invokeMethod('setLanguage', {
        'language': settings.language,
      });
      _pollTimer?.cancel();
      _pollTimer = Timer.periodic(
        const Duration(milliseconds: 500),
        (_) => _poll(),
      );
      _state.finish();
      _safeNotify();
    } on MissingPluginException {
      error = 'The AUREL Eyes native engine is not installed in this build.';
      _safeNotify();
    } catch (e) {
      error = 'Could not start AUREL Eyes: $e';
      _safeNotify();
    }
  }

  Future<void> stop() async {
    await _cancelListening();
    _pollTimer?.cancel();
    _pollTimer = null;
    _speechWatchdog?.cancel();
    _speechWatchdog = null;
    _speechGeneration++;
    await _tts.stop();
    try {
      await _methods.invokeMethod('stop');
    } catch (_) {}
    started = false;
    busy = false;
    _state.finish();
    cameraReady = false;
    detectorReady = false;
    _safeNotify();
  }

  Future<void> pauseForBackground() async {
    await _cancelListening();
    await stopSpeaking();
    _state.finish();
  }

  Future<void> resumeFromBackground() async {
    _state.finish();
  }

  Future<void> _poll() async {
    if (!isAndroid || !started) return;
    try {
      final raw = await _methods.invokeMapMethod<String, dynamic>('getScene');
      if (raw == null || _disposed) return;
      if (raw['objects'] is List) {
        _applyScene(VisionScene.fromJson(raw));
      } else {
        _applyStatus(raw);
        if (!_disposed) _safeNotify();
      }
    } catch (_) {
      // EventChannel remains the primary path; the poll is a watchdog.
    }
  }

  void _applyScene(VisionScene next) {
    if (scene?.timestampMs == next.timestampMs) return;
    scene = next;
    cameraReady = next.cameraReady;
    detectorReady = next.detectorReady;
    status = 'running';
    statusMessage = null;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastSceneUiAt < 180) return;
    _lastSceneUiAt = now;
    _safeNotify();
  }

  void _applyStatus(Map<String, dynamic> event) {
    status = event['status'] as String? ?? status;
    statusMessage = event['message'] as String?;
    cameraReady = event['camera_ready'] as bool? ?? cameraReady;
    detectorReady = event['detector_ready'] as bool? ?? detectorReady;
    if (event['message'] is String && event['status'] == 'error') {
      error = event['message'] as String;
    }
    if (event['status'] == 'running') {
      error = null;
    }
  }

  void _onEvent(dynamic raw) {
    if (raw is! Map) return;
    final event = Map<String, dynamic>.from(raw);
    final type = event['type'] as String? ?? '';
    switch (type) {
      case 'scene':
        _applyScene(VisionScene.fromJson(event));
        return;
      case 'status':
        _applyStatus(event);
        break;
      case 'ocr':
        lastOcr = VisionOcrResult.fromJson(event);
        break;
      case 'tts_done':
      case 'tts_error':
        if (!_remoteSpeech) _onSpeechFinished();
        break;
      default:
        break;
    }
    if (!_disposed) _safeNotify();
  }

  // ---------------------------------------------------------------------------
  // Hold-to-talk
  // ---------------------------------------------------------------------------

  /// Called when the user presses and holds anywhere on the Eyes screen.
  Future<void> startListening() async {
    if (!isAndroid || !started || busy || _disposed) return;
    if (!_state.canArm) return;

    // Own this press before any await. A release during TTS stop or permission
    // checking must be able to invalidate the arming attempt.
    final epoch = ++_listenEpoch;
    _holding = true;
    _answerScene = null;
    if (speaking) await stopSpeaking();
    if (_disposed || epoch != _listenEpoch || !_holding) {
      _holding = false;
      _state.finish();
      return;
    }
    _state.arm();
    if (phase != VisionPhase.arming) {
      _holding = false;
      return;
    }

    final micReady = await _ensureMicrophonePermission();
    if (!micReady || _disposed || epoch != _listenEpoch) {
      _holding = false;
      _state.finish();
      if (!micReady && !_disposed) {
        await _speakError(
          voiceError ?? 'Microphone access is required for hold-to-talk.',
        );
      }
      return;
    }
    if (!_holding) {
      _state.finish();
      return; // Released before the recorder was allowed to start.
    }

    final device = _device;
    if (device == null) {
      _holding = false;
      _state.fail('audio bridge unavailable');
      await _speakError('The Android audio bridge is unavailable.');
      return;
    }

    try {
      final startedRecording = await device.startVoiceNoteRecording(
        fastStart: true,
      );
      if (!startedRecording) {
        throw PlatformException(
          code: 'RECORDING_FAILED',
          message: 'The microphone did not start.',
        );
      }
    } on PlatformException catch (error) {
      _holding = false;
      _state.fail('microphone failed');
      await _speakError(error.message ?? 'Could not start the microphone.');
      return;
    } catch (_) {
      _holding = false;
      _state.fail('microphone failed');
      await _speakError('Could not start the microphone.');
      return;
    }

    _recordingActive = true;
    if (_disposed || epoch != _listenEpoch) {
      _holding = false;
      await _stopAndDeleteRecording();
      _state.finish();
      return;
    }

    liveTranscript = null;
    voiceError = null;
    _state.armed();
    _safeNotify();
    debugPrint('[aurel.eyes] recorder live');

    if (_state.consumeReleasePending() || !_holding) {
      unawaited(finishListening());
    }
  }

  /// Called when the user releases the hold. Stops the recorder, transcribes
  /// with Sarvam, and routes the transcript into [ask].
  Future<void> finishListening() async {
    _holding = false;
    _state.requestRelease();
    if (phase == VisionPhase.arming) return; // Finalized by startListening.
    if (phase != VisionPhase.finalizing) return; // Idempotent release.
    _captureReleaseScene();
    final epoch = _listenEpoch;

    final recording = await _stopRecording();
    if (_disposed || epoch != _listenEpoch) {
      if (recording != null) await _deleteRecording(recording);
      _state.finish();
      return;
    }
    if (recording == null) {
      _state.fail('recording unavailable');
      await _speakError(
        voiceError ?? 'The recording could not be saved. Hold and try again.',
      );
      return;
    }

    _state.transcriptionStarted();
    voiceError = null;
    _safeNotify();
    debugPrint('[aurel.eyes] transcribing ${recording.durationSeconds}s');
    try {
      final api = await _apiProvider?.call();
      if (api == null) {
        throw StateError(
          'Cloud speech is not configured. Open Settings and connect the AUREL backend.',
        );
      }
      final result = await api
          .transcribe(
            filePath: recording.path,
            durationSeconds: recording.durationSeconds,
            language: settings.language,
          )
          .timeout(const Duration(seconds: 60));
      if (result.usage != null) _onUsage?.call(result.usage!);
      if (_disposed || epoch != _listenEpoch) return;
      final text = result.transcript.trim();
      // The transcript is all we need. Remove the WAV before the answer is
      // spoken rather than holding raw audio until playback finishes.
      await _deleteRecording(recording);
      if (text.isEmpty) {
        _state.fail('empty transcript');
        await _speakError('I didn’t catch that. Hold and ask again.');
        return;
      }
      liveTranscript = text;
      _state.analysisStarted();
      await ask(text, fromVoice: true);
    } on AurelApiException catch (error) {
      _state.fail('transcription failed');
      await _speakError(error.message);
    } catch (error) {
      _state.fail('transcription failed');
      await _speakError(
        error is StateError
            ? error.message
            : 'I couldn’t reach the speech service. Check the AUREL backend and try again.',
      );
    } finally {
      await _deleteRecording(recording);
      if (phase == VisionPhase.transcribing) _state.finish();
    }
  }

  void _captureReleaseScene() {
    final current = scene;
    final now = DateTime.now().millisecondsSinceEpoch;
    _answerScene = isSceneFresh(current, nowMs: now) ? current : null;
  }

  Future<VoiceNoteRecording?> _stopRecording() async {
    if (!_recordingActive) return null;
    _recordingActive = false;
    try {
      return await _device?.stopVoiceNoteRecording();
    } on PlatformException catch (error) {
      voiceError = error.message ?? 'The recording could not be saved.';
      return null;
    } catch (_) {
      voiceError = 'The recording could not be saved.';
      return null;
    }
  }

  Future<void> _deleteRecording(VoiceNoteRecording recording) async {
    await _device?.deleteVoiceNoteRecording(recording.path);
  }

  Future<void> _stopAndDeleteRecording() async {
    if (!_recordingActive) return;
    _recordingActive = false;
    try {
      final recording = await _device?.stopVoiceNoteRecording();
      if (recording != null) await _deleteRecording(recording);
    } catch (_) {}
  }

  Future<void> _cancelListening() async {
    _holding = false;
    _listenEpoch++;
    _answerScene = null;
    _state.finish();
    await _stopAndDeleteRecording();
  }

  Future<void> cancelListening() async {
    await _cancelListening();
    _safeNotify();
  }

  Future<void> _speakError(String message) async {
    voiceError = message;
    _state.fail(message);
    _safeNotify();
    await _speak(message);
  }

  // ---------------------------------------------------------------------------
  // Sarvam speech
  // ---------------------------------------------------------------------------

  Duration _watchdogFor(String text) {
    final millis = 9000 + text.length * 90;
    return Duration(milliseconds: millis.clamp(12000, 35000).toInt());
  }

  Future<void> _speak(String text) async {
    final clean = text.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (clean.isEmpty || _disposed) {
      _state.finish();
      return;
    }
    lastSpoken = clean;
    addLog(fromUser: false, text: clean);
    if (!settings.speechEnabled) {
      _state.finish();
      _safeNotify();
      return;
    }

    await _cancelListening();
    final generation = ++_speechGeneration;
    _remoteSpeech = false;
    _state.speakingStarted();
    _safeNotify();
    _speechWatchdog?.cancel();
    _speechWatchdog = Timer(_watchdogFor(clean), () {
      if (_disposed || generation != _speechGeneration) return;
      _speechGeneration++;
      unawaited(_tts.stop());
      unawaited(_methods.invokeMethod('stopSpeaking').catchError((_) => null));
      _onSpeechFinished();
    });
    try {
      await _tts.stop();
    } catch (_) {}
    try {
      await _methods.invokeMethod('stopSpeaking');
    } catch (_) {}

    final language = settings.language;
    final cacheKey = '$language|$clean';
    TtsReply? reply = _ttsCache[cacheKey];
    try {
      if (reply == null) {
        final api = await _apiProvider?.call();
        if (api == null) throw StateError('Speech backend is unavailable.');
        reply = await api
            .visionTts(text: clean, language: language)
            .timeout(const Duration(seconds: 6));
        if (reply.usage != null) _onUsage?.call(reply.usage!);
        _ttsCache[cacheKey] = reply;
        while (_ttsCache.length > 24) {
          _ttsCache.remove(_ttsCache.keys.first);
        }
      }
      if (_disposed || generation != _speechGeneration) return;
      _remoteSpeech = true;
      await _tts.playBytesToCompletion(reply.audio, reply.mimeType);
      if (_disposed || generation != _speechGeneration) return;
      _onSpeechFinished();
    } catch (_) {
      if (_disposed || generation != _speechGeneration) return;
      _remoteSpeech = false;
      try {
        await _methods.invokeMethod('speak', {'text': clean, 'flush': true});
      } catch (_) {
        _onSpeechFinished();
      }
    }
  }

  void _onSpeechFinished() {
    if (phase != VisionPhase.speaking) return;
    _speechWatchdog?.cancel();
    _speechWatchdog = null;
    _remoteSpeech = false;
    _answerScene = null;
    _state.finish();
    _safeNotify();
  }

  Future<void> stopSpeaking() async {
    _speechGeneration++;
    _speechWatchdog?.cancel();
    _speechWatchdog = null;
    _remoteSpeech = false;
    final wasSpeaking = phase == VisionPhase.speaking;
    try {
      await _tts.stop();
    } catch (_) {}
    try {
      await _methods.invokeMethod('stopSpeaking');
    } catch (_) {}
    _state.finish();
    if (wasSpeaking) _safeNotify();
  }

  Future<void> announceReady() async {
    await _speak(
      hindi
          ? 'ऑरेल तैयार है। स्क्रीन पर कहीं भी दबाकर रखिए और पूछिए सामने क्या है।'
          : 'AUREL ready. Hold anywhere on the screen and ask what is in front of you.',
    );
  }

  Future<void> announceMicrophoneNeeded() async {
    await _speakError(
      voiceError ??
          (hindi
              ? 'माइक्रोफ़ोन की अनुमति चाहिए। सेटिंग्स में अनुमति दीजिए।'
              : 'Microphone permission is required. Allow it in Android Settings.'),
    );
  }

  Future<void> announceSafety() async {
    await _speak(
      hindi
          ? 'ऑरेल आइज़ एक सहायक है, आपकी छड़ी या गाइड डॉग का विकल्प नहीं। दूरी अनुमानित होती है और मैं रास्ता सुरक्षित होने की गारंटी नहीं दे सकता।'
          : 'AUREL Eyes is an assistant, not a replacement for your cane or guide dog. '
                'Distances are estimates and I cannot guarantee that a path is safe.',
    );
  }

  Future<void> repeatLast() async {
    final text = lastSpoken;
    if (text == null || text.isEmpty) {
      await _speak(hindi ? 'अभी कुछ नहीं कहा।' : 'Nothing to repeat yet.');
      return;
    }
    await _speak(text);
  }

  // ---------------------------------------------------------------------------
  // Blind-mode answers
  // ---------------------------------------------------------------------------

  Future<void> scan({bool detailed = false}) async {
    if (busy || !started || _disposed) return;
    if (!_state.canAnalyze && phase != VisionPhase.analyzing) return;
    _state.analysisStarted();
    if (phase != VisionPhase.analyzing) return;

    if (_answerScene == null) {
      await _poll();
      if (_disposed) return;
      _captureReleaseScene();
    }
    final current = _answerScene;
    if (current == null) {
      await _speakError(
        hindi
            ? 'कैमरा अभी तैयार नहीं है। स्क्रीन दबाकर फिर पूछिए।'
            : 'The camera is not ready. Hold and ask again.',
      );
      return;
    }
    await _speak(sceneSummary(current, detailed: detailed, hindi: hindi));
  }

  Future<void> ask(String input, {bool fromVoice = false}) async {
    final text = input.trim();
    if (text.isEmpty) return;
    if (!_state.canAnalyze && phase != VisionPhase.analyzing) return;
    _state.analysisStarted();
    if (phase != VisionPhase.analyzing) return;
    addLog(fromUser: true, text: text);
    final normalized = text
        .toLowerCase()
        .replaceAll(RegExp(r'[^\w\s\u0900-\u097F]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    try {
      switch (classifyVisionIntent(normalized)) {
        case VisionIntent.stop:
          await stopSpeaking();
          return;
        case VisionIntent.repeat:
          await repeatLast();
          return;
        case VisionIntent.readText:
          await readText();
          return;
        case VisionIntent.languageHindi:
          await _setLanguage('hi-IN', announce: true);
          return;
        case VisionIntent.languageEnglish:
          await _setLanguage('en-IN', announce: true);
          return;
        case VisionIntent.countPeople:
          if (!await _requireAnswerScene()) return;
          final count = _answerScene!.objects
              .where((o) => o.label == 'person')
              .length;
          await _speak(
            count == 0
                ? (hindi ? 'कोई व्यक्ति नहीं दिख रहा।' : 'No person in view.')
                : (hindi
                      ? '$count ${count == 1 ? 'व्यक्ति' : 'लोग'} दिख रहे हैं।'
                      : '$count ${count == 1 ? 'person' : 'people'} in view.'),
          );
          return;
        case VisionIntent.safety:
          if (!await _requireAnswerScene()) return;
          await _safetyAnswer();
          return;
        case VisionIntent.findObject:
          if (!await _requireAnswerScene()) return;
          await _objectQuery(normalized);
          return;
        case VisionIntent.describeScene:
          await scan(
            detailed:
                normalized.contains('describe') ||
                normalized.contains('more detail') ||
                normalized.contains('और बताओ'),
          );
          return;
      }
    } finally {
      if (phase == VisionPhase.analyzing) _state.finish();
      if (!_disposed) _safeNotify();
    }
  }

  Future<bool> _requireAnswerScene() async {
    if (_answerScene != null) return true;
    await _speakError(
      hindi
          ? 'कैमरा अभी तैयार नहीं है। स्क्रीन दबाकर फिर पूछिए।'
          : 'The camera is not ready. Hold and ask again.',
    );
    return false;
  }

  Future<void> _objectQuery(String normalized) async {
    var query = normalized
        .replaceFirst(RegExp(r'^(please\s+)?'), '')
        .replaceFirst(RegExp(r'^(can you|could you|do you)\s+'), '')
        .replaceFirst(
          RegExp(
            r'^(find|where is|where are|how far is|how far are|is there|do you see|can you see)\s+',
          ),
          '',
        )
        .replaceFirst(RegExp(r'^(the|a|an|my|our)\s+'), '')
        .replaceFirst(
          RegExp(r'\s+(in front of me|ahead|around|here|please)$'),
          '',
        )
        .replaceFirst(
          RegExp(r'\s+(कहाँ|कहां|कितनी दूर)(\s+है)?$'),
          '',
        )
        .trim();
    const hindiObjects = {
      'कुर्सी': 'chair',
      'मेज़': 'table',
      'मेज': 'table',
      'बोतल': 'bottle',
      'कप': 'cup',
      'कटोरा': 'bowl',
      'किताब': 'book',
      'लैपटॉप': 'laptop',
      'फ़ोन': 'cell phone',
      'फोन': 'cell phone',
      'टीवी': 'tv',
      'बैग': 'backpack',
      'कार': 'car',
      'मोटरसाइकिल': 'motorcycle',
      'साइकिल': 'bicycle',
      'बस': 'bus',
      'ट्रक': 'truck',
      'कुत्ता': 'dog',
      'बिल्ली': 'cat',
      'व्यक्ति': 'person',
      'आदमी': 'person',
    };
    query = hindiObjects[query] ?? query;
    final current = _answerScene;
    if (query == 'it' || query == 'that' || query == 'this') {
      query = current?.objects.isNotEmpty == true
          ? current!.objects.first.label
          : query;
    }
    if (query.isEmpty) {
      await scan();
      return;
    }
    const unsupported = {
      'door': 'doors',
      'doors': 'doors',
      'stairs': 'stairs',
      'staircase': 'stairs',
      'steps': 'steps',
      'curb': 'curbs',
      'kerb': 'curbs',
      'pothole': 'potholes',
      'pole': 'poles',
      'keys': 'keys',
      'key': 'keys',
    };
    if (unsupported.containsKey(query)) {
      await _speak(
        hindi
            ? 'मैं ${unsupported[query]} भरोसे से नहीं पहचान सकता।'
            : 'I cannot reliably recognise ${unsupported[query]} with this camera model.',
      );
      return;
    }
    final object = current?.bestFor(query);
    if (object == null) {
      await _speak(
        hindi
            ? '$query नहीं दिख रहा। फ़ोन धीरे-धीरे घुमाइए।'
            : 'I don\'t see $query. Move the phone slowly.',
      );
      return;
    }
    await _speak(findAnswer(current, query, hindi: hindi));
  }

  Future<void> _safetyAnswer() async {
    final objects = _answerScene?.objects ?? const <VisionObject>[];
    final nearest =
        objects
            .where(
              (o) =>
                  o.zone == 'center' || o.zone == 'left' || o.zone == 'right',
            )
            .where((o) => o.distanceM < 3.0)
            .toList()
          ..sort((a, b) => a.distanceM.compareTo(b.distanceM));
    if (nearest.isEmpty) {
      await _speak(
        hindi
            ? 'दो मीटर के भीतर कोई पहचानी वस्तु नहीं दिख रही। मैं रास्ता सुरक्षित होने की गारंटी नहीं दे सकता।'
            : 'No recognised object within two metres. I can\'t guarantee the path is clear.',
      );
      return;
    }
    final o = nearest.first;
    await _speak(
      hindi
          ? '${o.hindiLabel}, ${o.distanceWords(hindi: true)} ${o.positionPhrase(hindi: true)}। मैं रास्ता सुरक्षित होने की गारंटी नहीं दे सकता।'
          : '${o.displayLabel}, ${o.distanceWords()} ${o.positionPhrase()}. I can\'t guarantee the path is clear.',
    );
  }

  Future<void> readText() async {
    if (busy || !isAndroid || _disposed) return;
    if (!_state.canAnalyze && phase != VisionPhase.analyzing) return;
    _state.analysisStarted();
    busy = true;
    _safeNotify();
    try {
      final raw = await _methods.invokeMapMethod<String, dynamic>('readText');
      if (raw == null) {
        await _speak(hindi ? 'कुछ पढ़ने को नहीं मिला।' : 'No readable text.');
        return;
      }
      final result = VisionOcrResult.fromJson(raw);
      lastOcr = result;
      if (result.isEmpty) {
        await _speak(
          hindi
              ? 'कुछ पढ़ने को नहीं मिला। फ़ोन पास लाइए।'
              : 'No readable text. Move the phone closer.',
        );
        return;
      }
      final text = result.text.trim();
      final spoken = text.length > 1200
          ? '${text.substring(0, 1200)}. There is more text on screen.'
          : text;
      await _speak(spoken);
    } catch (_) {
      await _speak(
        hindi
            ? 'पढ़ नहीं पाया। फ़ोन पास लाइए।'
            : 'Could not read that. Move the phone closer.',
      );
    } finally {
      busy = false;
      if (phase == VisionPhase.analyzing) _state.finish();
      _safeNotify();
    }
  }

  Future<void> _setLanguage(String language, {bool announce = false}) async {
    settings = settings.copyWith(language: language);
    await _persistSettings();
    _onLanguageChanged?.call(language);
    _safeNotify();
    try {
      await _methods.invokeMethod('setLanguage', {'language': language});
    } catch (_) {}
    if (announce) {
      await _speak(
        language.startsWith('hi')
            ? 'अब हिंदी में सुनूंगा।'
            : 'Speaking English now.',
      );
    }
  }

  Future<void> setSpeechEnabled(bool enabled) async {
    settings = settings.copyWith(speechEnabled: enabled);
    await _persistSettings();
    _safeNotify();
    if (!enabled) await stopSpeaking();
  }

  Future<void> setLanguage(String language) async {
    await _setLanguage(language, announce: true);
  }

  void addLog({required bool fromUser, required String text}) {
    log.add(VisionLogEntry(fromUser: fromUser, text: text, at: DateTime.now()));
    while (log.length > 24) {
      log.removeAt(0);
    }
    if (!_disposed) _safeNotify();
  }

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _pollTimer?.cancel();
    _speechWatchdog?.cancel();
    _eventsSub?.cancel();
    _speechGeneration++;
    unawaited(_cancelListening());
    unawaited(_tts.stop().then((_) => _tts.dispose()).catchError((_) {}));
    unawaited(_methods.invokeMethod('stopSpeaking').catchError((_) => null));
    unawaited(_methods.invokeMethod('stop').catchError((_) => null));
    super.dispose();
  }
}
