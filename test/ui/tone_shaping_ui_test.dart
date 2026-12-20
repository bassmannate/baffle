import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:baffle/dsp/wav_codec.dart';
import 'package:baffle/main.dart';
import 'package:baffle/services/diagnostic_logger.dart';
import 'package:baffle/services/rig_bank_service.dart';
import 'package:baffle/services/usb_drive_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _makeCompositeIrWav() {
  const encoder = WavEncoder();
  final samples = Float64List(2048);
  for (int i = 0; i < samples.length; i++) {
    samples[i] =
        0.4 * math.sin(2.0 * math.pi * 50.0 * i / 44100.0) +
        0.3 * math.sin(2.0 * math.pi * 1000.0 * i / 44100.0) +
        0.3 * math.sin(2.0 * math.pi * 12000.0 * i / 44100.0);
  }
  return encoder.encode(samples, sampleRate: 44100);
}

void main() {
  late Directory tempRoot;
  late Directory driveDir;
  late Directory localDir;
  late Directory banksDir;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('baffle_tone_ui_test_');
    driveDir = await Directory('${tempRoot.path}/SONICIR').create();
    localDir = await Directory('${tempRoot.path}/LOCAL').create();
    banksDir = await Directory('${tempRoot.path}/BANKS').create();
  });

  tearDown(() async {
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  Future<void> pumpUntilIoIdle(WidgetTester tester) async {
    await tester.pump();
    for (int i = 0; i < 60; i++) {
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      await tester.pump();
      if (find.byType(LinearProgressIndicator).evaluate().isEmpty) {
        break;
      }
    }
    await tester.pumpAndSettle();
  }

  testWidgets('collapsible Tone Shaping panel expands, activates badge, adjusts controls, and resets to bypassed', (tester) async {
    tester.view.physicalSize = const Size(1400, 950);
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

    // Panel starts collapsed and bypassed (no active badge).
    expect(find.byKey(const ValueKey<String>('tone_shaping_toggle_button')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('tone_shaping_panel')), findsNothing);
    expect(find.byKey(const ValueKey<String>('tone_shaping_active_badge')), findsNothing);

    // Expand Tone Shaping panel.
    await tester.tap(find.byKey(const ValueKey<String>('tone_shaping_toggle_button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('tone_shaping_panel')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('tone_hpf_switch')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('tone_lpf_switch')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('tone_low_shelf_slider')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('tone_mid_gain_slider')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('tone_mid_freq_slider')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('tone_mid_q_slider')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('tone_high_shelf_slider')), findsOneWidget);

    // Enable HPF -> Active (1) badge appears.
    await tester.tap(find.byKey(const ValueKey<String>('tone_hpf_switch')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('tone_shaping_active_badge')), findsOneWidget);
    expect(find.text('Active (1)'), findsOneWidget);

    // Enable LPF -> Active (2) badge appears.
    await tester.tap(find.byKey(const ValueKey<String>('tone_lpf_switch')));
    await tester.pumpAndSettle();
    expect(find.text('Active (2)'), findsOneWidget);

    // Drag Low Shelf slider to boost -> Active (3) badge appears.
    final lowSlider = find.byKey(const ValueKey<String>('tone_low_shelf_slider'));
    await tester.drag(lowSlider, const Offset(40, 0));
    await tester.pumpAndSettle();
    expect(find.text('Active (3)'), findsOneWidget);

    // Reset / Bypass returns everything to bypassed and hides active badge.
    await tester.tap(find.byKey(const ValueKey<String>('tone_shaping_reset_button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('tone_shaping_active_badge')), findsNothing);
    expect(find.textContaining('Bypassed'), findsOneWidget);

    // Collapse panel again.
    await tester.tap(find.byKey(const ValueKey<String>('tone_shaping_toggle_button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('tone_shaping_panel')), findsNothing);
  }, timeout: const Timeout(Duration(seconds: 15)));

  testWidgets('Tone Shaping UI renders without layout overflow on narrow mobile width', (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final service = UsbDriveService(
      driveDetectorOverride: () async => const <DetectedDrive>[],
      isAndroidOverride: true,
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: service,
        rigBankService: RigBankService(baseDirectoryOverride: banksDir),
        enableDrivePolling: false,
        isAndroidOverride: true,
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // Expand Tone Shaping panel and activate HPF on narrow width.
    final toggleButton = find.byKey(const ValueKey<String>('tone_shaping_toggle_button'));
    await tester.ensureVisible(toggleButton);
    await tester.tap(toggleButton);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    final hpfSwitch = find.byKey(const ValueKey<String>('tone_hpf_switch'));
    await tester.ensureVisible(hpfSwitch);
    await tester.tap(hpfSwitch);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    expect(find.byKey(const ValueKey<String>('tone_shaping_panel')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('tone_shaping_active_badge')), findsOneWidget);
  }, timeout: const Timeout(Duration(seconds: 15)));

  testWidgets('active Tone Shaping displays in Sync Preview and applies on sync to drive', (tester) async {
    tester.view.physicalSize = const Size(1400, 950);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final wavPath = '${localDir.path}/CompositeCab.wav';
    File(wavPath).writeAsBytesSync(_makeCompositeIrWav());

    final logger = DiagnosticLogger(capacity: 100);
    final service = UsbDriveService(
      logger: logger,
      driveDetectorOverride: () async => <DetectedDrive>[
        DetectedDrive(
          path: driveDir.path,
          label: 'SONICIR',
          looksLikeSonicIr: true,
        ),
      ],
      wavPickerOverride: ({bool allowMultiple = true, String? initialDirectory}) async =>
          <String>[wavPath],
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: service,
        rigBankService: RigBankService(
          baseDirectoryOverride: banksDir,
          logger: logger,
        ),
        logger: logger,
        enableDrivePolling: false,
      ),
    );
    await pumpUntilIoIdle(tester);

    // Import WAV into Slot 01
    await tester.tap(find.byKey(const ValueKey<String>('batch_import_button')));
    await tester.pumpAndSettle();
    expect(find.text('CompositeCab'), findsOneWidget);

    // Expand Tone Shaping and enable HPF + LPF
    await tester.tap(find.byKey(const ValueKey<String>('tone_shaping_toggle_button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('tone_hpf_switch')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey<String>('tone_lpf_switch')));
    await tester.pumpAndSettle();

    // Open Sync Preview and verify active Tone Shaping summary is displayed
    await tester.tap(find.byKey(const ValueKey<String>('sync_to_pedal_button')));
    await pumpUntilIoIdle(tester);
    final previewDialog = find.byKey(const ValueKey<String>('sync_preview_dialog'));
    expect(previewDialog, findsOneWidget);
    expect(
      find.descendant(of: previewDialog, matching: find.text('Tone Shaping')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: previewDialog,
        matching: find.textContaining('HPF=80Hz, LPF=8000Hz'),
      ),
      findsOneWidget,
    );

    // Confirm Sync
    await tester.tap(find.byKey(const ValueKey<String>('sync_preview_confirm_button')));
    await pumpUntilIoIdle(tester);

    final syncedFile = File('${driveDir.path}/01 CompositeCab.wav');
    expect(syncedFile.existsSync(), isTrue);
    expect(syncedFile.lengthSync(), 3116);

    // Confirm DiagnosticLogger recorded tone-shaping conversion details.
    expect(
      logger.entries.any(
        (e) =>
            e.category == LogCategory.dsp &&
            e.message.contains('tone(HPF=80Hz, LPF=8000Hz)'),
      ),
      isTrue,
    );
  }, timeout: const Timeout(Duration(seconds: 20)));
}

