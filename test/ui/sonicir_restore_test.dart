import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:baffle/dsp/wav_codec.dart';
import 'package:baffle/main.dart';
import 'package:baffle/services/diagnostic_logger.dart';
import 'package:baffle/services/usb_drive_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _makeSonicIrWav(double marker) {
  final samples = Float64List(1024)..[0] = marker;
  return const WavEncoder().encode(samples, sampleRate: 44100);
}

void main() {
  late Directory tempRoot;
  late Directory driveDir;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('baffle_sonicir_restore_ui_');
    driveDir = await Directory('${tempRoot.path}/SONICIR').create();
  });

  tearDown(() async {
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  void setViewport(WidgetTester tester, Size size) {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  Future<void> pumpUntilIdle(WidgetTester tester) async {
    await tester.pump();
    for (int i = 0; i < 60; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
      if (find.byType(LinearProgressIndicator).evaluate().isEmpty) {
        break;
      }
    }
    await tester.pumpAndSettle();
  }

  testWidgets('empty or missing _baffle_backup/ shows graceful message', (tester) async {
    setViewport(tester, const Size(1400, 900));
    File('${driveDir.path}/01 Clean.wav').writeAsBytesSync(_makeSonicIrWav(0.3));

    final service = UsbDriveService(
      driveDetectorOverride: () async => <DetectedDrive>[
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
    await pumpUntilIdle(tester);

    final restoreBtn = find.byKey(const ValueKey<String>('sonicir_restore_button'));
    expect(restoreBtn, findsOneWidget);
    await tester.tap(restoreBtn);
    await pumpUntilIdle(tester);

    expect(find.byKey(const ValueKey<String>('sonicir_restore_picker_dialog')), findsOneWidget);
    expect(find.text('No Backups Found'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('sonicir_restore_empty_close_button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('sonicir_restore_picker_dialog')), findsNothing);
  });

  testWidgets('picker lists newest first, cancel leaves drive untouched, confirm restores byte-for-byte and deletes FILELIST', (tester) async {
    setViewport(tester, const Size(1400, 900));
    final currentSlot1 = _makeSonicIrWav(0.9);
    File('${driveDir.path}/01 NewCab.wav').writeAsBytesSync(currentSlot1);
    File('${driveDir.path}/FILELIST').writeAsBytesSync(ascii.encode('INDEX'));

    final backupRoot = Directory('${driveDir.path}/_baffle_backup')..createSync();
    final olderDir = Directory('${backupRoot.path}/20250601_100000')..createSync();
    final newerDir = Directory('${backupRoot.path}/20261220_183045')..createSync();

    final olderSlot1 = _makeSonicIrWav(0.11);
    final newerSlot1 = _makeSonicIrWav(0.42);
    final newerSlot2 = _makeSonicIrWav(0.67);

    File('${olderDir.path}/01 OlderCab.wav').writeAsBytesSync(olderSlot1);
    File('${newerDir.path}/01 OrigCab.wav').writeAsBytesSync(newerSlot1);
    File('${newerDir.path}/02 CrunchCab.wav').writeAsBytesSync(newerSlot2);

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
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: service,
        logger: logger,
        enableDrivePolling: false,
      ),
    );
    await pumpUntilIdle(tester);
    expect(find.text('NewCab'), findsOneWidget);

    // 1. Open picker -> newest backup listed first.
    await tester.tap(find.byKey(const ValueKey<String>('sonicir_restore_button')));
    await pumpUntilIdle(tester);

    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('sonicir_backup_item_0')),
        matching: find.text('2026-12-20 18:30:45'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('sonicir_backup_item_1')),
        matching: find.text('2025-06-01 10:00:00'),
      ),
      findsOneWidget,
    );

    // Proceed to dry-run confirm dialog.
    await tester.tap(find.byKey(const ValueKey<String>('sonicir_restore_picker_next')));
    await pumpUntilIdle(tester);

    final confirmDialog = find.byKey(const ValueKey<String>('sonicir_restore_confirm_dialog'));
    expect(confirmDialog, findsOneWidget);
    expect(find.descendant(of: confirmDialog, matching: find.text('01 OrigCab.wav')), findsOneWidget);
    expect(find.descendant(of: confirmDialog, matching: find.text('02 CrunchCab.wav')), findsOneWidget);
    expect(find.descendant(of: confirmDialog, matching: find.text('01 NewCab.wav')), findsOneWidget);
    expect(find.descendant(of: confirmDialog, matching: find.textContaining('FILELIST')), findsOneWidget);

    // Cancel path leaves drive completely untouched.
    await tester.tap(find.byKey(const ValueKey<String>('sonicir_restore_confirm_cancel')));
    await tester.pumpAndSettle();
    expect(File('${driveDir.path}/01 NewCab.wav').existsSync(), isTrue);
    expect(File('${driveDir.path}/01 OrigCab.wav').existsSync(), isFalse);
    expect(File('${driveDir.path}/FILELIST').existsSync(), isTrue);

    // 2. Re-open, confirm restore -> writes byte-for-byte, deletes FILELIST, rescans, updates status banner.
    await tester.tap(find.byKey(const ValueKey<String>('sonicir_restore_button')));
    await pumpUntilIdle(tester);
    await tester.tap(find.byKey(const ValueKey<String>('sonicir_restore_picker_next')));
    await pumpUntilIdle(tester);
    await tester.tap(find.byKey(const ValueKey<String>('sonicir_restore_confirm_button')));
    await pumpUntilIdle(tester);

    expect(File('${driveDir.path}/01 NewCab.wav').existsSync(), isFalse);
    expect(File('${driveDir.path}/01 OrigCab.wav').readAsBytesSync(), newerSlot1);
    expect(File('${driveDir.path}/02 CrunchCab.wav').readAsBytesSync(), newerSlot2);
    expect(File('${driveDir.path}/FILELIST').existsSync(), isFalse);

    // _baffle_backup/ remains intact and un-nested.
    final backupEntries = backupRoot.listSync().map((e) => e.path.split('/').last).toSet();
    expect(backupEntries, <String>{'20250601_100000', '20261220_183045'});

    // UI refreshed and status banner updated.
    expect(find.text('OrigCab'), findsOneWidget);
    expect(find.text('CrunchCab'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('status_banner')), findsOneWidget);
    expect(find.textContaining('Restored 2 file(s)'), findsOneWidget);
    expect(find.textContaining('Deleted FILELIST'), findsOneWidget);
  });
}

