import 'dart:io';
import 'dart:typed_data';

import 'package:baffle/midi/fake_mvave_transport.dart';
import 'package:baffle/midi/mvave_client.dart';
import 'package:baffle/midi/mvave_eq_model.dart';
import 'package:baffle/midi/mvave_preset_codec.dart';
import 'package:baffle/midi/mvave_protocol.dart';
import 'package:baffle/services/diagnostic_logger.dart';
import 'package:baffle/services/mvave_backup_service.dart';
import 'package:flutter_test/flutter_test.dart';

int _u32Le(Uint8List b, int off) =>
    b[off] | (b[off + 1] << 8) | (b[off + 2] << 16) | (b[off + 3] << 24);

void main() {
  group('MvaveEqBlock & MvaveEqModel codec', () {
    test('lossless 40-byte round-trip preserves all 9 bands and reserved byte 0x1C15', () {
      final block = MvaveEqBlock.encode(
        bandEnable: const <int>[1, 1, 1, 0, 1, 0, 1, 1, 1],
        peakQRaw: const <int>[1, 12, 50, 100, 160],
        peakGainTenthsDb: const <int>[-120, -35, 0, 65, 120],
        lowShelfGainTenthsDb: -45,
        highShelfGainTenthsDb: 80,
        reservedByte: 0xFF,
        peakFreqHz: const <int>[80, 250, 1000, 3200, 8000],
        lowShelfFreqHz: 110,
        highShelfFreqHz: 9500,
        lpfFreqHz: 14000,
        hpfFreqHz: 65,
      );

      final raw = block.rawBytes;
      expect(raw.length, 40);
      expect(raw[21], 0xFF);

      final reparsed = MvaveEqBlock.parse(raw);
      expect(reparsed, equals(block));
      expect(reparsed.reservedByte, 0xFF);

      final bands = decodeMvaveEqBands(reparsed);
      expect(bands.length, 9);
      expect(bands[0].type, MvaveEqBandType.highPass);
      expect(bands[0].enabled, isTrue);
      expect(bands[0].frequencyHz, 65);
      expect(bands[1].type, MvaveEqBandType.lowShelf);
      expect(bands[1].gainTenthsDb, -45);
      expect(bands[1].frequencyHz, 110);
      expect(bands[2].frequencyHz, 80);
      expect(bands[2].gainTenthsDb, -120);
      expect(bands[2].qTenths, 1);
      expect(bands[3].enabled, isFalse);
      expect(bands[4].gainTenthsDb, 0);
      expect(bands[4].qTenths, 50);
      expect(bands[6].gainTenthsDb, 120);
      expect(bands[6].qTenths, 160);
      expect(bands[7].type, MvaveEqBandType.highShelf);
      expect(bands[7].gainTenthsDb, 80);
      expect(bands[7].frequencyHz, 9500);
      expect(bands[8].type, MvaveEqBandType.lowPass);
      expect(bands[8].frequencyHz, 14000);
    });

    test('preserves arbitrary reserved byte 0x1C15 and clamps out-of-range values', () {
      final raw = Uint8List.fromList(MvaveEqBlock.factoryDefault().rawBytes);
      raw[21] = 0xA5; // non-FF sentinel
      final base = MvaveEqBlock.parse(raw);

      final updatedBand = decodeMvaveEqBands(base)[4].copyWith(
        enabled: true,
        frequencyHz: 99999,
        gainTenthsDb: -500,
        qTenths: 999,
      );
      expect(updatedBand.frequencyHz, 20000);
      expect(updatedBand.gainTenthsDb, -120);
      expect(updatedBand.qTenths, 160);

      final nextEq = updateMvaveEqBand(base, updatedBand);
      expect(nextEq.reservedByte, 0xA5);
      expect(nextEq.rawBytes[21], 0xA5);
      expect(nextEq.peakFreqHz[2], 20000);
      expect(nextEq.peakGainTenthsDb[2], -120);
      expect(nextEq.peakQRaw[2], 160);

      // Rebuilding full 8,192-byte preset preserves cab_on=0xFF, IR, volume, and padding.
      final preset = MvavePresetBlock.createBlank(
        name: 'EqTest',
        cabOnRaw: 0xFF,
        eqOnRaw: 0,
        volume: 92,
        eqBlock: base,
      );
      final rebuilt = preset.withEq(eqBlock: nextEq, eqOnRaw: 1);
      expect(rebuilt.eq.reservedByte, 0xA5);
      expect(rebuilt.cabOnRaw, 0xFF);
      expect(rebuilt.eqOnRaw, 1);
      expect(rebuilt.volume, 92);
      expect(rebuilt.irPcmBytes, preset.irPcmBytes);
      expect(rebuilt.padding1, preset.padding1);
      expect(rebuilt.padding2, preset.padding2);
    });

    test('composite biquad curve excludes disabled bands and matches active boosts/cuts', () {
      final base = MvaveEqBlock.factoryDefault();

      // All bands disabled -> strictly flat 0 dB.
      final flat = computeMvaveEqCurve(base, selectedBandIndex: 2);
      expect(flat.compositePoints.every((p) => p.magnitudeDb == 0.0), isTrue);
      expect(flat.selectedBandPoints, isNull);

      // Enable Peak 3 at 1 kHz, +6.0 dB, Q 2.0.
      final p3 = decodeMvaveEqBands(base)[4].copyWith(
        enabled: true,
        frequencyHz: 1000,
        gainTenthsDb: 60,
        qTenths: 20,
      );
      final withP3 = updateMvaveEqBand(base, p3);
      final curve = computeMvaveEqCurve(withP3, selectedBandIndex: 4);
      final near1k = curve.compositePoints.reduce(
        (a, b) => (a.frequencyHz - 1000).abs() < (b.frequencyHz - 1000).abs() ? a : b,
      );
      expect(near1k.magnitudeDb, closeTo(6.0, 0.35));
      expect(curve.selectedBandPoints, isNotNull);
      expect(curve.compositePoints.every((p) => p.magnitudeDb.isFinite), isTrue);

      // Disable Peak 3 again -> returns to flat 0 dB.
      final disabledAgain = updateMvaveEqBand(withP3, p3.copyWith(enabled: false));
      final curveOff = computeMvaveEqCurve(disabledAgain, selectedBandIndex: 4);
      expect(curveOff.compositePoints.every((p) => p.magnitudeDb == 0.0), isTrue);
    });

    test('diffMvaveEqBlocks and countDifferingEqBytes accurately summarize edits', () {
      final base = MvaveEqBlock.factoryDefault();
      var edited = updateMvaveEqBand(
        base,
        decodeMvaveEqBands(base)[2].copyWith(
          enabled: true,
          gainTenthsDb: 35,
          qTenths: 20,
        ),
      );
      final diffs = diffMvaveEqBlocks(base, edited);
      expect(diffs.length, 1);
      expect(diffs.first.bandIndex, 2);
      expect(diffs.first.summary, contains('On'));
      expect(diffs.first.summary, contains('+3.5 dB'));
      expect(diffs.first.summary, contains('Q 2.0'));
      expect(countDifferingEqBytes(base, edited), 3);
    });
  });

  group('MvaveEqPreviewThrottler', () {
    test('coalesces rapid updates and delivers trailing value without overlap', () async {
      final sent = <int>[];
      int maxInFlight = 0;
      int currentInFlight = 0;

      final throttler = MvaveEqPreviewThrottler<int>(
        interval: const Duration(milliseconds: 25),
        onSend: (v) async {
          currentInFlight++;
          if (currentInFlight > maxInFlight) maxInFlight = currentInFlight;
          sent.add(v);
          await Future<void>.delayed(const Duration(milliseconds: 20));
          currentInFlight--;
        },
      );

      for (int i = 1; i <= 10; i++) {
        throttler.schedule(i);
      }
      await Future<void>.delayed(const Duration(milliseconds: 120));

      expect(sent, <int>[10]);
      expect(maxInFlight, 1);

      // Cancel drops queued unsent value.
      throttler.schedule(99);
      throttler.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(sent, <int>[10]);
      throttler.dispose();
    });
  });

  group('MvaveIrBoxClient EQ preview, save, revert & backup gating', () {
    late Directory tempDir;
    late FakeMvaveTransport transport;
    late MvaveBackupService backupService;
    late MvaveIrBoxClient client;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('baffle_mvave_eq_client_');
      backupService = MvaveBackupService(baseDirectoryOverride: tempDir);
      transport = FakeMvaveTransport(
        deviceName: 'IR-BOX_010',
        initialActiveSlot: 6, // display 07 with cab_on = 0xFF
      );
      final ins = await transport.listInputPorts();
      final outs = await transport.listOutputPorts();
      await transport.open(inputPort: ins.first, outputPort: outs.first);
      client = MvaveIrBoxClient(
        transport: transport,
        backupService: backupService,
        logger: DiagnosticLogger(),
      );
    });

    tearDown(() async {
      await transport.close();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('blocks previewEqInWorkingCopy and saveEqToSlot without verified backup', () async {
      final baseline = MvavePresetBlock.parse(transport.flashSlotBytes(6));
      await expectLater(
        () => client.previewEqInWorkingCopy(
          wireSlot: 6,
          eqBlock: baseline.eq,
          baselinePreset: baseline,
        ),
        throwsA(isA<MvaveBackupRequiredException>()),
      );
      await expectLater(
        () => client.saveEqToSlot(
          wireSlot: 6,
          eqBlock: baseline.eq,
          baselinePreset: baseline,
        ),
        throwsA(isA<MvaveBackupRequiredException>()),
      );
      expect(transport.sentFrames, isEmpty);
    });

    test('previewEqInWorkingCopy sends Refresh(2) for bands and Refresh(1) only when eq_on passed, never saving flash', () async {
      await client.createVerifiedBackup();
      final originalFlash = transport.flashSlotBytes(6);
      final baseline = MvavePresetBlock.parse(originalFlash);
      final editedEq = updateMvaveEqBand(
        baseline.eq,
        decodeMvaveEqBands(baseline.eq)[2].copyWith(enabled: true, gainTenthsDb: 40),
      );

      // Bands-only preview -> Refresh(2) only, zero flash saves.
      await client.previewEqInWorkingCopy(
        wireSlot: 6,
        eqBlock: editedEq,
        baselinePreset: baseline,
      );
      expect(transport.appliedRefreshModes, <int>[MvaveRefreshMode.eq]);
      expect(transport.savedSlots, isEmpty);
      expect(transport.flashSlotBytes(6), originalFlash);

      // Toggle eq_on -> Refresh(2) + Refresh(1), still zero flash saves.
      await client.previewEqInWorkingCopy(
        wireSlot: 6,
        eqBlock: editedEq,
        baselinePreset: baseline,
        eqOnRaw: 1,
      );
      expect(
        transport.appliedRefreshModes,
        <int>[MvaveRefreshMode.eq, MvaveRefreshMode.eq, MvaveRefreshMode.ir],
      );
      expect(transport.savedSlots, isEmpty);
      expect(transport.flashSlotBytes(6), originalFlash);

      // Confirm zero writes ever touched 0x70000000..0x7FFFFFFF.
      for (final f in transport.sentFrames) {
        if (f.rawFrame[2] == MvaveCommand.write) {
          final addr = _u32Le(f.rawFrame, 7);
          expect(addr < MvaveAddress.rawFlashBase || addr > MvaveAddress.forbiddenFlashWriteEnd, isTrue);
        }
      }
    });

    test('saveEqToSlot persists EQ, preserves 0x1C15/cab_on=0xFF/IR/padding, and verifies raw flash', () async {
      await client.createVerifiedBackup();
      final baseline = MvavePresetBlock.parse(transport.flashSlotBytes(6));
      final editedEq = updateMvaveEqBand(
        baseline.eq,
        decodeMvaveEqBands(baseline.eq)[3].copyWith(
          enabled: true,
          frequencyHz: 850,
          gainTenthsDb: -35,
          qTenths: 18,
        ),
      );

      final result = await client.saveEqToSlot(
        wireSlot: 6,
        eqBlock: editedEq,
        eqOnRaw: 1,
        baselinePreset: baseline,
      );

      expect(result.isVerified, isTrue);
      expect(
        result.appliedRefreshModes,
        <int>[MvaveRefreshMode.eq, MvaveRefreshMode.ir],
      );
      expect(transport.savedSlots, <int>[6]);

      final persisted = MvavePresetBlock.parse(transport.flashSlotBytes(6));
      expect(persisted.eqOnRaw, 1);
      expect(persisted.eq.rawBytes, editedEq.rawBytes);
      expect(persisted.eq.reservedByte, 0xFF);
      expect(persisted.cabOnRaw, 0xFF);
      expect(persisted.volume, baseline.volume);
      expect(persisted.irPcmBytes, baseline.irPcmBytes);
      expect(persisted.padding1, baseline.padding1);
      expect(persisted.padding2, baseline.padding2);
    });
  });
}

