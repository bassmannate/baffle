import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:baffle/dsp/wav_codec.dart';
import 'package:baffle/main.dart';
import 'package:baffle/services/diagnostic_logger.dart';
import 'package:baffle/services/file_drop_service.dart';
import 'package:baffle/services/usb_drive_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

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

Future<void> _emitDropOnChannel(
  WidgetTester tester,
  String channelName,
  List<String> paths,
) async {
  final ByteData encoded = const StandardMethodCodec().encodeMethodCall(
    MethodCall(FileDropService.dropMethodName, paths),
  );
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(channelName, encoded, (_) {});
  await tester.pump();
}

void main() {
  late Directory tempRoot;
  late Directory driveDir;
  late Directory localDir;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('baffle_drop_ui_test_');
    driveDir = await Directory('${tempRoot.path}/SONICIR').create();
    localDir = await Directory('${tempRoot.path}/DROPPED_IRS').create();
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

  testWidgets('dropping a single WAV loads it into the first open slot and renders desktop drop hint', (tester) async {
    configureDesktopViewport(tester);

    // Pre-populate Slot 01 on the pedal so Slot 02 is the first open slot.
    File('${driveDir.path}/01 ExistingClean.wav')
        .writeAsBytesSync(_makeValidSonicIrBytes(marker: 0.3));

    final droppedWav = '${localDir.path}/09 MesaRectifier.wav';
    File(droppedWav).writeAsBytesSync(_make48kStereoWavBytes());

    const dropChannelName = 'baffle/test_drop_single';
    final dropService = FileDropService(
      channel: const MethodChannel(dropChannelName),
      platformOverride: FileDropPlatform.linux,
    );
    addTearDown(dropService.dispose);

    final driveService = UsbDriveService(
      driveDetectorOverride: () async => <DetectedDrive>[
        DetectedDrive(
          path: driveDir.path,
          label: 'SONICIR',
          looksLikeSonicIr: true,
        ),
      ],
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: driveService,
        fileDropService: dropService,
        directoryCheckOverride: (path) async => false,
        enableDrivePolling: false,
      ),
    );
    await pumpUntilIoIdle(tester);

    expect(
      find.byKey(const ValueKey<String>('desktop_drop_hint')),
      findsOneWidget,
    );
    expect(
      find.text('Tip: Drop .wav files or folders anywhere on this window'),
      findsOneWidget,
    );
    expect(find.text('ExistingClean'), findsOneWidget);

    await _emitDropOnChannel(tester, dropChannelName, <String>[droppedWav]);
    await pumpUntilIoIdle(tester);

    final slot2Row = find.byKey(const ValueKey<String>('slot_row_2'));
    expect(
      find.descendant(of: slot2Row, matching: find.text('MesaRectifier')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: slot2Row, matching: find.text('Ready')),
      findsOneWidget,
    );
  }, timeout: const Timeout(Duration(seconds: 15)));

  testWidgets('dropping multiple WAVs fills consecutive open slots and prompts when all 11 slots are full', (tester) async {
    configureDesktopViewport(tester);

    const dropChannelName = 'baffle/test_drop_multi';
    final dropService = FileDropService(
      channel: const MethodChannel(dropChannelName),
      platformOverride: FileDropPlatform.windows,
    );
    addTearDown(dropService.dispose);

    final driveService = UsbDriveService(
      driveDetectorOverride: () async => const <DetectedDrive>[],
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: driveService,
        fileDropService: dropService,
        directoryCheckOverride: (path) async => false,
        enableDrivePolling: false,
      ),
    );
    await tester.pumpAndSettle();

    // Drop 3 WAVs onto empty workspace -> fills Slots 01, 02, 03 consecutively.
    await _emitDropOnChannel(tester, dropChannelName, <String>[
      '/virtual/FirstCab.wav',
      '/virtual/SecondCab.WAV',
      '/virtual/ThirdCab.wav',
    ]);
    await tester.pumpAndSettle();

    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('slot_row_1')),
        matching: find.text('FirstCab'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('slot_row_2')),
        matching: find.text('SecondCab'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('slot_row_3')),
        matching: find.text('ThirdCab'),
      ),
      findsOneWidget,
    );

    // Fill remaining 8 slots (04..11).
    await _emitDropOnChannel(
      tester,
      dropChannelName,
      List<String>.generate(8, (i) => '/virtual/ExtraCab_${i + 4}.wav'),
    );
    await tester.pumpAndSettle();

    // Now all 11 slots are full; dropping another WAV opens slots_full_dialog.
    await _emitDropOnChannel(tester, dropChannelName, <String>[
      '/virtual/ReplacementSlotOne.wav',
    ]);
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('slots_full_dialog')),
      findsOneWidget,
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('slots_full_replace_button')),
    );
    await tester.pumpAndSettle();

    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('slot_row_1')),
        matching: find.text('ReplacementSlotOne'),
      ),
      findsOneWidget,
    );
  }, timeout: const Timeout(Duration(seconds: 15)));

  testWidgets('dropping a directory expands sorted .wav files via existing folder import flow', (tester) async {
    configureDesktopViewport(tester);

    // Seed Slot 01 on drive so dropping a folder triggers the existing
    // Fill Empty / Replace All confirmation dialog.
    File('${driveDir.path}/01 PedalClean.wav')
        .writeAsBytesSync(_makeValidSonicIrBytes());

    File('${localDir.path}/zeta_lead.wav')
        .writeAsBytesSync(_make48kStereoWavBytes());
    File('${localDir.path}/Alpha_Crunch.WAV')
        .writeAsBytesSync(_make48kStereoWavBytes());
    File('${localDir.path}/readme.txt').writeAsStringSync('pack info');

    const dropChannelName = 'baffle/test_drop_folder';
    final dropService = FileDropService(
      channel: const MethodChannel(dropChannelName),
      platformOverride: FileDropPlatform.linux,
    );
    addTearDown(dropService.dispose);

    final driveService = UsbDriveService(
      driveDetectorOverride: () async => <DetectedDrive>[
        DetectedDrive(
          path: driveDir.path,
          label: 'SONICIR',
          looksLikeSonicIr: true,
        ),
      ],
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: driveService,
        fileDropService: dropService,
        directoryCheckOverride: (path) async => path == localDir.path,
        enableDrivePolling: false,
      ),
    );
    await pumpUntilIoIdle(tester);

    await _emitDropOnChannel(tester, dropChannelName, <String>[localDir.path]);
    await pumpUntilIoIdle(tester);

    expect(
      find.byKey(const ValueKey<String>('import_folder_dialog')),
      findsOneWidget,
    );
    expect(find.textContaining('Found 2 WAV file(s)'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('import_folder_fill_empty_button')),
    );
    await tester.pumpAndSettle();

    // Slot 01 kept; sorted Alpha_Crunch -> Slot 02 and zeta_lead -> Slot 03.
    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('slot_row_1')),
        matching: find.text('PedalClean'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('slot_row_2')),
        matching: find.text('Alpha_Crunch'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('slot_row_3')),
        matching: find.text('zeta_lead'),
      ),
      findsOneWidget,
    );
  }, timeout: const Timeout(Duration(seconds: 15)));

  testWidgets('mixed .wav and non-.wav drop imports WAVs and surfaces ignored-file feedback', (tester) async {
    configureDesktopViewport(tester);

    const dropChannelName = 'baffle/test_drop_mixed';
    final logger = DiagnosticLogger(capacity: 50);
    final dropService = FileDropService(
      channel: const MethodChannel(dropChannelName),
      platformOverride: FileDropPlatform.linux,
      logger: logger,
    );
    addTearDown(dropService.dispose);

    final driveService = UsbDriveService(
      logger: logger,
      driveDetectorOverride: () async => const <DetectedDrive>[],
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: driveService,
        fileDropService: dropService,
        directoryCheckOverride: (path) async => false,
        logger: logger,
        enableDrivePolling: false,
      ),
    );
    await tester.pumpAndSettle();

    await _emitDropOnChannel(tester, dropChannelName, <String>[
      '/virtual/notes.txt',
      '/virtual/03 VintageGreenback.wav',
      '/virtual/cover_art.png',
      '/virtual/05 ModernV30.WAV',
    ]);
    await tester.pumpAndSettle();

    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('slot_row_1')),
        matching: find.text('VintageGreenback'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('slot_row_2')),
        matching: find.text('ModernV30'),
      ),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('drop_ignored_files_snackbar')),
      findsOneWidget,
    );
    expect(
      find.text('Imported 2 WAV file(s); skipped 2 non-WAV item(s).'),
      findsOneWidget,
    );
  }, timeout: const Timeout(Duration(seconds: 15)));

  testWidgets('dropping while a modal dialog is open does not mutate slots underneath and shows snackbar', (tester) async {
    configureDesktopViewport(tester);

    const dropChannelName = 'baffle/test_drop_modal_guard';
    final logger = DiagnosticLogger(capacity: 50);
    final dropService = FileDropService(
      channel: const MethodChannel(dropChannelName),
      platformOverride: FileDropPlatform.linux,
      logger: logger,
    );
    addTearDown(dropService.dispose);

    final driveService = UsbDriveService(
      logger: logger,
      driveDetectorOverride: () async => const <DetectedDrive>[],
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: driveService,
        fileDropService: dropService,
        directoryCheckOverride: (path) async => false,
        logger: logger,
        enableDrivePolling: false,
      ),
    );
    await tester.pumpAndSettle();

    // Open About & Diagnostics modal dialog.
    await tester.tap(
      find.byKey(const ValueKey<String>('about_diagnostics_button')),
    );
    await tester.pumpAndSettle();

    // Simulate a file drop while the dialog covers SlotManagerScreen.
    await _emitDropOnChannel(tester, dropChannelName, <String>[
      '/virtual/ShouldNotImport.wav',
    ]);
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('drop_modal_blocked_snackbar')),
      findsOneWidget,
    );
    expect(
      find.text('Close the open dialog before dropping WAV files or folders.'),
      findsOneWidget,
    );

    // Close the modal dialog and verify Slot 01 is still completely empty.
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();

    expect(find.text('ShouldNotImport'), findsNothing);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('slot_row_1')),
        matching: find.text('Empty'),
      ),
      findsOneWidget,
    );
  }, timeout: const Timeout(Duration(seconds: 15)));

  testWidgets('unmounting SlotManagerScreen detaches FileDropService subscription cleanly', (tester) async {
    configureDesktopViewport(tester);

    const dropChannelName = 'baffle/test_drop_unmount';
    final dropService = FileDropService(
      channel: const MethodChannel(dropChannelName),
      platformOverride: FileDropPlatform.linux,
    );
    addTearDown(dropService.dispose);

    final driveService = UsbDriveService(
      driveDetectorOverride: () async => const <DetectedDrive>[],
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: driveService,
        fileDropService: dropService,
        directoryCheckOverride: (path) async => false,
        enableDrivePolling: false,
      ),
    );
    await tester.pumpAndSettle();
    expect(dropService.isAttached, isTrue);

    // Replace widget tree to trigger SlotManagerScreen.dispose().
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();

    expect(dropService.isAttached, isFalse);
  }, timeout: const Timeout(Duration(seconds: 15)));
}

