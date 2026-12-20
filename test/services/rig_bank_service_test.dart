import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:baffle/dsp/biquad_filter.dart';
import 'package:baffle/dsp/wav_codec.dart';
import 'package:baffle/models/device_profile.dart';
import 'package:baffle/models/ir_slot.dart';
import 'package:baffle/services/diagnostic_logger.dart';
import 'package:baffle/services/rig_bank_service.dart';
import 'package:baffle/services/usb_drive_service.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _makeWavBytes({required double marker}) {
  const encoder = WavEncoder();
  final samples = Float64List(1024);
  samples[0] = marker;
  samples[5] = -marker * 0.5;
  return encoder.encode(samples, sampleRate: 44100);
}

void main() {
  late Directory tempRoot;
  late Directory banksDir;
  late Directory sourceDir;
  late DiagnosticLogger logger;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('baffle_rig_bank_test_');
    banksDir = await Directory('${tempRoot.path}/banks').create();
    sourceDir = await Directory('${tempRoot.path}/sources').create();
    logger = DiagnosticLogger(capacity: 100);
  });

  tearDown(() async {
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  group('RigBankService', () {
    test('saves full 11-slot bank with WAV payloads, lists, loads, renames, and deletes', () async {
      var now = DateTime(2026, 12, 13, 14, 0, 0);
      final service = RigBankService(
        baseDirectoryOverride: banksDir,
        logger: logger,
        nowProvider: () => now,
      );

      final slots = <IrSlot>[];
      for (int i = 1; i <= 11; i++) {
        final wavPath = '${sourceDir.path}/cab_$i.wav';
        await File(wavPath).writeAsBytes(_makeWavBytes(marker: 0.05 * i));
        slots.add(
          IrSlot(
            slotNumber: i,
            displayName: 'Cab $i',
            sourceFilePath: wavPath,
            status: SlotStatus.pendingConvert,
          ),
        );
      }

      final saved = await service.saveBank(
        name: 'Tour Rig 2026!',
        notes: 'Drop C metal tones',
        slots: slots,
      );

      expect(saved.id, 'tour_rig_2026');
      expect(saved.name, 'Tour Rig 2026!');
      expect(saved.notes, 'Drop C metal tones');
      expect(saved.deviceProfileId, DeviceProfile.sonicakeSonicIr.id);
      expect(saved.occupiedSlotCount, 11);

      // Verify bank.json and slot_01.wav..slot_11.wav exist on disk.
      final bankDir = Directory('${banksDir.path}/${saved.id}');
      expect(await File('${bankDir.path}/bank.json').exists(), isTrue);
      for (int i = 1; i <= 11; i++) {
        final wavName = 'slot_${i.toString().padLeft(2, '0')}.wav';
        final copiedFile = File('${bankDir.path}/$wavName');
        expect(await copiedFile.exists(), isTrue);
        expect(await copiedFile.length(), 3116);
      }

      // Delete original source WAVs to verify saved bank stays portable.
      await sourceDir.delete(recursive: true);
      expect(await sourceDir.exists(), isFalse);

      // List banks
      final listed = await service.listBanks();
      expect(listed, hasLength(1));
      expect(listed.first.id, saved.id);
      expect(listed.first.occupiedSlotCount, 11);

      // Load bank
      final loaded = await service.loadBank(saved.id);
      expect(loaded.slots, hasLength(11));
      expect(loaded.slots.first.displayName, 'Cab 1');
      expect(loaded.slots.first.status, SlotStatus.pendingConvert);
      expect(loaded.slots.first.sourceFilePath, endsWith('slot_01.wav'));
      expect(await File(loaded.slots.first.sourceFilePath!).exists(), isTrue);
      expect(loaded.slots[10].displayName, 'Cab 11');
      expect(loaded.slots[10].sourceFilePath, endsWith('slot_11.wav'));

      // Rename bank
      now = DateTime(2026, 12, 13, 15, 0, 0);
      final renamed = await service.renameBank(
        saved.id,
        'Arena Metal Rig',
        notes: 'Updated notes',
      );
      expect(renamed.id, saved.id);
      expect(renamed.name, 'Arena Metal Rig');
      expect(renamed.notes, 'Updated notes');
      expect(renamed.updatedAt, now);
      expect(renamed.createdAt, DateTime(2026, 12, 13, 14, 0, 0));

      final reloadedAfterRename = await service.loadBank(saved.id);
      expect(reloadedAfterRename.bank.name, 'Arena Metal Rig');
      expect(reloadedAfterRename.slots.where((s) => s.isActive), hasLength(11));

      // Delete bank
      await service.deleteBank(saved.id);
      expect(await bankDir.exists(), isFalse);
      expect(await service.listBanks(), isEmpty);

      // Logger captured BANK lifecycle entries
      final bankLogs =
          logger.entries.where((e) => e.category == LogCategory.bank).toList();
      expect(bankLogs.length, greaterThanOrEqualTo(4));
    });

    test('handles sparse slots accurately and syncs loaded bank safely to drive', () async {
      final service = RigBankService(
        baseDirectoryOverride: banksDir,
        logger: logger,
      );

      final wav1 = File('${sourceDir.path}/clean.wav');
      final wav5 = File('${sourceDir.path}/crunch.wav');
      final wav11 = File('${sourceDir.path}/lead.wav');
      await wav1.writeAsBytes(_makeWavBytes(marker: 0.2));
      await wav5.writeAsBytes(_makeWavBytes(marker: 0.5));
      await wav11.writeAsBytes(_makeWavBytes(marker: 0.8));

      final slots = List<IrSlot>.generate(11, (i) => IrSlot.empty(i + 1));
      slots[0] = IrSlot(
        slotNumber: 1,
        displayName: 'Fender Clean',
        sourceFilePath: wav1.path,
        status: SlotStatus.pendingConvert,
      );
      slots[4] = IrSlot(
        slotNumber: 5,
        displayName: 'Marshall Crunch',
        sourceFilePath: wav5.path,
        status: SlotStatus.pendingConvert,
      );
      slots[10] = IrSlot(
        slotNumber: 11,
        displayName: 'Mesa Lead',
        sourceFilePath: wav11.path,
        status: SlotStatus.pendingConvert,
      );

      final saved = await service.saveBank(
        name: 'Sparse Three-Cab',
        slots: slots,
      );
      expect(saved.occupiedSlotCount, 3);

      final bankDir = Directory('${banksDir.path}/${saved.id}');
      expect(await File('${bankDir.path}/slot_01.wav').exists(), isTrue);
      expect(await File('${bankDir.path}/slot_02.wav').exists(), isFalse);
      expect(await File('${bankDir.path}/slot_05.wav').exists(), isTrue);
      expect(await File('${bankDir.path}/slot_11.wav').exists(), isTrue);

      final loaded = await service.loadBank(saved.id);
      expect(loaded.slots[0].isActive, isTrue);
      expect(loaded.slots[0].displayName, 'Fender Clean');
      expect(loaded.slots[1].isEmpty, isTrue);
      expect(loaded.slots[4].isActive, isTrue);
      expect(loaded.slots[4].displayName, 'Marshall Crunch');
      expect(loaded.slots[9].isEmpty, isTrue);
      expect(loaded.slots[10].isActive, isTrue);
      expect(loaded.slots[10].displayName, 'Mesa Lead');

      // Sync loaded bank to a mock SonicIR drive with existing WAV + FILELIST
      final driveDir = await Directory('${tempRoot.path}/DRIVE').create();
      await File('${driveDir.path}/01 OldPedalIr.wav')
          .writeAsBytes(_makeWavBytes(marker: 0.3));
      await File('${driveDir.path}/FILELIST').writeAsString('CACHE');

      final driveService = UsbDriveService(
        logger: logger,
        nowProvider: () => DateTime(2026, 12, 13, 17, 0, 0),
      );
      final syncResult = await driveService.syncToDrive(
        drivePath: driveDir.path,
        slots: loaded.slots,
      );

      expect(syncResult.syncedSlotCount, 3);
      expect(syncResult.allVerified, isTrue);
      expect(syncResult.backedUpFiles, contains('01 OldPedalIr.wav'));
      expect(syncResult.indexFileDeleted, isTrue);
      expect(await File('${driveDir.path}/FILELIST').exists(), isFalse);
      expect(
        await File('${driveDir.path}/01 Fender Clean.wav').length(),
        3116,
      );
      expect(
        await File('${driveDir.path}/05 Marshall Crunch.wav').length(),
        3116,
      );
      expect(
        await File('${driveDir.path}/11 Mesa Lead.wav').length(),
        3116,
      );
    });

    test('saves slots currently on pedal via activeDrivePath and allocates unique IDs on duplicate names', () async {
      final driveDir = await Directory('${tempRoot.path}/PEDAL').create();
      await File('${driveDir.path}/01 PedalClean.wav')
          .writeAsBytes(_makeWavBytes(marker: 0.45));

      final service = RigBankService(
        baseDirectoryOverride: banksDir,
        logger: logger,
      );

      final slots = List<IrSlot>.generate(11, (i) => IrSlot.empty(i + 1));
      slots[0] = const IrSlot(
        slotNumber: 1,
        displayName: 'PedalClean',
        existingDriveFileName: '01 PedalClean.wav',
        status: SlotStatus.onPedal,
      );

      final first = await service.saveBank(
        name: 'Studio Rig',
        slots: slots,
        activeDrivePath: driveDir.path,
      );
      final second = await service.saveBank(
        name: 'Studio Rig',
        slots: slots,
        activeDrivePath: driveDir.path,
      );

      expect(first.id, 'studio_rig');
      expect(second.id, 'studio_rig_2');
      expect(await service.listBanks(), hasLength(2));
    });

    test('skips malformed bank.json folders gracefully with warning log', () async {
      final corruptDir = await Directory('${banksDir.path}/broken_bank').create();
      await File('${corruptDir.path}/bank.json').writeAsString('{not valid json');

      final validDir = await Directory('${banksDir.path}/good_bank').create();
      await File('${validDir.path}/bank.json').writeAsString(
        jsonEncode(<String, dynamic>{
          'id': 'good_bank',
          'name': 'Good Bank',
          'notes': '',
          'deviceProfileId': DeviceProfile.sonicakeSonicIr.id,
          'createdAt': DateTime(2026, 12, 13).toIso8601String(),
          'updatedAt': DateTime(2026, 12, 13).toIso8601String(),
          'slots': const <Map<String, dynamic>>[],
        }),
      );

      final service = RigBankService(
        baseDirectoryOverride: banksDir,
        logger: logger,
      );

      final banks = await service.listBanks();
      expect(banks, hasLength(1));
      expect(banks.first.id, 'good_bank');
      expect(banks.first.toneShaping.isBypassed, isTrue);
      expect(
        logger.entries.any(
          (e) => e.category == LogCategory.bank && e.severity == LogSeverity.warn,
        ),
        isTrue,
      );
    });

    test('persists optional toneShaping in bank.json and stays backwards compatible with legacy banks', () async {
      final service = RigBankService(
        baseDirectoryOverride: banksDir,
        logger: logger,
      );

      final wavFile = File('${sourceDir.path}/metal.wav');
      await wavFile.writeAsBytes(_makeWavBytes(marker: 0.6));

      final slots = List<IrSlot>.generate(11, (i) => IrSlot.empty(i + 1));
      slots[0] = IrSlot(
        slotNumber: 1,
        displayName: 'Tight Metal',
        sourceFilePath: wavFile.path,
        status: SlotStatus.pendingConvert,
      );

      const tone = ToneShapingSettings(
        hpfEnabled: true,
        hpfHz: 100.0,
        lpfEnabled: true,
        lpfHz: 7500.0,
        lowShelfGainDb: -2.0,
        midGainDb: 3.5,
        midHz: 1400.0,
        midQ: 1.5,
        highShelfGainDb: -1.5,
      );

      final saved = await service.saveBank(
        name: 'Shaped Metal',
        slots: slots,
        toneShaping: tone,
      );
      expect(saved.toneShaping, equals(tone));

      final loaded = await service.loadBank(saved.id);
      expect(loaded.bank.toneShaping, equals(tone));

      // Verify legacy bank.json without any toneShaping field loads cleanly
      // with bypassed defaults.
      final legacyDir = await Directory('${banksDir.path}/legacy_bank').create();
      await File('${legacyDir.path}/slot_01.wav')
          .writeAsBytes(_makeWavBytes(marker: 0.4));
      await File('${legacyDir.path}/bank.json').writeAsString(
        jsonEncode(<String, dynamic>{
          'id': 'legacy_bank',
          'name': 'Legacy Bank',
          'notes': 'Saved before Milestone 4C',
          'deviceProfileId': DeviceProfile.sonicakeSonicIr.id,
          'createdAt': DateTime(2026, 12, 10).toIso8601String(),
          'updatedAt': DateTime(2026, 12, 10).toIso8601String(),
          'slots': <Map<String, dynamic>>[
            <String, dynamic>{
              'slotNumber': 1,
              'displayName': 'VintageCab',
              'wavFileName': 'slot_01.wav',
            },
          ],
        }),
      );

      final loadedLegacy = await service.loadBank('legacy_bank');
      expect(loadedLegacy.bank.toneShaping.isBypassed, isTrue);
      expect(loadedLegacy.bank.toneShaping, equals(ToneShapingSettings.bypassed));
      expect(loadedLegacy.slots.first.displayName, 'VintageCab');
    });
  });
}

