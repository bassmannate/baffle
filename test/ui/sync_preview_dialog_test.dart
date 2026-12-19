import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:baffle/dsp/wav_codec.dart';
import 'package:baffle/main.dart';
import 'package:baffle/models/device_profile.dart';
import 'package:baffle/models/ir_slot.dart';
import 'package:baffle/services/desktop_picker_service.dart';
import 'package:baffle/services/saf_bridge.dart';
import 'package:baffle/services/usb_drive_service.dart';
import 'package:baffle/ui/sync_preview_dialog.dart';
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

  group('SyncPreviewDialog widget', () {
    const samplePlan = SyncPreviewPlan(
      drivePath: '/media/tester/SONICIR',
      driveDisplayLabel: 'SONICIR',
      profile: DeviceProfile.sonicakeSonicIr,
      slotsToWrite: <SyncPreviewSlotWrite>[
        SyncPreviewSlotWrite(
          slotNumber: 1,
          targetFileName: '01 MesaV30.wav',
          targetByteSize: 3116,
          sampleLength: 1024,
          kind: SyncWriteKind.convertAndWrite,
          sourceFileName: 'MesaV30.wav',
        ),
        SyncPreviewSlotWrite(
          slotNumber: 2,
          targetFileName: '02 CleanTwin.wav',
          targetByteSize: 3116,
          sampleLength: 1024,
          kind: SyncWriteKind.renameOrReorder,
          previousFileName: '01 CleanTwin.wav',
        ),
      ],
      slotsToClear: <SyncPreviewSlotClear>[
        SyncPreviewSlotClear(
          slotNumber: 3,
          existingFileName: '03 Broken.wav',
          isCorrupt: true,
          willArchiveToBackup: true,
        ),
      ],
      filesToBackup: <String>[
        '03 Broken.wav',
        'StrayUnprefixed.wav',
      ],
      indexFilesToDelete: <String>['FILELIST'],
      unchangedSlotCount: 1,
    );

    testWidgets('displays slot write/clear counts, target specs, backup list, and FILELIST removal notice', (tester) async {
      configureDesktopViewport(tester);

      bool? dialogResult;

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () async {
                    dialogResult = await showDialog<bool>(
                      context: context,
                      builder: (_) => const SyncPreviewDialog(plan: samplePlan),
                    );
                  },
                  child: const Text('Open Preview'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open Preview'));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('sync_preview_dialog')),
        findsOneWidget,
      );
      expect(find.text('Confirm Sync to Pedal'), findsOneWidget);
      expect(find.textContaining('SONICIR (/media/tester/SONICIR)'), findsOneWidget);
      expect(
        find.text(
          'Sonicake SonicIR (44100 Hz / 24-bit Mono / 1024 samples · 3,116 B)',
        ),
        findsOneWidget,
      );
      expect(find.text('2 to write'), findsOneWidget);
      expect(find.text('1 to clear'), findsOneWidget);
      expect(find.text('2 to backup'), findsOneWidget);
      expect(find.text('Slots to Write (2)'), findsOneWidget);
      expect(find.text('01 MesaV30.wav'), findsOneWidget);
      expect(find.textContaining('3,116 B · 1024 samples'), findsNWidgets(2));
      expect(find.text('02 CleanTwin.wav'), findsOneWidget);
      expect(find.text('Slots to Remove / Clear (1)'), findsOneWidget);
      expect(find.text('Archive to _baffle_backup/ (2)'), findsOneWidget);
      expect(find.text('StrayUnprefixed.wav'), findsOneWidget);
      expect(find.textContaining('Will delete FILELIST'), findsOneWidget);

      // Cancel returns false
      await tester.tap(
        find.byKey(const ValueKey<String>('sync_preview_cancel_button')),
      );
      await tester.pumpAndSettle();
      expect(dialogResult, isFalse);

      // Re-open and Confirm Sync returns true
      await tester.tap(find.text('Open Preview'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('sync_preview_confirm_button')),
      );
      await tester.pumpAndSettle();
      expect(dialogResult, isTrue);
    });
  });

  group('SlotManagerScreen Pre-Sync Preview & Desktop Import UX', () {
    late Directory tempRoot;
    late Directory driveDir;
    late Directory localDir;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('baffle_preview_test_');
      driveDir = await Directory('${tempRoot.path}/SONICIR').create();
      localDir = await Directory('${tempRoot.path}/IR_PACK').create();
    });

    tearDown(() async {
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    testWidgets('Cancel in pre-sync preview prevents sync; Confirm Sync proceeds and writes drive', (tester) async {
      configureDesktopViewport(tester);

      File('${driveDir.path}/01 Existing.wav')
          .writeAsBytesSync(_makeValidSonicIrBytes(marker: 0.3));
      File('${driveDir.path}/Stray.wav')
          .writeAsBytesSync(_makeValidSonicIrBytes(marker: 0.2));
      File('${driveDir.path}/FILELIST').writeAsStringSync('CACHE');

      final newWav = '${localDir.path}/07 NewCab.wav';
      File(newWav).writeAsBytesSync(_make48kStereoWavBytes());

      final service = UsbDriveService(
        nowProvider: () => DateTime(2026, 12, 18, 10, 0, 0),
        driveDetectorOverride: () async => <DetectedDrive>[
          DetectedDrive(
            path: driveDir.path,
            label: 'SONICIR',
            looksLikeSonicIr: true,
          ),
        ],
        wavPickerOverride: ({
          bool allowMultiple = true,
          String? initialDirectory,
        }) async =>
            <String>[newWav],
      );

      await tester.pumpWidget(
        BaffleApp(driveService: service, enableDrivePolling: false),
      );
      await pumpUntilIoIdle(tester);

      // Add a new WAV into slot 2
      await tester.tap(find.byKey(const ValueKey<String>('batch_import_button')));
      await tester.pumpAndSettle();
      expect(find.text('NewCab'), findsOneWidget);

      // Tap Sync to Pedal -> opens pre-sync preview dialog
      await tester.tap(find.byKey(const ValueKey<String>('sync_to_pedal_button')));
      await pumpUntilIoIdle(tester);

      expect(
        find.byKey(const ValueKey<String>('sync_preview_dialog')),
        findsOneWidget,
      );
      expect(find.text('02 NewCab.wav'), findsOneWidget);
      expect(find.text('Stray.wav'), findsOneWidget);
      expect(find.textContaining('Will delete FILELIST'), findsOneWidget);

      // Cancel prevents any drive mutation
      await tester.tap(
        find.byKey(const ValueKey<String>('sync_preview_cancel_button')),
      );
      await tester.pumpAndSettle();

      expect(File('${driveDir.path}/02 NewCab.wav').existsSync(), isFalse);
      expect(File('${driveDir.path}/FILELIST').existsSync(), isTrue);
      expect(File('${driveDir.path}/Stray.wav').existsSync(), isTrue);
      expect(Directory('${driveDir.path}/_baffle_backup').existsSync(), isFalse);

      // Tap Sync to Pedal again and Confirm Sync -> executes sync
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

      expect(
        find.byKey(const ValueKey<String>('post_sync_dialog')),
        findsOneWidget,
      );
      expect(File('${driveDir.path}/02 NewCab.wav').lengthSync(), 3116);
      expect(File('${driveDir.path}/FILELIST').existsSync(), isFalse);
      expect(
        File('${driveDir.path}/_baffle_backup/20261218_100000/Stray.wav')
            .existsSync(),
        isTrue,
      );
    }, timeout: const Timeout(Duration(seconds: 20)));

    testWidgets('shows concise "Nothing to sync" message without blocking dialog when there are no changes', (tester) async {
      configureDesktopViewport(tester);

      File('${driveDir.path}/01 CleanCab.wav')
          .writeAsBytesSync(_makeValidSonicIrBytes(marker: 0.4));
      File('${driveDir.path}/FILELIST').writeAsStringSync('CACHE');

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
      await pumpUntilIoIdle(tester);

      await tester.tap(find.byKey(const ValueKey<String>('sync_to_pedal_button')));
      await pumpUntilIoIdle(tester);

      expect(
        find.byKey(const ValueKey<String>('sync_preview_dialog')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('post_sync_dialog')),
        findsNothing,
      );
      expect(find.textContaining('Nothing to sync'), findsOneWidget);
      // Drive untouched
      expect(File('${driveDir.path}/FILELIST').existsSync(), isTrue);
    }, timeout: const Timeout(Duration(seconds: 15)));

    testWidgets('Import Folder loads sorted WAVs and lets user fill empty slots or replace all', (tester) async {
      configureDesktopViewport(tester);

      File('${driveDir.path}/01 ExistingPedal.wav')
          .writeAsBytesSync(_makeValidSonicIrBytes());
      File('${localDir.path}/zeta.wav').writeAsBytesSync(_make48kStereoWavBytes());
      File('${localDir.path}/Alpha.WAV').writeAsBytesSync(_make48kStereoWavBytes());

      final service = UsbDriveService(
        driveDetectorOverride: () async => <DetectedDrive>[
          DetectedDrive(
            path: driveDir.path,
            label: 'SONICIR',
            looksLikeSonicIr: true,
          ),
        ],
        folderPickerOverride: ({String? initialDirectory}) async =>
            localDir.path,
      );

      await tester.pumpWidget(
        BaffleApp(driveService: service, enableDrivePolling: false),
      );
      await pumpUntilIoIdle(tester);

      await tester.tap(find.byKey(const ValueKey<String>('import_folder_button')));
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

      // Existing slot 1 kept; Alpha & zeta imported in sorted order into slots 2 & 3
      expect(find.text('ExistingPedal'), findsOneWidget);
      expect(find.text('Alpha'), findsOneWidget);
      expect(find.text('zeta'), findsOneWidget);
    }, timeout: const Timeout(Duration(seconds: 15)));

    testWidgets('surfaces user-friendly error banner when zenity and kdialog are both missing', (tester) async {
      configureDesktopViewport(tester);

      final missingToolPicker = DesktopPickerService(
        platformOverride: DesktopPickerPlatform.linux,
        processRunner: (executable, arguments) async {
          throw ProcessException(executable, arguments, 'Not found', 2);
        },
      );

      final service = UsbDriveService(
        desktopPicker: missingToolPicker,
        driveDetectorOverride: () async => const <DetectedDrive>[],
      );

      await tester.pumpWidget(
        BaffleApp(driveService: service, enableDrivePolling: false),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey<String>('browse_folder_button')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey<String>('error_banner')), findsOneWidget);
      expect(find.textContaining('zenity'), findsOneWidget);
      expect(find.textContaining('kdialog'), findsOneWidget);
      // Manual path entry field remains available as fallback
      expect(
        find.byKey(const ValueKey<String>('drive_path_textfield')),
        findsOneWidget,
      );
    }, timeout: const Timeout(Duration(seconds: 15)));

    test('previewSync works identically over Android SAF without mutating drive', () async {
      const safUri =
          'content://com.android.externalstorage.documents/tree/SONIC-OTG%3A';
      final fakeSaf = FakeSafBridge(
        savedTree: const SafTreeInfo(
          uri: safUri,
          displayName: 'SONICIR_OTG',
          connected: true,
        ),
      )
        ..seedFile('01 Clean.wav', _makeValidSonicIrBytes(marker: 0.3))
        ..seedFile('02 Broken.wav', Uint8List(0))
        ..seedFile('StrayRoot.wav', _makeValidSonicIrBytes(marker: 0.2))
        ..seedFile('FILELIST', Uint8List.fromList(<int>[1, 2, 3]));

      final service = UsbDriveService(
        safBridge: fakeSaf,
        isAndroidOverride: true,
      );

      final scan = await service.scanDrive(safUri);
      final slots = List<IrSlot>.from(scan.slots);
      slots[2] = IrSlot(
        slotNumber: 3,
        displayName: 'NewLead',
        sourceFilePath: '${localDir.path}/NewLead.wav',
        status: SlotStatus.pendingConvert,
      );

      final plan = await service.previewSync(
        drivePath: safUri,
        slots: slots,
        driveDisplayLabel: 'SONICIR_OTG (SAF)',
      );

      expect(plan.hasChanges, isTrue);
      expect(plan.slotsToWrite, hasLength(1));
      expect(plan.slotsToWrite.single.targetFileName, '03 NewLead.wav');
      expect(plan.slotsToWrite.single.targetByteSize, 3116);
      expect(plan.slotsToClear, hasLength(1));
      expect(plan.slotsToClear.single.existingFileName, '02 Broken.wav');
      expect(plan.slotsToClear.single.isCorrupt, isTrue);
      expect(
        plan.filesToBackup,
        unorderedEquals(<String>['02 Broken.wav', 'StrayRoot.wav']),
      );
      expect(plan.indexFilesToDelete, <String>['FILELIST']);
      expect(plan.unchangedSlotCount, 1);
    });
  });
}

