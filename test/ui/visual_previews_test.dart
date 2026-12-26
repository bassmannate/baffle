import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:baffle/dsp/biquad_filter.dart';
import 'package:baffle/dsp/wav_codec.dart';
import 'package:baffle/main.dart';
import 'package:baffle/services/rig_bank_service.dart';
import 'package:baffle/services/usb_drive_service.dart';
import 'package:baffle/ui/widgets/biquad_curve_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _makeSonicIrWav({double peak = 0.5, int length = 1024}) {
  const encoder = WavEncoder();
  final samples = Float64List(length);
  for (int i = 0; i < length; i++) {
    final env = math.exp(-i / 140.0);
    samples[i] = peak * env * math.cos(2.0 * math.pi * 600.0 * i / 44100.0);
  }
  return encoder.encode(samples, sampleRate: 44100);
}

Uint8List _make48kSourceWav({int frames = 2048}) {
  const sampleRate = 48000;
  const blockAlign = 4;
  final dataSize = frames * blockAlign;
  final out = Uint8List(44 + dataSize);
  final view = ByteData.sublistView(out);

  out.setRange(0, 4, ascii.encode('RIFF'));
  view.setUint32(4, 36 + dataSize, Endian.little);
  out.setRange(8, 12, ascii.encode('WAVE'));
  out.setRange(12, 16, ascii.encode('fmt '));
  view.setUint32(16, 16, Endian.little);
  view.setUint16(20, 1, Endian.little);
  view.setUint16(22, 2, Endian.little);
  view.setUint32(24, sampleRate, Endian.little);
  view.setUint32(28, sampleRate * blockAlign, Endian.little);
  view.setUint16(32, blockAlign, Endian.little);
  view.setUint16(34, 16, Endian.little);
  out.setRange(36, 40, ascii.encode('data'));
  view.setUint32(40, dataSize, Endian.little);

  for (int i = 0; i < frames; i++) {
    final env = math.exp(-i / 260.0);
    final s = 0.35 *
        env *
        (0.6 * math.sin(2.0 * math.pi * 90.0 * i / sampleRate) +
            0.4 * math.sin(2.0 * math.pi * 2400.0 * i / sampleRate));
    final v = (s * 32767).round().clamp(-32768, 32767);
    final off = 44 + i * blockAlign;
    view.setInt16(off, v, Endian.little);
    view.setInt16(off + 2, v, Endian.little);
  }
  return out;
}

void main() {
  late Directory tempRoot;
  late Directory driveDir;
  late Directory localDir;
  late Directory banksDir;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('baffle_visuals_test_');
    driveDir = await Directory('${tempRoot.path}/SONICIR').create();
    localDir = await Directory('${tempRoot.path}/LOCAL').create();
    banksDir = await Directory('${tempRoot.path}/BANKS').create();
  });

  tearDown(() async {
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  Future<void> pumpUntilDecoded(WidgetTester tester) async {
    await tester.pump();
    for (int i = 0; i < 60; i++) {
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      await tester.pump();
      final busyScan = find.byType(LinearProgressIndicator).evaluate().isNotEmpty;
      final loadingWave = find
          .byKey(const ValueKey<String>('ir_waveform_loading_state'))
          .evaluate()
          .isNotEmpty;
      if (i >= 2 && !busyScan && !loadingWave) {
        break;
      }
    }
    await tester.pumpAndSettle();
  }

  testWidgets('Tone Shaping curve renders Flat (bypass) when expanded and updates live on control changes', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final service = UsbDriveService(
      driveDetectorOverride: () async => const <DetectedDrive>[],
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: service,
        rigBankService: RigBankService(baseDirectoryOverride: banksDir),
        enableDrivePolling: false,
      ),
    );
    await tester.pumpAndSettle();

    // Hidden while Tone Shaping panel is collapsed.
    expect(
      find.byKey(const ValueKey<String>('tone_shaping_curve_view')),
      findsNothing,
    );

    // Expand Tone Shaping panel.
    await tester.tap(
      find.byKey(const ValueKey<String>('tone_shaping_toggle_button')),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('tone_shaping_curve_view')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('biquad_curve_canvas')),
      findsOneWidget,
    );
    expect(find.text('Flat (bypass)'), findsOneWidget);

    final bypassCanvas = tester.widget<CustomPaint>(
      find.byKey(const ValueKey<String>('biquad_curve_canvas')),
    );
    final bypassPainter = bypassCanvas.painter as BiquadCurvePainter;
    expect(bypassPainter.settings, equals(ToneShapingSettings.bypassed));
    expect(bypassPainter.curve.isBypassed, isTrue);

    // Enable HPF and boost Mid -> curve painter updates with non-bypassed settings.
    final hpfSwitch = find.byKey(const ValueKey<String>('tone_hpf_switch'));
    await tester.ensureVisible(hpfSwitch);
    await tester.pumpAndSettle();
    await tester.tap(hpfSwitch);
    await tester.pumpAndSettle();
    await tester.drag(
      find.byKey(const ValueKey<String>('tone_mid_gain_slider')),
      const Offset(45, 0),
    );
    await tester.pumpAndSettle();

    expect(find.text('Flat (bypass)'), findsNothing);
    expect(find.text('Combined · 44.1 kHz'), findsOneWidget);

    final activeCanvas = tester.widget<CustomPaint>(
      find.byKey(const ValueKey<String>('biquad_curve_canvas')),
    );
    final activePainter = activeCanvas.painter as BiquadCurvePainter;
    expect(activePainter.settings.hpfEnabled, isTrue);
    expect(activePainter.settings.midGainDb, greaterThan(0.0));
    expect(activePainter.curve.isBypassed, isFalse);
    expect(activePainter.shouldRepaint(bypassPainter), isTrue);

    // Reset / Bypass restores flat curve label.
    final resetBtn =
        find.byKey(const ValueKey<String>('tone_shaping_reset_button'));
    await tester.ensureVisible(resetBtn);
    await tester.pumpAndSettle();
    await tester.tap(resetBtn);
    await tester.pumpAndSettle();
    expect(find.text('Flat (bypass)'), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(seconds: 15)));

  testWidgets('IR Waveform Preview shows populated pedal slot metadata/canvas, empty state on empty slot, and Shaped/Raw toggle on imported WAV', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    File('${driveDir.path}/01 PedalClean.wav')
        .writeAsBytesSync(_makeSonicIrWav(peak: 0.5, length: 1024));
    final importedPath = '${localDir.path}/ImportedCrunch.wav';
    File(importedPath).writeAsBytesSync(_make48kSourceWav(frames: 2048));

    final service = UsbDriveService(
      driveDetectorOverride: () async => <DetectedDrive>[
        DetectedDrive(
          path: driveDir.path,
          label: 'SONICIR',
          looksLikeSonicIr: true,
        ),
      ],
      wavPickerOverride: ({bool allowMultiple = true, String? initialDirectory}) async =>
          <String>[importedPath],
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: service,
        rigBankService: RigBankService(baseDirectoryOverride: banksDir),
        enableDrivePolling: false,
      ),
    );
    await pumpUntilDecoded(tester);

    // Slot 01 ("PedalClean") is auto-selected after drive scan -> shows waveform canvas + metadata, no Shaped/Raw toggle.
    expect(
      find.byKey(const ValueKey<String>('ir_waveform_preview_card')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('ir_waveform_canvas')),
      findsOneWidget,
    );
    expect(find.text('Slot 01 · PedalClean'), findsOneWidget);
    expect(find.text('Pedal WAV'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('ir_waveform_mode_toggle')),
      findsNothing,
    );
    expect(
      find.textContaining('1,024 smp · 23.2 ms · -6.0 dBFS'),
      findsOneWidget,
    );

    // Tap empty Slot 02 -> displays calm empty state.
    await tester.tap(find.byKey(const ValueKey<String>('slot_row_2')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('ir_waveform_empty_state')),
      findsOneWidget,
    );
    expect(find.text('No IR loaded in Slot 02'), findsOneWidget);

    // Import local WAV into Slot 02 -> shows Shaped/Raw toggle and updates live.
    await tester.tap(find.byKey(const ValueKey<String>('batch_import_button')));
    await pumpUntilDecoded(tester);

    // Slot 02 was selected and just got populated -> Shaped preview (1,024 smp, -0.5 dBFS peak norm).
    expect(find.text('Slot 02 · ImportedCrunch'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('ir_waveform_mode_toggle')),
      findsOneWidget,
    );
    expect(
      find.textContaining('Shaped · 1,024 smp · 23.2 ms · -0.5 dBFS'),
      findsOneWidget,
    );

    // Switch to Raw -> displays original 48 kHz 2,048-sample source stats (42.7 ms).
    await tester.tap(find.byKey(const ValueKey<String>('ir_waveform_mode_raw')));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Raw · 2,048 smp · 42.7 ms'),
      findsOneWidget,
    );

    // Switch back to Shaped and enable HPF -> updates badge to Shaped (EQ).
    await tester.tap(
      find.byKey(const ValueKey<String>('ir_waveform_mode_shaped')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('tone_shaping_toggle_button')),
    );
    await tester.pumpAndSettle();
    final hpfSwitch = find.byKey(const ValueKey<String>('tone_hpf_switch'));
    await tester.ensureVisible(hpfSwitch);
    await tester.pumpAndSettle();
    await tester.tap(hpfSwitch);
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Shaped (EQ) · 1,024 smp · 23.2 ms'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(seconds: 20)));

  testWidgets('renders without RenderFlex overflow at narrow phone (390x844) and desktop (1280x800) viewports', (tester) async {
    File('${driveDir.path}/01 MobileCab.wav')
        .writeAsBytesSync(_makeSonicIrWav(peak: 0.7, length: 1024));

    final service = UsbDriveService(
      driveDetectorOverride: () async => <DetectedDrive>[
        DetectedDrive(
          path: driveDir.path,
          label: 'SONICIR',
          looksLikeSonicIr: true,
        ),
      ],
      isAndroidOverride: true,
    );

    // 1. Narrow phone viewport (390x844)
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      BaffleApp(
        driveService: service,
        rigBankService: RigBankService(baseDirectoryOverride: banksDir),
        enableDrivePolling: false,
        isAndroidOverride: true,
      ),
    );
    await pumpUntilDecoded(tester);
    expect(tester.takeException(), isNull);

    // Compact bottom waveform card renders with canvas and collapse toggle.
    expect(
      find.byKey(const ValueKey<String>('ir_waveform_preview_card')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('ir_waveform_canvas')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('ir_waveform_collapse_button')),
      findsOneWidget,
    );

    // Expand Tone Shaping curve + sliders on 390x844 -> zero overflow.
    final toneToggle =
        find.byKey(const ValueKey<String>('tone_shaping_toggle_button'));
    await tester.ensureVisible(toneToggle);
    await tester.tap(toneToggle);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
      find.byKey(const ValueKey<String>('tone_shaping_curve_view')),
      findsOneWidget,
    );

    // Collapse compact waveform strip -> hides canvas, keeps metadata summary, zero overflow.
    await tester.tap(
      find.byKey(const ValueKey<String>('ir_waveform_collapse_button')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('ir_waveform_canvas')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('ir_waveform_metadata')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);

    // 2. Desktop viewport (1280x800) with Tone Shaping expanded -> zero overflow.
    tester.view.physicalSize = const Size(1280, 800);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
      find.byKey(const ValueKey<String>('tone_shaping_curve_view')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('ir_waveform_canvas')),
      findsOneWidget,
    );
  }, timeout: const Timeout(Duration(seconds: 20)));
}
