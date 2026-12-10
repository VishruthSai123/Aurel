import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

import 'models.dart';

class VoiceNoteRecording {
  const VoiceNoteRecording({
    required this.path,
    required this.durationSeconds,
    required this.bytes,
  });

  final String path;
  final int durationSeconds;
  final int bytes;
}

/// Bridge to the Android audio/Bluetooth plugin.
///
/// Web is treated as a non-device preview; Android uses real Android APIs.
/// No route is claimed as "earbuds" unless Android reports a Bluetooth output.
class AurelDeviceService {
  AurelDeviceService();

  static const _methods = MethodChannel('ai.aurel/audio');
  static const _events = EventChannel('ai.aurel/audio_events');
  Stream<Map<String, dynamic>>? _eventStream;

  bool get isNativeAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  bool get isPreviewPlatform => kIsWeb;

  Stream<Map<String, dynamic>> get events {
    if (!isNativeAndroid) return const Stream.empty();
    return _eventStream ??= _events.receiveBroadcastStream().map((event) {
      if (event is Map) {
        return event.map((key, value) => MapEntry(key.toString(), value));
      }
      return <String, dynamic>{};
    });
  }

  Stream<BluetoothDevice> get deviceChanges => events
      .where((event) =>
          event['type'] == 'routeChanged' && event['snapshot'] is Map)
      .map((event) => fromNativeMap(
            Map<String, dynamic>.from(event['snapshot'] as Map),
          ));

  BluetoothDevice get previewDevice => _previewDevice;

  Future<BluetoothDevice> snapshot() async {
    if (isPreviewPlatform) return _previewDevice;
    if (!isNativeAndroid) return const BluetoothDevice.unknown();
    try {
      final raw = await _methods.invokeMapMethod<String, dynamic>('getSnapshot');
      if (raw == null) return const BluetoothDevice.unknown();
      return fromNativeMap(raw);
    } on PlatformException {
      rethrow;
    } catch (_) {
      return const BluetoothDevice.unknown();
    }
  }

  Future<Map<String, dynamic>?> rawSnapshot() async {
    if (!isNativeAndroid) return null;
    try {
      return await _methods.invokeMapMethod<String, dynamic>('getSnapshot');
    } catch (_) {
      return null;
    }
  }

  Future<bool> ensureBluetoothPermission() async {
    if (!isNativeAndroid) return true;
    try {
      final current = await Permission.bluetoothConnect.status;
      if (current.isGranted) return true;
      final requested = await Permission.bluetoothConnect.request();
      return requested.isGranted;
    } catch (_) {
      return false;
    }
  }

  Future<bool> isBluetoothPermissionGranted() async {
    if (!isNativeAndroid) return true;
    try {
      return Permission.bluetoothConnect.isGranted;
    } catch (_) {
      return false;
    }
  }

  Future<bool> startMicTest() async {
    if (!isNativeAndroid) return false;
    try {
      final result = await _methods.invokeMethod<bool>('startMicTest');
      return result ?? false;
    } on PlatformException {
      rethrow;
    }
  }

  Future<void> stopMicTest() async {
    if (!isNativeAndroid) return;
    try {
      await _methods.invokeMethod<void>('stopMicTest');
    } catch (_) {
      // The screen may be disposed while the native side is already stopping.
    }
  }

  Future<bool> isCallActive() async {
    if (!isNativeAndroid) return false;
    try {
      final result = await _methods.invokeMethod<bool>('isCallActive');
      return result ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> startVoiceNoteRecording({bool fastStart = false}) async {
    if (!isNativeAndroid) return false;
    try {
      final result = await _methods.invokeMethod<bool>('startRecording', {
        'fastStart': fastStart,
      });
      return result ?? false;
    } on PlatformException {
      rethrow;
    }
  }

  Future<VoiceNoteRecording> stopVoiceNoteRecording() async {
    if (!isNativeAndroid) {
      throw PlatformException(
        code: 'UNSUPPORTED',
        message: 'Voice-note recording is available on Android.',
      );
    }
    final raw = await _methods.invokeMapMethod<String, dynamic>('stopRecording');
    if (raw == null) {
      throw PlatformException(
        code: 'RECORDING_FAILED',
        message: 'The recorder returned no file.',
      );
    }
    final path = raw['path']?.toString() ?? '';
    if (path.isEmpty) {
      throw PlatformException(
        code: 'RECORDING_FAILED',
        message: 'The recorder returned no file path.',
      );
    }
    return VoiceNoteRecording(
      path: path,
      durationSeconds: (raw['duration_seconds'] as num?)?.toInt() ?? 1,
      bytes: (raw['bytes'] as num?)?.toInt() ?? 0,
    );
  }

  Future<void> deleteVoiceNoteRecording(String path) async {
    if (!isNativeAndroid) return;
    try {
      await _methods.invokeMethod<void>('deleteRecording', {'path': path});
    } catch (_) {}
  }

  Future<bool> playTestTone() async {
    if (!isNativeAndroid) return false;
    try {
      final result = await _methods.invokeMethod<bool>('playTestTone');
      return result ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> requestAudioFocus() async {
    if (!isNativeAndroid) return true;
    final result = await _methods.invokeMethod<bool>('requestAudioFocus');
    return result ?? false;
  }

  Future<void> abandonAudioFocus() async {
    if (!isNativeAndroid) return;
    try {
      await _methods.invokeMethod<void>('abandonAudioFocus');
    } catch (_) {}
  }

  Future<void> openBluetoothSettings() async {
    if (!isNativeAndroid) return;
    try {
      await _methods.invokeMethod<void>('openBluetoothSettings');
    } catch (_) {}
  }

  BluetoothDevice fromNativeMap(Map<String, dynamic> raw) {
    final routeName = raw['route']?.toString() ?? 'none';
    final route = switch (routeName) {
      'bluetooth' => AudioRoute.earbuds,
      'wired' => AudioRoute.wired,
      'usb' => AudioRoute.usb,
      'speaker' => AudioRoute.speaker,
      _ => AudioRoute.none,
    };
    final timestamp = raw['timestamp'];
    return BluetoothDevice(
      connected: raw['connected'] == true,
      name: raw['name']?.toString() ?? 'Phone speaker',
      route: route,
      codec: raw['link']?.toString() ?? '—',
      battery: raw['battery'] is num ? (raw['battery'] as num).toInt() : null,
      micRouteVerified: raw['micRouteVerified'] == true,
      inputName: raw['inputName']?.toString() ?? 'Unknown input',
      inputRoute: raw['inputRoute']?.toString() ?? 'Unknown',
      bluetoothPermissionDenied: raw['bluetoothPermissionDenied'] == true,
      isScoOn: raw['isScoOn'] == true,
      isSpeakerphoneOn: raw['isSpeakerphoneOn'] == true,
      audioMode: raw['audioMode']?.toString() ?? 'normal',
      source: 'android',
      updatedAt: timestamp is num
          ? DateTime.fromMillisecondsSinceEpoch(timestamp.toInt())
          : DateTime.now(),
    );
  }

  static const _previewDevice = BluetoothDevice(
    connected: true,
    name: 'AURA TWS · 02',
    route: AudioRoute.earbuds,
    codec: 'A2DP · HFP',
    battery: 78,
    micRouteVerified: false,
    inputName: 'AURA TWS mic',
    inputRoute: 'Bluetooth mic',
    isScoOn: false,
    isSpeakerphoneOn: false,
    source: 'preview',
    audioMode: 'normal',
  );
}
