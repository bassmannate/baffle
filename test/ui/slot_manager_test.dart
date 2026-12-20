import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:baffle/dsp/wav_codec.dart';
import 'package:baffle/main.dart';
import 'package:baffle/services/diagnostic_logger.dart';
import 'package:baffle/services/saf_bridge.dart';
import 'package:baffle/services/usb_drive_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../services/saf_bridge_sync_test.dart';

Uint8List _makeValidSonicIrBytes({double marker = 0.4}) {
  const encoder = WavEncoder();
  final samples = Float64List(1024);
  samples[0] = marker;
  return encoder.encode(samples, sampleRate: 44100);
}

Uint8List _make48kStereoWavBytes() {
  const sampleRate = 48000;
  const frames = 2048;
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
    final s = 0.5 * math.sin(2.0 * math.pi * 500.0 * i / sampleRate);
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

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('baffle_ui_test_');
    driveDir = await Directory('${tempRoot.path}/SONICIR').create();
    localDir = await Directory('${tempRoot.path}/LOCAL').create();
  });

  tearDown(() async {
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  void configureDesktopViewport(WidgetTester tester) {
    tester.view.physicalSize = const Size(1400, 950);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  Future<void> pumpUntilIoIdle(WidgetTester tester) async {
    await tester.pump();
    for (int i = 0; i < 80; i++) {
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      });
      await tester.pump();
      if (find.byType(LinearProgressIndicator).evaluate().isEmpty) {
        break;
      }
    }
    await tester.pumpAndSettle();
  }

  testWidgets('renders SonicIR header, disabled M-Vave Coming Soon option, DSP controls, and 11 slots', (tester) async {
    configureDesktopViewport(tester);

    final service = UsbDriveService(
      driveDetectorOverride: () async => const <DetectedDrive>[],
    );

    await tester.pumpWidget(
      BaffleApp(driveService: service, enableDrivePolling: false),
    );
    await tester.pumpAndSettle();

    expect(find.text('Baffle'), findsOneWidget);
    expect(find.text('Sonicake SonicIR'), findsOneWidget);
    expect(find.text('Add WAVs...'), findsOneWidget);
    expect(find.text('Import Folder...'), findsOneWidget);
    expect(find.text('Browse Folder...'), findsOneWidget);
    expect(find.text('Sync to Pedal'), findsOneWidget);

    // Verify all 11 dial slot badges are rendered (scrolling down for lower slots)
    final scrollable = find.byType(Scrollable).last;
    for (int i = 1; i <= 11; i++) {
      final label = i.toString().padLeft(2, '0');
      await tester.scrollUntilVisible(
        find.text(label),
        120,
        scrollable: scrollable,
      );
      expect(find.text(label), findsOneWidget);
    }

    // Open device profile dropdown and confirm M-Vave IR Box has unverified placeholder badge
    await tester.tap(find.byKey(const ValueKey<String>('device_profile_dropdown')));
    await tester.pumpAndSettle();
    expect(find.text('M-Vave IR Box'), findsOneWidget);
    expect(
      find.text('Placeholder — pending hardware verification'),
      findsOneWidget,
    );
  }, timeout: const Timeout(Duration(seconds: 15)));

  testWidgets('scans drive with corrupt 0B and extra WAVs, reorders slots, renames, batch imports, and syncs', (tester) async {
    configureDesktopViewport(tester);

    File('${driveDir.path}/01 CleanCab.wav')
        .writeAsBytesSync(_makeValidSonicIrBytes(marker: 0.25));
    File('${driveDir.path}/02 CrunchCab.wav')
        .writeAsBytesSync(_makeValidSonicIrBytes(marker: 0.65));
    File('${driveDir.path}/03 Broken.wav').writeAsBytesSync(<int>[]);
    File('${driveDir.path}/StrayFile.wav')
        .writeAsBytesSync(_makeValidSonicIrBytes());
    File('${driveDir.path}/FILELIST').writeAsStringSync('CACHE');

    final importedWavPath = '${localDir.path}/08 NewMetal.wav';
    File(importedWavPath).writeAsBytesSync(_make48kStereoWavBytes());

    final service = UsbDriveService(
      nowProvider: () => DateTime(2026, 12, 13, 15, 0, 0),
      driveDetectorOverride: () async => <DetectedDrive>[
        DetectedDrive(
          path: driveDir.path,
          label: 'SONICIR',
          looksLikeSonicIr: true,
        ),
      ],
      wavPickerOverride: ({bool allowMultiple = true, String? initialDirectory}) async =>
          <String>[importedWavPath],
    );

    await tester.pumpWidget(
      BaffleApp(driveService: service, enableDrivePolling: false),
    );
    // Startup automatically selects the detected SonicIR drive and scans it
    await pumpUntilIoIdle(tester);

    expect(find.byKey(const ValueKey<String>('drive_warning_banner')), findsOneWidget);
    expect(find.text('CleanCab'), findsOneWidget);
    expect(find.text('CrunchCab'), findsOneWidget);
    expect(find.text('On Pedal'), findsNWidgets(2));
    expect(find.text('Corrupt 0B'), findsOneWidget);

    // Reorder slot 2 ("CrunchCab") above slot 1 ("CleanCab") via drag handle
    final dragHandle2 = find.byKey(const ValueKey<String>('drag_handle_2'));
    final slot1Row = find.byKey(const ValueKey<String>('slot_row_1'));
    final startLocation = tester.getCenter(dragHandle2);
    final endLocation = tester.getCenter(slot1Row) - const Offset(0, 20);
    await tester.timedDragFrom(
      startLocation,
      endLocation - startLocation,
      const Duration(milliseconds: 300),
    );
    await tester.pumpAndSettle();

    // Both swapped pedal slots should now show Renamed status
    expect(find.text('Renamed'), findsNWidgets(2));

    // Inline rename slot 1 ("CrunchCab" -> "Crunch*:/V30")
    await tester.tap(find.byKey(const ValueKey<String>('rename_slot_1')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey<String>('rename_dialog_textfield')),
      'Crunch*:/V30',
    );
    await tester.pump();
    expect(find.text('Output filename: 01 CrunchV30.wav'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('rename_dialog_save')));
    await tester.pumpAndSettle();
    expect(find.text('CrunchV30'), findsOneWidget);

    // Switch DSP normalization mode to RMS and toggle cosine fade
    await tester.tap(find.text('RMS'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('rms_level_slider')), findsOneWidget);

    // Batch import WAV into next empty slot (slot 4, since slot 3 is corrupt)
    await tester.tap(find.byKey(const ValueKey<String>('batch_import_button')));
    await tester.pumpAndSettle();
    expect(find.text('NewMetal'), findsOneWidget);
    expect(find.text('Ready'), findsOneWidget);

    // Sync to Pedal opens pre-sync preview dialog first; confirm to execute sync
    await tester.tap(find.byKey(const ValueKey<String>('sync_to_pedal_button')));
    await pumpUntilIoIdle(tester);

    expect(
      find.byKey(const ValueKey<String>('sync_preview_dialog')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('sync_preview_confirm_button')),
    );
    await pumpUntilIoIdle(tester);

    // Post-sync confirmation dialog checks
    final dialog = find.byKey(const ValueKey<String>('post_sync_dialog'));
    expect(dialog, findsOneWidget);
    expect(
      find.descendant(of: dialog, matching: find.text('SonicIR Sync Complete')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: dialog,
        matching: find.textContaining('3 (1 converted, 2 renamed)'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: dialog,
        matching: find.textContaining('2 archived to _baffle_backup/'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: dialog,
        matching: find.textContaining('Deleted FILELIST'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: dialog,
        matching: find.textContaining('Safely eject / unmount'),
      ),
      findsOneWidget,
    );

    // Dismiss dialog
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();

    // Verify filesystem outcome
    expect(File('${driveDir.path}/01 CrunchV30.wav').existsSync(), isTrue);
    expect(File('${driveDir.path}/02 CleanCab.wav').existsSync(), isTrue);
    expect(File('${driveDir.path}/04 NewMetal.wav').lengthSync(), 3116);
    expect(File('${driveDir.path}/FILELIST').existsSync(), isFalse);
    expect(
      File('${driveDir.path}/_baffle_backup/20261213_150000/StrayFile.wav')
          .existsSync(),
      isTrue,
    );
    expect(
      File('${driveDir.path}/_baffle_backup/20261213_150000/03 Broken.wav')
          .existsSync(),
      isTrue,
    );
  }, timeout: const Timeout(Duration(seconds: 20)));

  testWidgets('auto-selects prioritized SonicIR drive and populates slots on startup without extra clicks', (tester) async {
    configureDesktopViewport(tester);

    final genericDir = Directory('${tempRoot.path}/AAA_USB')..createSync();
    File('${driveDir.path}/01 StartupClean.wav')
        .writeAsBytesSync(_makeValidSonicIrBytes(marker: 0.35));

    final service = UsbDriveService(
      driveDetectorOverride: () async => <DetectedDrive>[
        DetectedDrive(
          path: genericDir.path,
          label: 'AAA_USB',
          looksLikeSonicIr: false,
        ),
        DetectedDrive(
          path: driveDir.path,
          label: 'SONICIR',
          looksLikeSonicIr: true,
        ),
      ],
    );

    await tester.pumpWidget(
      BaffleApp(driveService: service, enableDrivePolling: false),
    );
    await pumpUntilIoIdle(tester);

    // SonicIR drive should be prioritized over AAA_USB, auto-selected, and scanned
    final pathField = tester.widget<TextField>(
      find.byKey(const ValueKey<String>('drive_path_textfield')),
    );
    expect(pathField.controller?.text, driveDir.path);
    expect(find.text('StartupClean'), findsOneWidget);
    expect(find.text('On Pedal'), findsOneWidget);
  }, timeout: const Timeout(Duration(seconds: 15)));

  testWidgets('hotplug polling auto-selects newly mounted drive and clears selection when ejected', (tester) async {
    configureDesktopViewport(tester);

    File('${driveDir.path}/01 HotplugCab.wav')
        .writeAsBytesSync(_makeValidSonicIrBytes(marker: 0.5));

    var connectedDrives = <DetectedDrive>[];
    final service = UsbDriveService(
      driveDetectorOverride: () async => List<DetectedDrive>.from(connectedDrives),
    );

    await tester.pumpWidget(
      BaffleApp(driveService: service, enableDrivePolling: true),
    );
    await tester.pumpAndSettle();

    expect(find.text('HotplugCab'), findsNothing);

    // Simulate plugging in the SonicIR USB drive
    connectedDrives = <DetectedDrive>[
      DetectedDrive(
        path: driveDir.path,
        label: 'SONICIR',
        looksLikeSonicIr: true,
      ),
    ];
    await tester.pump(const Duration(seconds: 2));
    await pumpUntilIoIdle(tester);

    expect(find.text('HotplugCab'), findsOneWidget);
    expect(find.text('On Pedal'), findsOneWidget);

    // Simulate ejecting / disconnecting the active USB drive
    connectedDrives = <DetectedDrive>[];
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();

    final pathField = tester.widget<TextField>(
      find.byKey(const ValueKey<String>('drive_path_textfield')),
    );
    expect(pathField.controller?.text, isEmpty);
    expect(find.text('HotplugCab'), findsNothing);
    expect(find.byKey(const ValueKey<String>('status_banner')), findsOneWidget);
    expect(find.textContaining('USB drive disconnected'), findsOneWidget);
  }, timeout: const Timeout(Duration(seconds: 15)));

  testWidgets('renders Android SAF drive selection UI when isAndroidOverride is true and handles pair, audio import, and disconnect', (tester) async {
    configureDesktopViewport(tester);

    const safUri =
        'content://com.android.externalstorage.documents/tree/SONIC-OTG%3A';
    final importedLocalPath = '${localDir.path}/06 AndroidCab.wav';
    File(importedLocalPath).writeAsBytesSync(_make48kStereoWavBytes());

    final fakeSaf = FakeSafBridge(
      savedTree: null,
      nextPickResult: const SafTreeInfo(
        uri: safUri,
        displayName: 'SONICIR_OTG',
        connected: true,
      ),
      nextPickedAudioPaths: <String>[importedLocalPath],
    )..seedFile('01 PedalClean.wav', _makeValidSonicIrBytes(marker: 0.45));

    final logger = DiagnosticLogger();
    final service = UsbDriveService(
      logger: logger,
      safBridge: fakeSaf,
      isAndroidOverride: true,
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: service,
        logger: logger,
        enableDrivePolling: false,
        isAndroidOverride: true,
      ),
    );
    await pumpUntilIoIdle(tester);

    // Compact Android SAF control bar is shown with pairing button, while
    // desktop-only picker controls remain hidden on Android
    expect(
      find.byKey(const ValueKey<String>('android_saf_control_bar')),
      findsOneWidget,
    );
    expect(find.text('Select SonicIR USB Drive (SAF)'), findsOneWidget);
    expect(find.text('Batch Import WAVs'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('browse_folder_button')), findsNothing);
    expect(find.byKey(const ValueKey<String>('import_folder_button')), findsNothing);

    // Tap Select SonicIR USB Drive (SAF) -> pairs, scans, and shows status + Change/Disconnect buttons
    await tester.tap(find.byKey(const ValueKey<String>('saf_select_drive_button')));
    await pumpUntilIoIdle(tester);

    expect(fakeSaf.pickTreeCalls, 1);
    expect(find.text('SONICIR_OTG'), findsOneWidget);
    expect(find.text('Connected'), findsOneWidget);
    expect(find.text('Change Drive'), findsOneWidget);
    expect(find.text('Disconnect SAF'), findsOneWidget);
    expect(find.text('PedalClean'), findsOneWidget);
    expect(find.text('On Pedal'), findsOneWidget);

    // Batch import WAVs on Android invokes SafBridge.pickAudioWavFiles()
    await tester.tap(find.byKey(const ValueKey<String>('batch_import_button')));
    await pumpUntilIoIdle(tester);

    expect(fakeSaf.pickAudioCalls, 1);
    expect(find.text('AndroidCab'), findsOneWidget);
    expect(find.text('Ready'), findsOneWidget);

    // Disconnect SAF releases permission and returns to unpaired control bar
    await tester.tap(find.byKey(const ValueKey<String>('saf_disconnect_button')));
    await pumpUntilIoIdle(tester);

    expect(fakeSaf.clearTreeCalls, 1);
    expect(find.text('Select SonicIR USB Drive (SAF)'), findsOneWidget);
    expect(find.text('PedalClean'), findsNothing);
  }, timeout: const Timeout(Duration(seconds: 15)));

  testWidgets('hides Android SAF control bar on desktop when isAndroidOverride is false', (tester) async {
    configureDesktopViewport(tester);

    final service = UsbDriveService(
      driveDetectorOverride: () async => const <DetectedDrive>[],
      isAndroidOverride: false,
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: service,
        enableDrivePolling: false,
        isAndroidOverride: false,
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('android_saf_control_bar')),
      findsNothing,
    );
  }, timeout: const Timeout(Duration(seconds: 15)));
}

