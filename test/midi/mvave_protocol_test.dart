import 'dart:math' as math;
import 'dart:typed_data';

import 'package:baffle/midi/midi_transport.dart';
import 'package:baffle/midi/mvave_protocol.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _hex(String s) {
  final cleaned = s.replaceAll(RegExp(r'\s+'), '');
  final out = Uint8List(cleaned.length ~/ 2);
  for (int i = 0; i < out.length; i++) {
    out[i] = int.parse(cleaned.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

void main() {
  group('M-Vave SysEx 8<->7-bit framing and live hardware vectors', () {
    test('query 0x11 frame packs 00 59 ... to F0 00 32 ... with trailing flush byte', () {
      final raw = buildMvaveQueryFrame();
      expect(raw, _hex('00 59 11 00 00 00 FF'));
      expect(mvaveChecksum(const <int>[]), 0xFF);

      final wire = wrapMvaveSysEx(raw);
      expect(wire, _hex('F0 00 32 45 00 00 00 40 7F 00 F7'));
      expect(unwrapMvaveSysEx(wire), raw);

      // Short form without trailing zero flush byte must also unwrap cleanly.
      final shortWire = _hex('F0 00 32 45 00 00 00 40 7F F7');
      expect(unwrapMvaveSysEx(shortWire), raw);
    });

    test('matches live 0x11 query reply vector (IR-BOX_010, 27-byte body -> cs 0x5E)', () {
      // Confirmed live on hardware and in protocol.md §17.1:
      // 16-byte NUL-padded "IR-BOX_010" + 11 zero bytes = 27-byte body.
      final body = Uint8List(27);
      const name = 'IR-BOX_010';
      for (int i = 0; i < name.length; i++) {
        body[i] = name.codeUnitAt(i);
      }
      expect(mvaveChecksum(body), 0x5E);

      final raw = buildRawMvaveFrameUnchecked(MvaveCommand.query, body);
      expect(raw.length, 34); // 6 header + 27 body + 1 checksum
      expect(raw.last, 0x5E);

      final wire = wrapMvaveDeviceReplySysEx(raw);
      expect(
        wire,
        _hex(
          'F0 00 32 45 58 01 00 40 24 52 5A 08 7A 04 6B 17 18 31 60 '
          '00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 40 17 F7',
        ),
      );

      final frame = decodeMvaveSysExFrame(wire);
      expect(frame, isA<MvaveQueryReplyFrame>());
      final reply = frame as MvaveQueryReplyFrame;
      expect(reply.deviceName, 'IR-BOX_010');
      expect(reply.body.length, 27);
      expect(reply.rest.length, 11);
      expect(reply.rest.every((b) => b == 0), isTrue);
    });

    test('matches live 0x23 active slot reply vector (wire 0x1B = display 28 -> cs 0xBF)', () {
      final req = buildMvaveReadFrame(
        regionType: MvaveRegionType.dev,
        address: MvaveAddress.activeSlot,
        length: 1,
      );
      expect(req, _hex('00 59 23 08 00 00 04 00 00 00 20 01 00 00 DA'));
      expect(
        wrapMvaveSysEx(req),
        _hex('F0 00 32 0D 41 00 00 00 02 00 00 00 00 12 00 00 00 5A 01 F7'),
      );

      // Active slot 0x1B (wire 27, display 28):
      // body = [04, 00, 00, 00, 20, 01, 00, 00, 1B], sum = 0x40, ~sum = 0xBF.
      final replyBody = _hex('04 00 00 00 20 01 00 00 1B');
      expect(mvaveChecksum(replyBody), 0xBF);

      final replyRaw = buildRawMvaveFrameUnchecked(MvaveCommand.read, replyBody);
      final wire = wrapMvaveDeviceReplySysEx(replyRaw);
      final parsed = decodeMvaveSysExFrame(wire);
      expect(parsed, isA<MvaveReadResponseFrame>());
      final readResp = parsed as MvaveReadResponseFrame;
      expect(readResp.regionType, MvaveRegionType.dev);
      expect(readResp.address, MvaveAddress.activeSlot);
      expect(readResp.length, 1);
      expect(readResp.data, <int>[0x1B]);
    });

    test('matches verified write, refresh, select, save, and ACK golden vectors', () {
      // Write volume 0x20 at type 5 0x2B
      final volWrite = buildMvaveWriteFrame(
        regionType: MvaveRegionType.usr,
        address: 0x002B,
        data: const <int>[0x20],
      );
      expect(volWrite, _hex('00 59 22 09 00 00 05 2B 00 00 00 01 00 00 20 AE'));
      expect(
        wrapMvaveSysEx(volWrite),
        _hex('F0 00 32 09 49 00 00 40 02 2B 00 00 00 10 00 00 00 20 5C 02 F7'),
      );

      // Refresh(3)
      final refresh3 = buildMvaveWriteFrame(
        regionType: MvaveRegionType.usr,
        address: MvaveAddress.refresh,
        data: const <int>[MvaveRefreshMode.volume],
      );
      expect(refresh3, _hex('00 59 22 09 00 00 05 00 00 00 A0 01 00 00 03 56'));
      expect(
        wrapMvaveSysEx(refresh3),
        _hex('F0 00 32 09 49 00 00 40 02 00 00 00 00 1A 00 00 00 03 2C 01 F7'),
      );

      // Select slot index 22 (display 23)
      final select22 = buildMvaveWriteFrame(
        regionType: MvaveRegionType.dev,
        address: MvaveAddress.selectBase + 22,
        data: const <int>[22],
      );
      expect(select22, _hex('00 59 22 09 00 00 04 16 00 00 E0 01 00 00 16 EE'));
      expect(
        wrapMvaveSysEx(select22),
        _hex('F0 00 32 09 49 00 00 00 02 16 00 00 00 1E 00 00 00 16 5C 03 F7'),
      );

      // Save slot index 31 (display 32)
      final save31 = buildMvaveWriteFrame(
        regionType: MvaveRegionType.usr,
        address: MvaveAddress.saveBase + 31,
        data: const <int>[0x00],
      );
      expect(save31, _hex('00 59 22 09 00 00 05 1F 00 00 F0 01 00 00 00 EA'));
      expect(
        wrapMvaveSysEx(save31),
        _hex('F0 00 32 09 49 00 00 40 02 1F 00 00 00 1F 00 00 00 00 54 03 F7'),
      );

      // ACK ok and ACK error
      final ackOk = decodeMvaveSysExFrame(
        _hex('F0 00 32 01 08 00 00 00 00 7F 01 F7'),
      );
      expect(ackOk, isA<MvaveAckFrame>());
      expect((ackOk as MvaveAckFrame).isOk, isTrue);

      final ackErr = decodeMvaveSysExFrame(
        _hex('F0 00 32 01 08 00 00 40 00 7E 01 F7'),
      );
      expect(ackErr, isA<MvaveAckFrame>());
      expect((ackErr as MvaveAckFrame).status, 1);
      expect(ackErr.isOk, isFalse);
    });

    test('8<->7-bit round-trip holds for lengths 0..300 and preserves 0x00 checksums', () {
      final rng = math.Random(0x4353);
      for (int n = 0; n <= 300; n++) {
        final raw = Uint8List.fromList(
          List<int>.generate(n, (_) => rng.nextInt(256)),
        );
        final packed = encode7Bit(raw, flushZero: true);
        expect(packed.length, n + (n ~/ 7) + 1);
        expect(packed.every((b) => b <= 0x7F), isTrue);
        expect(decode7Bit(packed), raw);

        final shortPacked = encode7Bit(raw, flushZero: false);
        expect(shortPacked.length, (8 * n + 6) ~/ 7);
        expect(decode7Bit(shortPacked), raw);
      }

      // Frame with checksum == 0x00 must survive unwrap without losing the checksum byte.
      final zeroCsReply = buildRawMvaveFrameUnchecked(
        MvaveCommand.read,
        _hex('04 00 00 00 20 01 00 00 DA'),
      );
      expect(zeroCsReply.last, 0x00);
      for (final flush in const <bool>[true, false]) {
        final wire = wrapMvaveDeviceReplySysEx(zeroCsReply, flushZero: flush);
        final parsed = decodeMvaveSysExFrame(wire);
        expect(parsed, isA<MvaveReadResponseFrame>());
        expect((parsed as MvaveReadResponseFrame).data, <int>[0xDA]);
      }
    });

    test('rejects bad checksum, truncated SysEx, 8-bit packed byte, and flags non-protocol messages', () {
      // Bad checksum
      final badCsRaw = _hex('00 59 11 00 00 00 FE');
      expect(
        () => parseMvaveFrame(badCsRaw),
        throwsA(isA<MvaveProtocolException>()),
      );

      // Truncated SysEx
      final volWire = wrapMvaveSysEx(
        buildMvaveWriteFrame(
          regionType: MvaveRegionType.usr,
          address: 0x002B,
          data: const <int>[0x20],
        ),
      );
      final truncated = Uint8List.fromList(<int>[
        ...volWire.sublist(0, volWire.length - 6),
        mvaveSysExEnd,
      ]);
      expect(
        () => unwrapMvaveSysEx(truncated),
        throwsA(isA<MvaveProtocolException>()),
      );

      // Missing F7 terminator
      expect(
        () => unwrapMvaveSysEx(volWire.sublist(0, volWire.length - 1)),
        throwsA(isA<MvaveProtocolException>()),
      );

      // Invalid 8-bit byte in packed payload
      expect(
        () => decode7Bit(Uint8List.fromList(<int>[0x00, 0x80])),
        throwsA(isA<MvaveProtocolException>()),
      );

      // Program Change (non-protocol MIDI)
      expect(
        () => unwrapMvaveSysEx(Uint8List.fromList(<int>[0xC0, 0x05])),
        throwsA(
          isA<MvaveProtocolException>()
              .having((e) => e.isNonProtocolMessage, 'isNonProtocolMessage', isTrue),
        ),
      );

      // Universal Device Inquiry F0 7E ... F7 (non-protocol SysEx)
      expect(
        () => unwrapMvaveSysEx(_hex('F0 7E 7F 06 01 F7')),
        throwsA(
          isA<MvaveProtocolException>()
              .having((e) => e.isNonProtocolMessage, 'isNonProtocolMessage', isTrue),
        ),
      );

      // SysExAssembler skips Program Change and real-time bytes while reassembling fragmented SysEx
      final assembler = MvaveSysExAssembler();
      final queryWire = wrapMvaveSysEx(buildMvaveQueryFrame());
      final stream = <int>[
        0xC0, 0x05, // Program Change ignored
        ...queryWire.sublist(0, 4),
        0xF8, // MIDI Clock real-time byte inside SysEx ignored
        ...queryWire.sublist(4),
        0xB0, 0x07, 0x64, // CC ignored
      ];
      final found = assembler.feed(stream);
      expect(found, <Uint8List>[queryWire]);
      expect(assembler.errors, isEmpty);
      expect(assembler.ignoredBytes, 5);
    });
  });

  group('M-Vave Hard Safety Guard', () {
    test('unconditionally refuses command 0x21 (ERASE) and 0x30 (OTA data)', () {
      final eraseRaw = buildRawMvaveFrameUnchecked(
        MvaveCommand.erase,
        _hex('05 00 00 00 70'),
      );
      expect(
        () => MvaveSafetyGuard.validateOutgoingRawFrame(eraseRaw),
        throwsA(isA<MvaveSafetyException>()),
      );
      expect(
        () => wrapMvaveSysEx(eraseRaw),
        throwsA(isA<MvaveSafetyException>()),
      );
      final eraseSysEx = wrapMvaveDeviceReplySysEx(eraseRaw);
      expect(
        () => MvaveSafetyGuard.validateOutgoingSysEx(eraseSysEx),
        throwsA(isA<MvaveSafetyException>()),
      );

      final otaDataRaw = buildRawMvaveFrameUnchecked(
        MvaveCommand.otaData,
        const <int>[0x00],
      );
      expect(
        () => MvaveSafetyGuard.validateOutgoingRawFrame(otaDataRaw),
        throwsA(isA<MvaveSafetyException>()),
      );
    });

    test('unconditionally refuses every write targeting 0x70000000-0x7FFFFFFF', () {
      final forbiddenTargets = <({int type, int addr, int len})>[
        (type: MvaveRegionType.usr, addr: 0x70000000, len: 1),
        (type: MvaveRegionType.usr, addr: 0x70000000, len: 173),
        (type: MvaveRegionType.usr, addr: 0x70000000 + 7 * 8192, len: 16),
        (type: MvaveRegionType.usr, addr: 0x7003F000, len: 1),
        (type: MvaveRegionType.usr, addr: 0x7003FFFF, len: 1),
        (type: MvaveRegionType.usr, addr: 0x7FFFFFFF, len: 1),
        (type: MvaveRegionType.usr, addr: 0x6FFFFFFF, len: 2), // crosses into 0x70000000
        (type: MvaveRegionType.dev, addr: 0x70000000, len: 1),
        (type: MvaveRegionType.nor, addr: 0x70000000, len: 1),
      ];

      for (final target in forbiddenTargets) {
        expect(
          () => buildMvaveWriteFrame(
            regionType: target.type,
            address: target.addr,
            data: Uint8List(target.len),
          ),
          throwsA(isA<MvaveSafetyException>()),
          reason:
              'Expected write to type=${target.type} addr=0x${target.addr.toRadixString(16)} to be refused',
        );
      }
    });

    test('permits read-only 0x23 reads in 0x70000000-0x7003FFFF up to 1,000 B', () {
      final readStart = buildMvaveReadFrame(
        regionType: MvaveRegionType.usr,
        address: MvaveAddress.rawFlashBase,
        length: 1000,
      );
      expect(wrapMvaveSysEx(readStart).first, mvaveSysExStart);

      final readEnd = buildMvaveReadFrame(
        regionType: MvaveRegionType.usr,
        address: MvaveAddress.rawFlashEndExclusive - 192,
        length: 192,
      );
      expect(wrapMvaveSysEx(readEnd).last, mvaveSysExEnd);

      // Refuses reading past 0x7003FFFF or > 1,000 B per request.
      expect(
        () => buildMvaveReadFrame(
          regionType: MvaveRegionType.usr,
          address: MvaveAddress.rawFlashBase,
          length: 1001,
        ),
        throwsA(isA<MvaveSafetyException>()),
      );
      expect(
        () => buildMvaveReadFrame(
          regionType: MvaveRegionType.usr,
          address: MvaveAddress.rawFlashEndExclusive - 10,
          length: 11,
        ),
        throwsA(isA<MvaveSafetyException>()),
      );
    });

    test('unconditionally refuses OTA SysEx F0 22 24 35 7F F7 and arbitrary SysEx', () {
      final otaSysEx = _hex('F0 22 24 35 7F F7');
      expect(MvaveSafetyGuard.isForbiddenOtaSysEx(otaSysEx), isTrue);
      expect(
        () => MvaveSafetyGuard.validateOutgoingSysEx(otaSysEx),
        throwsA(isA<MvaveSafetyException>()),
      );

      // Arbitrary non-M-Vave SysEx and Universal Device Inquiry rejected.
      expect(
        () => MvaveSafetyGuard.validateOutgoingSysEx(_hex('F0 7E 7F 06 01 F7')),
        throwsA(isA<MvaveSafetyException>()),
      );
      expect(
        () => MvaveSafetyGuard.validateOutgoingSysEx(_hex('F0 01 02 03 04 F7')),
        throwsA(isA<MvaveSafetyException>()),
      );

      // Chunked/offset name table reads and unmapped writes rejected.
      expect(
        () => buildMvaveReadFrame(
          regionType: MvaveRegionType.usr,
          address: MvaveAddress.nameTable,
          length: 128,
        ),
        throwsA(isA<MvaveSafetyException>()),
      );
      expect(
        () => buildMvaveReadFrame(
          regionType: MvaveRegionType.usr,
          address: MvaveAddress.nameTable + 128,
          length: 128,
        ),
        throwsA(isA<MvaveSafetyException>()),
      );
      expect(
        () => buildMvaveWriteFrame(
          regionType: MvaveRegionType.usr,
          address: MvaveAddress.nameTable,
          data: const <int>[0x00],
        ),
        throwsA(isA<MvaveSafetyException>()),
      );
    });

    test('flags and refuses BLE OTA UUIDs (ae00-ae02) while permitting data UUIDs (ae40-ae42)', () {
      const blocked = <String>[
        'ae00',
        'ae01',
        'ae02',
        'AE00',
        '0xae01',
        '0000ae00-0000-1000-8000-00805f9b34fb',
        '0000AE01-0000-1000-8000-00805F9B34FB',
        '0000ae02-0000-1000-8000-00805f9b34fb',
      ];
      for (final uuid in blocked) {
        expect(MvaveSafetyGuard.isForbiddenBleOtaUuid(uuid), isTrue);
        expect(
          () => MvaveSafetyGuard.validateBleUuid(uuid),
          throwsA(isA<MvaveSafetyException>()),
        );
      }

      expect(
        MvaveSafetyGuard.isForbiddenBleOtaUuid(MvaveSafetyGuard.bleDataServiceUuid),
        isFalse,
      );
      expect(
        () => MvaveSafetyGuard.validateBleUuid(MvaveSafetyGuard.bleDataWriteCharUuid),
        returnsNormally,
      );
      expect(
        () => MvaveSafetyGuard.validateBleUuid(MvaveSafetyGuard.bleDataNotifyCharUuid),
        returnsNormally,
      );
    });
  });

  group('MvavePortMatcher', () {
    const ports = <MidiPortInfo>[
      MidiPortInfo(id: '0', name: 'Midi Through Port-0', isInput: true, isOutput: true),
      MidiPortInfo(id: '1', name: 'USB-Midi 0', isInput: true, isOutput: false),
      MidiPortInfo(id: '2', name: 'Focusrite Scarlett MIDI', isInput: true, isOutput: true),
      MidiPortInfo(id: '3', name: 'SINCO MIDI 1', isInput: true, isOutput: true),
    ];

    test('identifies and prioritizes SINCO and USB-Midi ports over unrelated ports', () {
      expect(MvavePortMatcher.isLikelyMvavePortName('SINCO MIDI 1'), isTrue);
      expect(MvavePortMatcher.isLikelyMvavePortName('USB-Midi 0'), isTrue);
      expect(MvavePortMatcher.isLikelyMvavePortName('usb-midi 1'), isTrue);
      expect(MvavePortMatcher.isLikelyMvavePortName('Midi Through Port-0'), isFalse);

      final prioritized = MvavePortMatcher.prioritizePorts(ports);
      expect(prioritized.map((p) => p.name).toList(), <String>[
        'SINCO MIDI 1',
        'USB-Midi 0',
        'Midi Through Port-0',
        'Focusrite Scarlett MIDI',
      ]);

      expect(MvavePortMatcher.findRecommendedPort(ports)?.name, 'SINCO MIDI 1');
      expect(
        MvavePortMatcher.findRecommendedPort(ports.sublist(0, 3))?.name,
        'USB-Midi 0',
      );
      expect(
        MvavePortMatcher.findRecommendedPort(<MidiPortInfo>[ports[0], ports[2]]),
        isNull,
      );
    });

    test('honors explicit manual port selection even for non-hinted ports', () {
      expect(
        MvavePortMatcher.selectPort(ports, portIdOrName: '2')?.name,
        'Focusrite Scarlett MIDI',
      );
      expect(
        MvavePortMatcher.selectPort(ports, portIdOrName: 'scarlett')?.name,
        'Focusrite Scarlett MIDI',
      );
      expect(
        MvavePortMatcher.selectPort(ports)?.name,
        'SINCO MIDI 1',
      );
      expect(
        MvavePortMatcher.selectPort(ports, portIdOrName: 'nonexistent'),
        isNull,
      );
    });
  });
}

