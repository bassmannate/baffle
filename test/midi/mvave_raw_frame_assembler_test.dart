import 'dart:typed_data';

import 'package:baffle/midi/mvave_ble_bridge.dart';
import 'package:baffle/midi/mvave_protocol.dart';
import 'package:baffle/midi/mvave_raw_frame_assembler.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _buildQueryReplyFrame({String name = 'IR-BOX_010'}) {
  final body = Uint8List(27);
  for (int i = 0; i < name.length && i < 16; i++) {
    body[i] = name.codeUnitAt(i);
  }
  return buildRawMvaveFrameUnchecked(MvaveCommand.query, body);
}

Uint8List _buildReadReplyFrame({
  required int regionType,
  required int address,
  required Uint8List data,
}) {
  final body = Uint8List(8 + data.length);
  body[0] = regionType & 0xFF;
  body[1] = address & 0xFF;
  body[2] = (address >> 8) & 0xFF;
  body[3] = (address >> 16) & 0xFF;
  body[4] = (address >> 24) & 0xFF;
  body[5] = data.length & 0xFF;
  body[6] = (data.length >> 8) & 0xFF;
  body[7] = (data.length >> 16) & 0xFF;
  body.setRange(8, body.length, data);
  return buildRawMvaveFrameUnchecked(MvaveCommand.read, body);
}

void main() {
  group('MvaveRawFrameAssembler', () {
    test('assembles a complete single-packet query reply frame', () {
      final assembler = MvaveRawFrameAssembler();
      final frame = _buildQueryReplyFrame();

      final emitted = assembler.feed(frame);

      expect(emitted, hasLength(1));
      expect(emitted.single, equals(frame));
      expect(assembler.bytesReceived, frame.length);
      expect(assembler.framesEmitted, 1);
      expect(assembler.resyncDrops, 0);
      expect(assembler.checksumErrors, 0);
      expect(assembler.bufferedBytes, 0);

      final parsed = parseMvaveFrame(emitted.single);
      expect(parsed, isA<MvaveQueryReplyFrame>());
      expect((parsed as MvaveQueryReplyFrame).deviceName, 'IR-BOX_010');
    });

    test('reassembles a 544-byte name table reply across 20-byte MTU fragments', () {
      final assembler = MvaveRawFrameAssembler();
      final payload = Uint8List.fromList(
        List<int>.generate(544, (i) => (i * 37 + 11) & 0xFF),
      );
      final frame = _buildReadReplyFrame(
        regionType: MvaveRegionType.usr,
        address: MvaveAddress.nameTable,
        data: payload,
      );

      final emitted = <Uint8List>[];
      int chunkCount = 0;
      for (int offset = 0; offset < frame.length; offset += 20) {
        final end = offset + 20 < frame.length ? offset + 20 : frame.length;
        chunkCount++;
        emitted.addAll(assembler.feed(frame.sublist(offset, end)));
      }

      expect(chunkCount, greaterThan(25));
      expect(emitted, hasLength(1));
      expect(emitted.single, equals(frame));
      expect(assembler.bytesReceived, frame.length);
      expect(assembler.framesEmitted, 1);
      expect(assembler.resyncDrops, 0);
      expect(assembler.checksumErrors, 0);

      final parsed = parseMvaveFrame(emitted.single) as MvaveReadResponseFrame;
      expect(parsed.regionType, MvaveRegionType.usr);
      expect(parsed.address, MvaveAddress.nameTable);
      expect(parsed.data, equals(payload));
    });

    test('extracts multiple coalesced frames from a single notification', () {
      final assembler = MvaveRawFrameAssembler();
      final f1 = _buildQueryReplyFrame(name: 'IR-BOX_010');
      final f2 = buildRawMvaveFrameUnchecked(MvaveCommand.ack, const <int>[0x00]);
      final f3 = _buildReadReplyFrame(
        regionType: MvaveRegionType.dev,
        address: MvaveAddress.activeSlot,
        data: Uint8List.fromList(const <int>[0x04]),
      );

      final combined = Uint8List(f1.length + f2.length + f3.length);
      combined.setRange(0, f1.length, f1);
      combined.setRange(f1.length, f1.length + f2.length, f2);
      combined.setRange(f1.length + f2.length, combined.length, f3);

      final emitted = assembler.feed(combined);

      expect(emitted, hasLength(3));
      expect(emitted[0], equals(f1));
      expect(emitted[1], equals(f2));
      expect(emitted[2], equals(f3));
      expect(assembler.framesEmitted, 3);
      expect(assembler.resyncDrops, 0);
      expect(assembler.checksumErrors, 0);
    });

    test('drops leading garbage and stray zero bytes to resync on 00 59', () {
      final assembler = MvaveRawFrameAssembler();
      final frame = _buildQueryReplyFrame();
      final stream = <int>[
        0xAA,
        0xBB,
        0x00, // stray zero not followed by 0x59
        0x12,
        0x00, // stray zero right before valid 00 59
        ...frame,
      ];

      final emitted = assembler.feed(stream);

      expect(emitted, hasLength(1));
      expect(emitted.single, equals(frame));
      expect(assembler.framesEmitted, 1);
      expect(assembler.resyncDrops, 5);
      expect(assembler.checksumErrors, 0);
    });

    test('recovers from corrupt oversized length exceeding 16 KB safety cap', () {
      final assembler = MvaveRawFrameAssembler();
      final validFrame = _buildQueryReplyFrame();

      // Fake 00 59 header declaring bodyLen = 20,000 (> 16,384 B cap).
      final bogusHeader = <int>[0x00, 0x59, 0x23, 0x20, 0x4E, 0x00];
      final emitted = assembler.feed(<int>[...bogusHeader, ...validFrame]);

      expect(emitted, hasLength(1));
      expect(emitted.single, equals(validFrame));
      expect(assembler.framesEmitted, 1);
      expect(assembler.resyncDrops, bogusHeader.length);
      expect(assembler.checksumErrors, 0);
    });

    test('enforces 16 KB safety cap strictly (accepts <= 16384, rejects 16385)', () {
      final assembler = MvaveRawFrameAssembler();

      // 16384 - 7 = 16377 body bytes -> total frame length == 16384 (allowed).
      final maxBody = Uint8List(mvaveBleMaxFrameBytes - mvaveHeaderLength - 1);
      final maxFrame = buildRawMvaveFrameUnchecked(MvaveCommand.otherInfo, maxBody);
      expect(maxFrame.length, mvaveBleMaxFrameBytes);
      expect(assembler.feed(maxFrame), hasLength(1));

      // 16378 body bytes -> total frame length == 16385 (rejected as oversized).
      final overBody = Uint8List(mvaveBleMaxFrameBytes - mvaveHeaderLength);
      final overFrame = buildRawMvaveFrameUnchecked(MvaveCommand.otherInfo, overBody);
      expect(overFrame.length, mvaveBleMaxFrameBytes + 1);
      final trailingValid = _buildQueryReplyFrame();

      final emitted = assembler.feed(<int>[...overFrame, ...trailingValid]);
      expect(emitted, hasLength(1));
      expect(emitted.single, equals(trailingValid));
      expect(assembler.resyncDrops, greaterThan(0));
    });

    test('recovers from checksum error and resyncs to subsequent valid frame', () {
      final assembler = MvaveRawFrameAssembler();
      final corrupted = _buildQueryReplyFrame();
      corrupted[corrupted.length - 1] ^= 0xFF; // break checksum
      final valid = _buildQueryReplyFrame(name: 'IR-BOX_OK');

      final emitted = assembler.feed(<int>[...corrupted, ...valid]);

      expect(emitted, hasLength(1));
      expect(emitted.single, equals(valid));
      expect(assembler.checksumErrors, 1);
      expect(assembler.resyncDrops, corrupted.length);
      expect(assembler.framesEmitted, 1);
    });

    test('reset() clears buffered partial bytes and optionally clears counters', () {
      final assembler = MvaveRawFrameAssembler();
      final frame = _buildQueryReplyFrame();

      // Feed only half of a frame.
      expect(assembler.feed(frame.sublist(0, 10)), isEmpty);
      expect(assembler.bufferedBytes, 10);

      assembler.reset();
      expect(assembler.bufferedBytes, 0);
      expect(assembler.bytesReceived, 10);

      // Next complete frame parses cleanly without contamination.
      final emitted = assembler.feed(frame);
      expect(emitted, hasLength(1));
      expect(emitted.single, equals(frame));

      assembler.reset(clearCounters: true);
      expect(assembler.bytesReceived, 0);
      expect(assembler.framesEmitted, 0);
      expect(assembler.resyncDrops, 0);
      expect(assembler.checksumErrors, 0);
    });
  });

  group('Milestone 7B BLE Read-Only Allowlist & OTA UUID Denylist', () {
    test('permits 0x11 query and 0x23 READ frames only', () {
      expect(
        () => validateBleReadOnlyOutgoingRawFrame(buildMvaveQueryFrame()),
        returnsNormally,
      );
      expect(
        () => validateBleReadOnlyOutgoingRawFrame(
          buildMvaveReadFrame(
            regionType: MvaveRegionType.usr,
            address: MvaveAddress.nameTable,
            length: MvaveAddress.nameTableLength,
          ),
        ),
        returnsNormally,
      );
      expect(
        () => validateBleReadOnlyOutgoingRawFrame(
          buildMvaveReadFrame(
            regionType: MvaveRegionType.usr,
            address: MvaveAddress.rawFlashBase,
            length: 128,
          ),
        ),
        returnsNormally,
      );
    });

    test('rejects all 0x22 write, refresh, save, select, 0x21 erase, and 0x30 OTA frames', () {
      final ramWrite = buildMvaveWriteFrame(
        regionType: MvaveRegionType.usr,
        address: 0x0000,
        data: const <int>[0x41],
      );
      final refresh = buildMvaveWriteFrame(
        regionType: MvaveRegionType.usr,
        address: MvaveAddress.refresh,
        data: const <int>[MvaveRefreshMode.ir],
      );
      final save = buildMvaveWriteFrame(
        regionType: MvaveRegionType.usr,
        address: MvaveAddress.saveBase,
        data: const <int>[0x00],
      );
      final select = buildMvaveWriteFrame(
        regionType: MvaveRegionType.dev,
        address: MvaveAddress.selectBase,
        data: const <int>[0x00],
      );
      final erase = buildRawMvaveFrameUnchecked(MvaveCommand.erase, const <int>[]);
      final ota = buildRawMvaveFrameUnchecked(MvaveCommand.otaData, const <int>[0x01]);

      for (final forbidden in <Uint8List>[ramWrite, refresh, save, select, erase, ota]) {
        expect(
          () => validateBleReadOnlyOutgoingRawFrame(forbidden),
          throwsA(isA<MvaveSafetyException>()),
        );
      }
    });

    test('blocks all OTA UUIDs (ae00-ae02) and permits ae40-ae42', () {
      for (final otaUuid in const <String>[
        '0000ae00-0000-1000-8000-00805f9b34fb',
        '0000ae01-0000-1000-8000-00805f9b34fb',
        '0000ae02-0000-1000-8000-00805f9b34fb',
        'ae00',
        '0xAE01',
        'AE02',
      ]) {
        expect(
          () => validateBleDataUuid(otaUuid),
          throwsA(isA<MvaveSafetyException>()),
        );
      }

      for (final safeUuid in const <String>[
        MvaveSafetyGuard.bleDataServiceUuid,
        MvaveSafetyGuard.bleDataWriteCharUuid,
        MvaveSafetyGuard.bleDataNotifyCharUuid,
      ]) {
        expect(() => validateBleDataUuid(safeUuid), returnsNormally);
      }
    });
  });
}
