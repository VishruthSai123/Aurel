import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../app/theme/aur_colors.dart';
import '../../app/theme/aur_type.dart';
import '../../core/app_controller.dart';
import '../../core/aurel_languages.dart';
import '../../shared/widgets/aur_buttons.dart';
import 'vision_controller.dart';
import 'vision_models.dart';
import 'vision_state.dart';

class VisionScreen extends StatefulWidget {
  const VisionScreen({super.key});

  @override
  State<VisionScreen> createState() => _VisionScreenState();
}

class _VisionScreenState extends State<VisionScreen>
    with WidgetsBindingObserver {
  late final VisionController _controller;
  late final AppController _app;
  bool _introSpoken = false;

  int? _pressPointer;
  Duration _pressDownAt = Duration.zero;
  bool _listeningFromPress = false;
  bool _pressStoppedSpeech = false;
  bool _wasListening = false;

  @override
  void initState() {
    super.initState();
    _app = context.read<AppController>();
    _controller = VisionController(
      apiProvider: _app.apiForRequest,
      onUsage: _app.applyAurelUsage,
      deviceService: _app.deviceService,
      defaultLanguage: AurelLanguages.code(_app.settings.language),
      onLanguageChanged: (language) {
        _app.updateSettings(_app.settings.copyWith(language: language));
      },
    );
    _controller.addListener(_refresh);
    WidgetsBinding.instance.addObserver(this);
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await _controller.start();
      if (!mounted) return;
      await _presentSafetyNoticeIfNeeded();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      if (!mounted || _introSpoken || !_controller.started) return;
      _introSpoken = true;
      if (_controller.micBlocked) {
        await _controller.announceMicrophoneNeeded();
      } else {
        await _controller.announceReady();
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_controller.resumeFromBackground());
    } else if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(_controller.pauseForBackground());
    }
  }

  Future<void> _presentSafetyNoticeIfNeeded() async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool('aurel.vision.safetyAccepted') == true) return;
    if (!mounted) return;
    // Read the notice without making a blind listener hunt for a button.
    unawaited(_controller.announceSafety());
    var accepted = false;
    await showModalBottomSheet<void>(
      context: context,
      isDismissible: false,
      enableDrag: false,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) {
        final aur = sheetContext.aur;
        return PopScope(
          canPop: false,
          child: Container(
            decoration: BoxDecoration(
              color: aur.bg,
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(26),
              ),
              border: Border.all(color: aur.hairline),
            ),
            padding: const EdgeInsets.fromLTRB(20, 18, 20, 28),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Before you look',
                  style: AurType.display(sheetContext, size: 31),
                ),
                const SizedBox(height: 12),
                Text(
                  'AUREL Eyes is an assistant, not a replacement for your cane, '
                  'guide dog or mobility training. It estimates distances from the '
                  'camera and can be wrong. It cannot tell you that a road or path '
                  'is safe, and it does not recognise every hazard.',
                  style: AurType.sansStyle(
                    sheetContext,
                    size: 12.5,
                    color: aur.inkMuted,
                    height: 1.6,
                  ),
                ),
                const SizedBox(height: 14),
                Text(
                  'Camera frames and recognised text stay on this phone. Only the '
                  'sentence being spoken is sent to Sarvam for a natural voice.',
                  style: AurType.sansStyle(
                    sheetContext,
                    size: 11.5,
                    color: aur.inkFaint,
                    height: 1.5,
                  ),
                ),
                const SizedBox(height: 18),
                AurButton(
                  label: 'I understand',
                  icon: Icons.check_rounded,
                  expand: true,
                  onTap: () {
                    accepted = true;
                    Navigator.of(sheetContext).pop();
                  },
                ),
              ],
            ),
          ),
        );
      },
    );
    if (accepted) {
      await prefs.setBool('aurel.vision.safetyAccepted', true);
    }
  }

  void _refresh() {
    final listening = _controller.listening;
    if (listening && !_wasListening) {
      // The recognizer is ready now, not merely requested. This cue tells a
      // blind user when to start speaking.
      unawaited(HapticFeedback.mediumImpact());
    } else if (!listening && _wasListening) {
      unawaited(HapticFeedback.lightImpact());
    }
    _wasListening = listening;
    if (mounted) setState(() {});
  }

  // A short tap is a scene request; a press that lasts starts recognition and
  // the release submits it. This removes every wake-word and mic button while
  // keeping one predictable gesture for a blind user.
  void _onPressDown(PointerDownEvent event) {
    if (_pressPointer != null) return;
    _pressPointer = event.pointer;
    _pressDownAt = event.timeStamp;
    _listeningFromPress = false;
    _pressStoppedSpeech = false;
    final phase = _controller.phase;
    final canStart =
        phase == VisionPhase.idle ||
        phase == VisionPhase.error ||
        phase == VisionPhase.speaking;
    if (!canStart || _controller.busy) return;
    if (phase == VisionPhase.speaking) {
      _pressStoppedSpeech = true;
    }
    unawaited(HapticFeedback.selectionClick());
    _listeningFromPress = true;
    // startListening stops any current answer before arming the recorder, so
    // a press during TTS both silences AUREL and starts the new capture.
    unawaited(_controller.startListening());
  }

  void _onPressUp(PointerUpEvent event) {
    if (event.pointer != _pressPointer) return;
    _pressPointer = null;
    if (_listeningFromPress) {
      _listeningFromPress = false;
      final held = event.timeStamp - _pressDownAt;
      if (held < const Duration(milliseconds: 500)) {
        // A short tap is a scene request. Stop and remove the tiny recording
        // before speaking the scene summary. A tap that only stopped AUREL's
        // previous answer does not trigger a second question.
        unawaited(
          _controller.cancelListening().then((_) {
            if (mounted &&
                !_pressStoppedSpeech &&
                !_controller.processing &&
                !_controller.busy) {
              unawaited(_controller.scan());
            }
          }),
        );
        _pressStoppedSpeech = false;
        return;
      }
      unawaited(_controller.finishListening());
      _pressStoppedSpeech = false;
      return;
    }
    if (!_controller.processing && !_controller.busy) {
      unawaited(_controller.scan());
    }
  }

  void _onPressCancel(PointerCancelEvent event) {
    if (event.pointer != _pressPointer) return;
    _pressPointer = null;
    if (_listeningFromPress) {
      _listeningFromPress = false;
      unawaited(_controller.cancelListening());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _controller.removeListener(_refresh);
    _controller.dispose();
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    super.dispose();
  }

  Future<void> _openSettings() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _VisionSettingsSheet(controller: _controller),
    );
  }

  @override
  Widget build(BuildContext context) {
    final aur = context.aur;
    final scene = _controller.scene;
    final lastLog = _controller.log.isEmpty ? null : _controller.log.last;
    final stateLine = switch (_controller.phase) {
      VisionPhase.idle =>
        _controller.cameraReady ? 'HOLD TO TALK' : 'STARTING CAMERA',
      VisionPhase.arming => 'ARMING MIC',
      VisionPhase.listening => 'LISTENING',
      VisionPhase.finalizing => 'STOPPING',
      VisionPhase.transcribing => 'HEARING YOU',
      VisionPhase.analyzing => _controller.busy ? 'READING' : 'THINKING',
      VisionPhase.speaking => 'SPEAKING',
      VisionPhase.error => 'TRY AGAIN',
    };

    return Scaffold(
      backgroundColor: const Color(0xFF070707),
      body: SafeArea(
        child: Column(
          children: [
            _Header(
              state: stateLine,
              onBack: () => Navigator.of(context).maybePop(),
              onSettings: _openSettings,
            ),
            Expanded(
              child: Semantics(
                container: true,
                explicitChildNodes: true,
                label:
                    'Hold anywhere to speak. Release to send. '
                    'Tap once for what is in front of you.',
                child: Listener(
                  behavior: HitTestBehavior.opaque,
                  onPointerDown: _onPressDown,
                  onPointerUp: _onPressUp,
                  onPointerCancel: _onPressCancel,
                  child: Column(
                    children: [
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(12, 2, 12, 6),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(24),
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                if (_controller.isAndroid)
                                  IgnorePointer(
                                    child: AndroidView(
                                      viewType: 'ai.aurel.vision/preview',
                                      creationParams: const <String, dynamic>{},
                                      creationParamsCodec:
                                          const StandardMessageCodec(),
                                    ),
                                  )
                                else
                                  const ColoredBox(
                                    color: Color(0xFF111111),
                                    child: Center(
                                      child: Text(
                                        'AUREL Eyes requires Android.',
                                        style: TextStyle(color: Colors.white70),
                                      ),
                                    ),
                                  ),
                                Positioned(
                                  left: 10,
                                  top: 10,
                                  right: 10,
                                  child: _PreviewBadges(
                                    controller: _controller,
                                    scene: scene,
                                  ),
                                ),
                                IgnorePointer(
                                  child: _HoldOverlay(controller: _controller),
                                ),
                                if (_controller.busy)
                                  const ColoredBox(
                                    color: Color(0x55000000),
                                    child: Center(
                                      child: CircularProgressIndicator(
                                        color: Color(0xFFD9B873),
                                        strokeWidth: 2,
                                      ),
                                    ),
                                  ),
                                if (_controller.error != null)
                                  Positioned(
                                    left: 12,
                                    right: 12,
                                    bottom: 12,
                                    child: _ErrorBanner(
                                      message: _controller.error!,
                                      aur: aur,
                                      onRetry: () async {
                                        await _controller.start();
                                        if (_controller.started) {
                                          await _controller.announceReady();
                                        }
                                        if (mounted) setState(() {});
                                      },
                                      onSettings: openAppSettings,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      if (lastLog != null) _LastSpoken(entry: lastLog),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 3, 16, 8),
                        child: Text(
                          _controller.settings.hindi
                              ? 'स्क्रीन पर कहीं भी दबाकर रखिए और पूछिए · छोड़िए और भेजिए · एक टैप में सामने क्या है · टॉर्च अपने आप'
                              : 'Hold anywhere and speak · release to send · '
                                    'tap once for what’s in front of you · '
                                    'torch is automatic',
                          textAlign: TextAlign.center,
                          style: AurType.label(
                            context,
                            size: 6.8,
                            letterSpacing: 0.8,
                            color: const Color(0xFF7D796F),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({
    required this.state,
    required this.onBack,
    required this.onSettings,
  });

  final String state;
  final VoidCallback onBack;
  final VoidCallback onSettings;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 5, 10, 5),
      child: Row(
        children: [
          _HeaderButton(
            icon: Icons.arrow_back_ios_new_rounded,
            label: 'Back',
            onTap: onBack,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'AUREL EYES',
                  style: AurType.label(
                    context,
                    size: 10.5,
                    letterSpacing: 2.2,
                    color: const Color(0xFFEBD5A3),
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  state,
                  style: AurType.label(
                    context,
                    size: 7.5,
                    letterSpacing: 1.4,
                    color:
                        state == 'LISTENING' ||
                            state == 'SPEAKING' ||
                            state == 'HEARING YOU' ||
                            state == 'ARMING MIC'
                        ? const Color(0xFF83C9A2)
                        : state == 'TRY AGAIN'
                        ? const Color(0xFFE37C6B)
                        : const Color(0xFFA9A397),
                  ),
                ),
              ],
            ),
          ),
          _HeaderButton(
            icon: Icons.tune_rounded,
            label: 'Settings',
            onTap: onSettings,
          ),
        ],
      ),
    );
  }
}

class _HeaderButton extends StatelessWidget {
  const _HeaderButton({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: label,
      child: Material(
        color: Colors.white.withValues(alpha: 0.07),
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: SizedBox(
            width: 42,
            height: 42,
            child: Icon(icon, size: 19, color: const Color(0xFFE8E2D7)),
          ),
        ),
      ),
    );
  }
}

class _PreviewBadges extends StatelessWidget {
  const _PreviewBadges({required this.controller, required this.scene});

  final VisionController controller;
  final VisionScene? scene;

  @override
  Widget build(BuildContext context) {
    final statusBadge = controller.speaking
        ? const _Badge(label: 'SPEAKING', icon: Icons.graphic_eq_rounded)
        : controller.listening
        ? const _Badge(label: 'LISTENING', icon: Icons.mic_rounded)
        : controller.transcribing
        ? const _Badge(label: 'HEARING', icon: Icons.hearing_rounded)
        : controller.processing
        ? const _Badge(label: 'THINKING', icon: Icons.auto_awesome_rounded)
        : controller.busy
        ? const _Badge(label: 'READING', icon: Icons.document_scanner_outlined)
        : null;
    final badges = <Widget>[
      const _Badge(label: 'ON-DEVICE', icon: Icons.lock_outline_rounded),
      if (scene?.torch == true)
        const _Badge(label: 'TORCH ON', icon: Icons.flashlight_on_rounded),
      ?statusBadge,
    ];
    return Wrap(spacing: 6, runSpacing: 6, children: badges);
  }
}

class _Badge extends StatelessWidget {
  const _Badge({required this.label, required this.icon});

  final String label;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      decoration: BoxDecoration(
        color: const Color(0xFF070707).withValues(alpha: 0.52),
        borderRadius: BorderRadius.circular(99),
        border: Border.all(color: Colors.white.withValues(alpha: 0.12)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 11, color: const Color(0xFFEBD5A3)),
          const SizedBox(width: 5),
          Text(
            label,
            style: const TextStyle(
              color: Color(0xFFE8E2D7),
              fontSize: 7.2,
              letterSpacing: 1.1,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

class _HoldOverlay extends StatelessWidget {
  const _HoldOverlay({required this.controller});

  final VisionController controller;

  @override
  Widget build(BuildContext context) {
    final IconData icon;
    final String title;
    final String caption;
    if (controller.phase == VisionPhase.speaking) {
      icon = Icons.graphic_eq_rounded;
      title = 'AUREL is speaking';
      caption = 'Press and hold to interrupt, or tap to stop.';
    } else if (controller.phase == VisionPhase.arming) {
      icon = Icons.mic_none_rounded;
      title = 'Opening microphone';
      caption = 'Keep holding. Speak as soon as the cue sounds.';
    } else if (controller.phase == VisionPhase.listening) {
      icon = Icons.mic_rounded;
      title = 'Listening';
      caption = 'Speak now. Release when you’re done.';
    } else if (controller.phase == VisionPhase.finalizing) {
      icon = Icons.mic_off_rounded;
      title = 'Got it';
      caption = 'Stopping the microphone.';
    } else if (controller.phase == VisionPhase.transcribing) {
      icon = Icons.hearing_rounded;
      title = 'Hearing you';
      caption = 'Turning your voice into a question.';
    } else if (controller.phase == VisionPhase.analyzing) {
      icon = controller.busy
          ? Icons.document_scanner_outlined
          : Icons.auto_awesome_rounded;
      title = controller.busy ? 'Reading' : 'Thinking';
      caption = controller.busy
          ? 'Hold still for a moment.'
          : 'Putting your answer together.';
    } else if (controller.micBlocked) {
      icon = Icons.mic_off_rounded;
      title = 'Microphone needed';
      caption = controller.voiceError ?? 'Allow microphone access in Settings.';
    } else if (controller.voiceError != null) {
      icon = Icons.mic_none_rounded;
      title = 'Try again';
      caption = controller.voiceError!;
    } else if (!controller.cameraReady) {
      icon = Icons.photo_camera_outlined;
      title = 'Starting camera';
      caption = 'Hold the phone forward, about chest height.';
    } else {
      icon = Icons.mic_none_rounded;
      title = 'Hold anywhere';
      caption = 'Ask what’s in front of you. Release to send.';
    }

    return Center(
      child: Semantics(
        liveRegion: true,
        label: '$title. $caption',
        child: Container(
          margin: const EdgeInsets.symmetric(horizontal: 28),
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 18),
          decoration: BoxDecoration(
            color: const Color(0xFF070707).withValues(alpha: 0.58),
            borderRadius: BorderRadius.circular(22),
            border: Border.all(color: Colors.white.withValues(alpha: 0.1)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 42, color: const Color(0xFFEBD5A3)),
              const SizedBox(height: 10),
              Text(
                title,
                textAlign: TextAlign.center,
                style: AurType.display(context, size: 29, color: Colors.white),
              ),
              const SizedBox(height: 7),
              Text(
                caption,
                textAlign: TextAlign.center,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: AurType.sansStyle(
                  context,
                  size: 12,
                  color: const Color(0xFFC9C2B4),
                  height: 1.45,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _LastSpoken extends StatelessWidget {
  const _LastSpoken({required this.entry});

  final VisionLogEntry entry;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      liveRegion: true,
      label: entry.text,
      child: Container(
        width: double.infinity,
        margin: const EdgeInsets.fromLTRB(16, 2, 16, 4),
        padding: const EdgeInsets.fromLTRB(12, 9, 12, 9),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.055),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
        ),
        child: Row(
          children: [
            const Icon(
              Icons.graphic_eq_rounded,
              size: 13,
              color: Color(0xFFEBD5A3),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                entry.text,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Color(0xFFE8E2D7),
                  fontSize: 11.5,
                  height: 1.35,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ErrorBanner extends StatelessWidget {
  const _ErrorBanner({
    required this.message,
    required this.aur,
    required this.onRetry,
    required this.onSettings,
  });

  final String message;
  final AurPalette aur;
  final VoidCallback onRetry;
  final VoidCallback onSettings;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: const Color(0xFF1B1010).withValues(alpha: 0.94),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: aur.danger.withValues(alpha: 0.45)),
      ),
      child: Row(
        children: [
          Icon(Icons.warning_amber_rounded, size: 18, color: aur.danger),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Color(0xFFE8E2D7), fontSize: 11),
            ),
          ),
          TextButton(onPressed: onRetry, child: const Text('Retry')),
          TextButton(onPressed: onSettings, child: const Text('Settings')),
        ],
      ),
    );
  }
}

class _VisionSettingsSheet extends StatelessWidget {
  const _VisionSettingsSheet({required this.controller});

  final VisionController controller;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final aur = context.aur;
        final settings = controller.settings;
        return Container(
          decoration: BoxDecoration(
            color: aur.bg,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(26)),
            border: Border.all(color: aur.hairline),
          ),
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: Container(
                    width: 42,
                    height: 4,
                    decoration: BoxDecoration(
                      color: aur.hairline,
                      borderRadius: BorderRadius.circular(99),
                    ),
                  ),
                ),
                const SizedBox(height: 18),
                Text('AUREL Eyes', style: AurType.display(context, size: 28)),
                const SizedBox(height: 8),
                Text(
                  'Hold anywhere on the screen, ask what is in front of you, then '
                  'release. A quick tap answers what is in front of you. The torch '
                  'turns on automatically when the scene is dark.',
                  style: AurType.sansStyle(
                    context,
                    size: 11.5,
                    color: aur.inkMuted,
                    height: 1.45,
                  ),
                ),
                const SizedBox(height: 12),
                SwitchListTile.adaptive(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Speak answers aloud'),
                  subtitle: const Text('Uses Sarvam voice for natural speech'),
                  value: settings.speechEnabled,
                  onChanged: controller.setSpeechEnabled,
                ),
                const SizedBox(height: 6),
                Text(
                  'SPOKEN LANGUAGE',
                  style: AurType.label(context, size: 7.5, letterSpacing: 1.4),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: _LanguageChoice(
                        label: 'English',
                        selected: !settings.hindi,
                        onTap: () => controller.setLanguage('en-IN'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _LanguageChoice(
                        label: 'हिन्दी',
                        selected: settings.hindi,
                        onTap: () => controller.setLanguage('hi-IN'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: aur.surface.withValues(alpha: 0.6),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: aur.hairline),
                  ),
                  child: Text(
                    'Camera frames and recognised text stay on this phone. Only the '
                    'sentence being spoken is sent to Sarvam. The microphone opens '
                    'only while you hold the screen; AUREL does not store that audio. '
                    'The on-device model recognises common objects, not every hazard.',
                    style: AurType.sansStyle(
                      context,
                      size: 10.5,
                      color: aur.inkMuted,
                      height: 1.45,
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                AurButton(
                  label: 'Close',
                  onTap: () => Navigator.of(context).pop(),
                  expand: true,
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _LanguageChoice extends StatelessWidget {
  const _LanguageChoice({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final aur = context.aur;
    return Semantics(
      button: true,
      selected: selected,
      child: Material(
        color: selected
            ? aur.brass.withValues(alpha: 0.16)
            : aur.surface.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(14),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 13),
            child: Center(
              child: Text(
                label,
                style: AurType.sansStyle(
                  context,
                  size: 13,
                  weight: selected ? FontWeight.w600 : FontWeight.w400,
                  color: selected ? aur.brassText : aur.ink,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
