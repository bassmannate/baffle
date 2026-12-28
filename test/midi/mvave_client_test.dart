import 'dart:io';
import 'dart:typed_data';

import 'package:baffle/midi/fake_mvave_transport.dart';
import 'package:baffle/midi/method_channel_mvave_transport.dart';
import 'package:baffle/midi/mvave_client.dart';
import 'package:baffle/midi/mvave_preset_codec.dart';
import 'package:baffle/midi/mvave_protocol.dart';
import 'package:baffle/services/diagnostic_logger.dart';
import 'package:baffle/services/mvave_backup_service.dart';
import 'package:flutter_test/flutter_test.dart';

int _u24Le(Uint8List b, int off) => b[off] | (b[off + 1] << 8) | (b[off + 2] << 16);

int _u32Le(Uint8List b, int off) =>
    b[off] | (b[off + 1] << 8) | (b[off + 2] << 16) | (b[off + 3] << 24);

void main() {
  late Directory tempDir;
  late FakeMvaveTransport transport;
  late DiagnosticLogger logger;
  late MvaveBackupService backupService;
  late MvaveIrBoxClient client;

  Future<void> openDefaultPorts(FakeMvaveTransport t) async {
    final ins = await t.listInputPorts();
    final outs = await t.listOutputPorts();
    await t.open(inputPort: ins.first, outputPort: outs.first);
  }

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('baffle_mvave_client_');
    logger = DiagnosticLogger();
    backupService = MvaveBackupService(
      baseDirectoryOverride: tempDir,
      logger: logger,
    );
    transport = FakeMvaveTransport(
      deviceName: 'IR-BOX_010',
      initialActiveSlot: 27, // wire 27 -> display 28
    );
    await openDefaultPorts(transport);
    client = MvaveIrBoxClient(
      transport: transport,
      backupService: backupService,
      logger: logger,
    );
  });

  tearDown(() async {
    await transport.close();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('MvaveIrBoxClient protocol operations', () {
    test('queryDevice decodes IR-BOX_010 and ignores non-protocol MIDI noise', () async {
      // Inject Program Change and Universal Device Inquiry ahead of the real reply.
      transport.noiseBeforeNextReply.add(Uint8List.fromList(<int>[0xC0, 0x05]));
      transport.noiseBeforeNextReply.add(
        Uint8List.fromList(<int>[0xF0, 0x7E, 0x7F, 0x06, 0x01, 0xF7]),
      );

      final info = await client.queryDevice();
      expect(info.name, 'IR-BOX_010');
      expect(info.restBytes.length, 11);
      expect(transport.sentFrames.length, 1);
      expect(transport.sentFrames.first.rawFrame[2], MvaveCommand.query);
    });

    test('readActiveSlot maps wire index 27 to display slot 28', () async {
      final active = await client.readActiveSlot();
      expect(active.wireIndex, 27);
      expect(active.displaySlot, 28);
      expect(active.displayLabel, '28');
    });

    test('readNameTable issues ONE single 544-byte request at 0x80000000 (never split)', () async {
      final names = await client.readNameTable();
      expect(names.length, 32);
      expect(names[0], 'Slot 01');
      expect(names[27], 'Slot 28');
      expect(names[31], 'Slot 32');

      // Assert strictly ONE read frame at exact address 0x80000000 with len 544.
      expect(transport.sentFrames.length, 1);
      final raw = transport.sentFrames.first.rawFrame;
      expect(raw[2], MvaveCommand.read);
      expect(raw[6], MvaveRegionType.usr);
      expect(_u32Le(raw, 7), MvaveAddress.nameTable);
      expect(_u24Le(raw, 11), 544);
    });

    test('chunks 8,192-byte working copy and raw flash reads in <= 1,000 B requests', () async {
      final preset = await client.readWorkingCopyPreset();
      expect(preset.rawBytes.length, 8192);
      expect(preset.name, 'Slot 28');

      // 8192 / 1000 -> 8 chunks of 1000 + 1 chunk of 192 = 9 requests
      expect(transport.sentFrames.length, 9);
      for (int i = 0; i < 8; i++) {
        final raw = transport.sentFrames[i].rawFrame;
        expect(_u32Le(raw, 7), i * 1000);
        expect(_u24Le(raw, 11), 1000);
      }
      expect(_u32Le(transport.sentFrames[8].rawFrame, 7), 8000);
      expect(_u24Le(transport.sentFrames[8].rawFrame, 11), 192);

      // Read-only raw flash read for slot 5 does not alter active slot (27).
      final rawSlot5 = await client.readRawFlashSlot(5);
      expect(rawSlot5, transport.flashSlotBytes(5));
      expect(transport.activeSlotIndex, 27);
    });

    test('selectSlot writes type 4 0xE0000000 + i with data [i] and verifies readback', () async {
      await client.selectSlot(6);
      expect(transport.activeSlotIndex, 6);

      // First frame is select write, second frame is active-slot readback verify.
      final writeRaw = transport.sentFrames.first.rawFrame;
      expect(writeRaw[2], MvaveCommand.write);
      expect(writeRaw[6], MvaveRegionType.dev);
      expect(_u32Le(writeRaw, 7), MvaveAddress.selectBase + 6);
      expect(_u24Le(writeRaw, 11), 1);
      expect(writeRaw[14], 6);
    });

    test('writeWorkingCopyRange chunks 6,164-byte IR payload in 173-byte frames', () async {
      final payload = Uint8List(MvavePresetLayout.irBlockLength);
      payload.setRange(0, 4, MvavePresetLayout.cabMagic);
      payload[18] = MvavePresetLayout.cabTypeIr;
      payload[19] = 95;

      final chunks = await client.writeWorkingCopyRange(
        MvavePresetLayout.irBlockOffset,
        payload,
      );
      expect(chunks, 36); // 35 * 173 + 109 = 6164
      expect(transport.sentFrames.length, 36);

      // Verify first and last chunk boundaries match protocol.md §17.10.
      final first = transport.sentFrames.first.rawFrame;
      expect(_u32Le(first, 7), 0x0018);
      expect(_u24Le(first, 11), 173);

      final last = transport.sentFrames.last.rawFrame;
      expect(_u32Le(last, 7), 0x17BF);
      expect(_u24Le(last, 11), 109);
    });

    test('refuses persistent Save when backup gate is not satisfied and sends ZERO frames', () async {
      final ir = Float64List(MvavePresetLayout.irSampleCount)..[0] = 0.75;

      await expectLater(
        () => client.uploadIrAndSave(
          wireSlot: 6,
          normalizedSamples: ir,
          name: 'My 4x12 Cab',
        ),
        throwsA(isA<MvaveBackupRequiredException>()),
      );
      expect(transport.sentFrames, isEmpty);
      expect(transport.savedSlots, isEmpty);

      // Also refuses saveActiveSlot without a backup receipt.
      await expectLater(
        () => client.saveActiveSlot(27),
        throwsA(isA<MvaveBackupRequiredException>()),
      );
      expect(transport.sentFrames, isEmpty);
    });

    test('full backup -> RAM 173B write -> Refresh(1) -> Save lifecycle preserves untouched bytes and logs concisely', () async {
      // Target slot 6 (display 07) has cab_on = 0xFF in FakeMvaveTransport!
      final originalSlot6 = MvavePresetBlock.parse(transport.flashSlotBytes(6));
      expect(originalSlot6.cabOnRaw, 0xFF);
      expect(originalSlot6.volume, 100);

      // Step 1: Create verified 32-slot local backup to satisfy the Save gate.
      final receipt = await client.createVerifiedBackup();
      expect(receipt.isValid, isTrue);
      expect(client.hasVerifiedBackup, isTrue);

      final framesAfterBackup = transport.sentFrames.length;
      final logCountBeforeUpload = logger.entries.length;

      // Step 2: Upload a 2,048-sample IR and save to slot 6.
      final ir = Float64List(MvavePresetLayout.irSampleCount);
      ir[0] = 0.5;
      ir[1] = -0.25;
      ir[2047] = 0.125;

      final writeResult = await client.uploadIrAndSave(
        wireSlot: 6,
        normalizedSamples: ir,
        name: 'Custom Bass Cab',
      );

      expect(writeResult.isVerified, isTrue);
      expect(writeResult.verification.mismatches, isEmpty);
      expect(
        writeResult.verification.passedRegions,
        containsAll(<String>[
          'length',
          'magic',
          'name',
          'cab_on',
          'eq_on',
          'cab_header_volume',
          'ir_payload',
          'padding_1',
          'eq_block',
          'padding_2',
          'name_table',
        ]),
      );
      expect(writeResult.ramChunksWritten, 37); // 1 header + 36 CAB+IR
      expect(writeResult.appliedRefreshModes, <int>[MvaveRefreshMode.ir]);

      final savedBlock = writeResult.writtenPreset;

      // Verify exact sequence of Refresh(1) and Save(6) occurred.
      expect(transport.appliedRefreshModes, <int>[MvaveRefreshMode.ir]);
      expect(transport.savedSlots, <int>[6]);

      // Verify write frames after backup used <= 173 B chunks and ended with Save.
      final uploadFrames = transport.sentFrames.sublist(framesAfterBackup);
      final irWrites = uploadFrames.where((f) {
        final raw = f.rawFrame;
        return raw[2] == MvaveCommand.write &&
            raw[6] == MvaveRegionType.usr &&
            _u32Le(raw, 7) >= MvavePresetLayout.irBlockOffset &&
            _u32Le(raw, 7) < MvavePresetLayout.irEndOffset;
      }).toList();
      expect(irWrites.length, 36);
      expect(
        irWrites.every((f) => _u24Le(f.rawFrame, 11) <= MvaveAddress.writeChunkSize),
        isTrue,
      );

      // Verify persisted flash block preserved ALL untouched bytes bit-identically:
      // cab_on = 0xFF, eq_on = 0, volume = 100, 0xFF padding, and 40-byte EQ block.
      final flashBytes = transport.flashSlotBytes(6);
      expect(flashBytes, savedBlock.rawBytes);
      expect(writeResult.verifiedPreset.rawBytes, flashBytes);
      final persisted = MvavePresetBlock.parse(flashBytes);
      expect(persisted.name, 'Custom Bass Cab');
      expect(persisted.cabOnRaw, 0xFF);
      expect(persisted.eqOnRaw, originalSlot6.eqOnRaw);
      expect(persisted.volume, originalSlot6.volume);
      expect(persisted.padding1, originalSlot6.padding1);
      expect(persisted.eq.rawBytes, originalSlot6.eq.rawBytes);
      expect(persisted.padding2, originalSlot6.padding2);

      final decodedIr = persisted.extractIrSamplesNormalized();
      expect(decodedIr[0], closeTo(0.5, 1e-6));
      expect(decodedIr[1], closeTo(-0.25, 1e-6));
      expect(decodedIr[2047], closeTo(0.125, 1e-6));

      // Verify diagnostic logger recorded concise MIDI events without 36-chunk spam.
      final uploadLogs = logger.entries.sublist(logCountBeforeUpload);
      expect(uploadLogs.length, lessThan(5));
      expect(
        uploadLogs.any(
          (e) =>
              e.category == LogCategory.midi &&
              e.message.contains('Uploaded IR and verified'),
        ),
        isTrue,
      );
    });

    test('uploadIrAndSave reports raw-flash read-back mismatches without swallowing errors', () async {
      await client.createVerifiedBackup();
      final ir = Float64List(MvavePresetLayout.irSampleCount)..[0] = 0.5;

      // 1. Corrupted IR byte
      transport.onAfterFlashSave = (_, flashBytes) {
        flashBytes[MvavePresetLayout.irSamplesOffset + 10] ^= 0x55;
      };
      final irMismatch = await client.uploadIrAndSave(
        wireSlot: 6,
        normalizedSamples: ir,
        name: 'BadIRTest',
      );
      expect(irMismatch.isVerified, isFalse);
      expect(
        irMismatch.verification.mismatches.map((m) => m.region),
        contains('ir_payload'),
      );
      expect(
        irMismatch.verification.mismatches
            .firstWhere((m) => m.region == 'ir_payload')
            .detail,
        contains('0x0036'),
      );

      // 2. Unexpected cab_on change (0xFF -> 0x01)
      transport.onAfterFlashSave = (_, flashBytes) {
        flashBytes[MvavePresetLayout.cabOnOffset] = 0x01;
      };
      final cabMismatch = await client.uploadIrAndSave(
        wireSlot: 6,
        normalizedSamples: ir,
      );
      expect(cabMismatch.isVerified, isFalse);
      expect(
        cabMismatch.verification.mismatches.map((m) => m.region),
        contains('cab_on'),
      );

      // 3. Name mismatch (affects both header name field and name table)
      transport.onAfterFlashSave = (_, flashBytes) {
        flashBytes[0] = 0x5A; // 'Z'
      };
      final nameMismatch = await client.uploadIrAndSave(
        wireSlot: 6,
        normalizedSamples: ir,
        name: 'ExpectedName',
      );
      expect(nameMismatch.isVerified, isFalse);
      expect(
        nameMismatch.verification.mismatches.map((m) => m.region),
        containsAll(<String>['name', 'name_table']),
      );
    });

    test('restoreSlotFromBackup restores factory slot (0xFF), refreshes EQ only when changed, and refuses tampered backups', () async {
      // Save original factory slot 6 (display 07, cab_on = 0xFF).
      final originalSlot6 = Uint8List.fromList(transport.flashSlotBytes(6));
      final receipt = await client.createVerifiedBackup();

      // Overwrite slot 6 with a custom IR and name.
      final newIr = Float64List(MvavePresetLayout.irSampleCount)..[0] = -0.75;
      final wrote = await client.uploadIrAndSave(
        wireSlot: 6,
        normalizedSamples: newIr,
        name: 'Overwritten',
      );
      expect(wrote.isVerified, isTrue);

      final framesBeforeRestore = transport.sentFrames.length;
      final restoreRes = await client.restoreSlotFromBackup(wireSlot: 6);
      expect(restoreRes.isVerified, isTrue);
      // EQ block did not change -> Refresh(1) only!
      expect(restoreRes.appliedRefreshModes, <int>[MvaveRefreshMode.ir]);
      expect(transport.flashSlotBytes(6), originalSlot6);
      expect(
        MvavePresetBlock.parse(transport.flashSlotBytes(6)).cabOnRaw,
        0xFF,
      );

      // Ensure zero writes ever touched 0x70000000-0x7FFFFFFF.
      final restoreWrites = transport.sentFrames.sublist(framesBeforeRestore).where(
            (f) => f.rawFrame[2] == MvaveCommand.write,
          );
      for (final w in restoreWrites) {
        final addr = _u32Le(w.rawFrame, 7);
        expect(addr < MvaveAddress.rawFlashBase || addr > MvaveAddress.forbiddenFlashWriteEnd, isTrue);
      }

      // Now mutate EQ block in slot 6 working copy + flash -> restore must send Refresh(1) & Refresh(2).
      await client.selectSlot(6);
      final modifiedEq = MvavePresetBlock.parse(transport.flashSlotBytes(6)).eqBytes;
      modifiedEq[0] = 1; // enable HPF band
      await client.writeWorkingCopyRange(MvavePresetLayout.eqOffset, modifiedEq);
      await client.saveActiveSlot(6);
      expect(transport.flashSlotBytes(6), isNot(equals(originalSlot6)));

      final eqRestoreRes = await client.restoreSlotFromBackup(wireSlot: 6);
      expect(eqRestoreRes.isVerified, isTrue);
      expect(
        eqRestoreRes.appliedRefreshModes,
        <int>[MvaveRefreshMode.ir, MvaveRefreshMode.eq],
      );
      expect(transport.flashSlotBytes(6), originalSlot6);

      // Tamper backup on disk -> restore refused with zero writes/saves.
      final slot6File = File('${receipt.backupDirectoryPath}/slot_06.bin');
      final tampered = await slot6File.readAsBytes();
      tampered[120] ^= 0x01;
      await slot6File.writeAsBytes(tampered, flush: true);

      final savesBeforeRefused = transport.savedSlots.length;
      await expectLater(
        () => client.restoreSlotFromBackup(wireSlot: 6),
        throwsA(isA<MvaveBackupRequiredException>()),
      );
      expect(transport.savedSlots.length, savesBeforeRefused);
    });

    test('refuses Save if previously verified backup on disk is tampered before Save', () async {
      final receipt = await client.createVerifiedBackup();
      // Tamper with slot_00.bin after backup creation.
      final slot0File = File('${receipt.backupDirectoryPath}/slot_00.bin');
      final bytes = await slot0File.readAsBytes();
      bytes[500] ^= 0xFF;
      await slot0File.writeAsBytes(bytes, flush: true);

      final ir = Float64List(MvavePresetLayout.irSampleCount)..[0] = 0.25;
      await expectLater(
        () => client.uploadIrAndSave(
          wireSlot: 6,
          normalizedSamples: ir,
        ),
        throwsA(isA<MvaveBackupRequiredException>()),
      );
      expect(transport.savedSlots, isEmpty);
    });

    test('handles timeouts, bad reply checksums, error ACKs, and serializes concurrent calls', () async {
      // Timeout
      transport.simulateTimeout = true;
      await expectLater(
        () => client.queryDevice(),
        throwsA(isA<MvaveTimeoutException>()),
      );
      transport.simulateTimeout = false;

      // Bad reply checksum
      transport.corruptNextReplyChecksum = true;
      await expectLater(
        () => client.queryDevice(),
        throwsA(isA<MvaveProtocolException>()),
      );

      // Write rejected by device ACK status 1
      transport.rejectNextWriteWithErrorAck = true;
      await expectLater(
        () => client.refresh(MvaveRefreshMode.ir),
        throwsA(isA<MvaveDeviceException>()),
      );

      // Concurrent operations serialize cleanly without interleaving.
      final results = await Future.wait<Object>(<Future<Object>>[
        client.queryDevice(),
        client.readActiveSlot(),
        client.readNameTable(),
      ]);
      expect((results[0] as MvaveDeviceInfo).name, 'IR-BOX_010');
      expect((results[1] as MvaveSlotSelection).displaySlot, 28);
      expect((results[2] as List<String?>).length, 32);

      // Hard safety guard still blocks arbitrary/OTA SysEx even via sendValidatedSysEx.
      await expectLater(
        () => client.sendValidatedSysEx(
          Uint8List.fromList(MvaveSafetyGuard.forbiddenOtaSysEx),
        ),
        throwsA(isA<MvaveSafetyException>()),
      );
    });

    test('createVerifiedBackup reports progress, logs duration+chunkSize, and supports cancel', () async {
      final progress = <(int, int)>[];
      final receipt = await client.createVerifiedBackup(
        onProgress: (done, total) => progress.add((done, total)),
      );
      expect(receipt.isValid, isTrue);
      expect(progress, hasLength(32));
      expect(progress.first, (1, 32));
      expect(progress.last, (32, 32));
      expect(
        logger.entries.any(
          (e) =>
              e.category == LogCategory.midi &&
              e.message.contains('Completed verified 32-slot backup in') &&
              e.message.contains('chunk='),
        ),
        isTrue,
      );

      // Cancel between slots writes no partial backup directory.
      int seen = 0;
      await expectLater(
        () => client.createVerifiedBackup(
          onProgress: (done, _) => seen = done,
          isCancelled: () => seen >= 3,
          targetDirectory: Directory('${tempDir.path}/cancelled_backup'),
        ),
        throwsA(isA<MvaveBackupCancelledException>()),
      );
      expect(seen, 3);
      expect(
        await Directory('${tempDir.path}/cancelled_backup').exists(),
        isFalse,
      );
    });

    test('readChunkSize 512 issues 16 exact chunks for 8,192 B and handles non-multiple remainders cleanly', () async {
      final client512 = MvaveIrBoxClient(
        transport: transport,
        backupService: backupService,
        logger: logger,
        readChunkSize: MethodChannelMvaveTransport.defaultReadChunkSize,
      );
      expect(client512.readChunkSize, 512);

      // 1. Full 8,192 B raw-flash slot read -> 16 exact 512 B chunks, 0 short read.
      const wireSlot = 4; // display 05
      final beforeFlash = transport.sentFrames.length;
      final slotBytes = await client512.readRawFlashSlot(wireSlot);
      expect(slotBytes.length, MvavePresetLayout.presetLength);
      expect(slotBytes, equals(transport.flashSlotBytes(wireSlot)));

      final flashReads = transport.sentFrames
          .sublist(beforeFlash)
          .where((f) => f.rawFrame[2] == MvaveCommand.read)
          .toList();
      expect(flashReads, hasLength(16));
      final baseAddr =
          MvaveAddress.rawFlashBase + wireSlot * MvavePresetLayout.presetLength;
      for (int i = 0; i < 16; i++) {
        final frame = flashReads[i].rawFrame;
        final addr = _u32Le(frame, 7);
        final len = frame[11] | (frame[12] << 8);
        expect(addr, baseAddr + i * 512);
        expect(len, 512);
      }

      // 2. 544-byte name table read remains a single unsplit 544 B request.
      final beforeNames = transport.sentFrames.length;
      final rawNameTable = await client512.readNameTableRaw();
      expect(rawNameTable.length, MvavePresetLayout.nameTableLength);
      final nameReads = transport.sentFrames
          .sublist(beforeNames)
          .where((f) => f.rawFrame[2] == MvaveCommand.read)
          .toList();
      expect(nameReads, hasLength(1));
      expect(_u32Le(nameReads.single.rawFrame, 7), MvaveAddress.nameTable);
      expect(
        nameReads.single.rawFrame[11] | (nameReads.single.rawFrame[12] << 8),
        MvavePresetLayout.nameTableLength,
      );

      // 3. Non-multiple partial working-copy read (544 B -> [512, 32]) handles
      //    final remainder cleanly without truncating or over-reading.
      final beforePartial = transport.sentFrames.length;
      final partial = await client512.readWorkingCopyRange(0x0010, 544);
      expect(partial.length, 544);
      expect(
        partial,
        equals(transport.workingCopyBytes.sublist(0x0010, 0x0010 + 544)),
      );
      final partialReads = transport.sentFrames
          .sublist(beforePartial)
          .where((f) => f.rawFrame[2] == MvaveCommand.read)
          .toList();
      expect(partialReads, hasLength(2));
      expect(_u32Le(partialReads[0].rawFrame, 7), 0x0010);
      expect(
        partialReads[0].rawFrame[11] | (partialReads[0].rawFrame[12] << 8),
        512,
      );
      expect(_u32Le(partialReads[1].rawFrame, 7), 0x0010 + 512);
      expect(
        partialReads[1].rawFrame[11] | (partialReads[1].rawFrame[12] << 8),
        32,
      );
    });
  });
}
