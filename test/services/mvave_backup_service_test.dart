import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:baffle/midi/mvave_preset_codec.dart';
import 'package:baffle/services/diagnostic_logger.dart';
import 'package:baffle/services/mvave_backup_service.dart';
import 'package:flutter_test/flutter_test.dart';

List<Uint8List> _makeValid32SlotBlocks() {
  return List<Uint8List>.generate(
    MvavePresetLayout.slotCount,
    (slot) {
      final ir = Float64List(MvavePresetLayout.irSampleCount);
      ir[0] = (slot + 1) / 64.0;
      ir[slot * 10] = -0.25;
      return MvavePresetBlock.createBlank(
        name: 'Preset ${(slot + 1).toString().padLeft(2, '0')}',
        cabOnRaw: slot == 6 ? 0xFF : 1,
        eqOnRaw: slot.isEven ? 1 : 0,
        volume: 60 + slot,
        irSamplesNormalized: ir,
      ).rawBytes;
    },
  );
}

void main() {
  late Directory tempDir;
  late MvaveBackupService service;
  late DiagnosticLogger logger;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('baffle_mvave_backup_');
    logger = DiagnosticLogger();
    service = MvaveBackupService(
      baseDirectoryOverride: tempDir,
      logger: logger,
      nowProvider: () => DateTime.utc(2026, 12, 25, 14, 30, 0),
    );
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('Pure-Dart CRC32', () {
    test('matches standard IEEE 802.3 check value for "123456789"', () {
      expect(computeCrc32Hex(utf8.encode('123456789')), 'cbf43926');
      expect(computeCrc32Hex(const <int>[]), '00000000');
    });
  });

  group('MvaveBackupService', () {
    test('writes slot_00.bin..slot_31.bin + manifest.json, verifies, and reads back byte-identically', () async {
      final blocks = _makeValid32SlotBlocks();
      final receipt = await service.writeBackup(
        slotBlocks: blocks,
        deviceName: 'IR-BOX_010',
        activeSlotIndex: 27,
      );

      expect(receipt.isValid, isTrue);
      expect(receipt.slotCount, 32);
      expect(receipt.slotCrc32s.length, 32);
      expect(receipt.deviceName, 'IR-BOX_010');

      final backupDir = Directory(receipt.backupDirectoryPath);
      expect(await backupDir.exists(), isTrue);

      for (int i = 0; i < 32; i++) {
        final f = File('${backupDir.path}/slot_${i.toString().padLeft(2, '0')}.bin');
        expect(await f.exists(), isTrue);
        expect(await f.length(), 8192);
      }
      final manifestFile = File('${backupDir.path}/manifest.json');
      expect(await manifestFile.exists(), isTrue);
      final manifestJson = jsonDecode(await manifestFile.readAsString()) as Map<String, dynamic>;
      expect(manifestJson['checksumAlgorithm'], 'crc32-ieee');
      expect(manifestJson['deviceName'], 'IR-BOX_010');
      expect(manifestJson['activeSlotIndex'], 27);
      expect(manifestJson['activeDisplaySlot'], 28);
      expect((manifestJson['slots'] as List).length, 32);

      // Verify and read back all 32 blocks byte-for-byte.
      final verification = await service.verifyBackup(backupDir);
      expect(verification.isValid, isTrue);
      expect(verification.issues, isEmpty);

      final loaded = await service.readBackup(backupDir);
      expect(loaded.slotBlocks.length, 32);
      for (int i = 0; i < 32; i++) {
        expect(loaded.slotBlocks[i], blocks[i]);
      }
    });

    test('refuses incomplete backup input (< 32 slots or wrong slot byte size)', () async {
      final blocks = _makeValid32SlotBlocks();

      await expectLater(
        () => service.writeBackup(slotBlocks: blocks.sublist(0, 31)),
        throwsA(isA<MvaveBackupException>()),
      );

      final badBlocks = List<Uint8List>.from(blocks);
      badBlocks[10] = Uint8List(4096);
      await expectLater(
        () => service.writeBackup(slotBlocks: badBlocks),
        throwsA(isA<MvaveBackupException>()),
      );
    });

    test('detects missing, truncated, tampered slot files, and corrupt manifest', () async {
      final blocks = _makeValid32SlotBlocks();

      // 1. Missing slot file
      final missingDir = Directory('${tempDir.path}/missing_slot');
      await service.writeBackup(slotBlocks: blocks, targetDirectory: missingDir);
      await File('${missingDir.path}/slot_17.bin').delete();
      final missingRes = await service.verifyBackup(missingDir);
      expect(missingRes.isValid, isFalse);
      expect(missingRes.issues.any((m) => m.contains('slot_17.bin')), isTrue);
      await expectLater(
        () => service.readBackup(missingDir),
        throwsA(isA<MvaveBackupException>()),
      );

      // 2. Truncated slot file
      final truncDir = Directory('${tempDir.path}/truncated_slot');
      await service.writeBackup(slotBlocks: blocks, targetDirectory: truncDir);
      await File('${truncDir.path}/slot_05.bin').writeAsBytes(Uint8List(8000));
      final truncRes = await service.verifyBackup(truncDir);
      expect(truncRes.isValid, isFalse);
      expect(truncRes.issues.any((m) => m.contains('8000 bytes')), isTrue);

      // 3. Single-bit tampered slot file (CRC32 mismatch)
      final tamperDir = Directory('${tempDir.path}/tampered_slot');
      await service.writeBackup(slotBlocks: blocks, targetDirectory: tamperDir);
      final slot12 = File('${tamperDir.path}/slot_12.bin');
      final tamperedBytes = await slot12.readAsBytes();
      tamperedBytes[100] ^= 0x01;
      await slot12.writeAsBytes(tamperedBytes, flush: true);
      final tamperRes = await service.verifyBackup(tamperDir);
      expect(tamperRes.isValid, isFalse);
      expect(tamperRes.issues.any((m) => m.contains('CRC32 mismatch')), isTrue);

      // 4. Corrupt manifest.json
      final corruptDir = Directory('${tempDir.path}/corrupt_manifest');
      await service.writeBackup(slotBlocks: blocks, targetDirectory: corruptDir);
      await File('${corruptDir.path}/manifest.json').writeAsString('{bad json');
      final corruptRes = await service.verifyBackup(corruptDir);
      expect(corruptRes.isValid, isFalse);
      expect(corruptRes.issues.any((m) => m.contains('Invalid manifest.json')), isTrue);
    });

    test('findLatestVerifiedBackup returns newest valid receipt matching deviceName', () async {
      final blocks = _makeValid32SlotBlocks();
      expect(
        await service.findLatestVerifiedBackup(deviceName: 'IR-BOX_010'),
        isNull,
      );

      final older = Directory('${tempDir.path}/20261224_100000');
      final newer = Directory('${tempDir.path}/20261225_120000');
      final otherDevice = Directory('${tempDir.path}/20261226_120000');
      final corruptedNewest = Directory('${tempDir.path}/20261227_120000');

      await service.writeBackup(
        slotBlocks: blocks,
        deviceName: 'IR-BOX_010',
        targetDirectory: older,
      );
      await service.writeBackup(
        slotBlocks: blocks,
        deviceName: 'IR-BOX_010',
        targetDirectory: newer,
      );
      await service.writeBackup(
        slotBlocks: blocks,
        deviceName: 'OTHER_DEV',
        targetDirectory: otherDevice,
      );
      await service.writeBackup(
        slotBlocks: blocks,
        deviceName: 'IR-BOX_010',
        targetDirectory: corruptedNewest,
      );
      await File('${corruptedNewest.path}/slot_00.bin').delete();

      final latest = await service.findLatestVerifiedBackup(
        deviceName: 'IR-BOX_010',
      );
      expect(latest, isNotNull);
      expect(latest!.backupDirectoryPath, newer.path);
    });
  });
}

