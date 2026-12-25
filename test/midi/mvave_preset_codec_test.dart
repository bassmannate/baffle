import 'dart:typed_data';

import 'package:baffle/midi/mvave_preset_codec.dart';
import 'package:baffle/midi/mvave_protocol.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('MvavePresetBlock 8,192-byte codec', () {
    test('round-trip replaces only 2,048-sample IR while preserving all untouched bytes bit-identically', () {
      // Construct a realistic factory-style 8,192-byte preset with:
      // - post-NUL leftover bytes in name[17]
      // - cab_on = 0xFF (observed on factory slots 7, 25, 30)
      // - eq_on = 1, custom volume = 84 at 0x2B
      // - non-empty cab_name bytes
      // - custom 40-byte EQ block at 0x1C00 including reserved byte 0x1C15 = 0xFE
      // - 0xFF padding at 6188..7167 and 7208..8191 (plus a distinct sentinel byte
      //   inside each padding region to verify zero bytes are regenerated/overwritten).
      final original = Uint8List(MvavePresetLayout.presetLength)
        ..fillRange(0, MvavePresetLayout.presetLength, 0xFF);

      // Name "Factory Cab\0" + post-NUL leftovers
      final nameBytes = encodeMvaveNameField('Factory Cab');
      nameBytes[13] = 0x58; // leftover 'X' after NUL
      nameBytes[15] = 0x59; // leftover 'Y' after NUL
      original.setRange(0, 17, nameBytes);

      original[MvavePresetLayout.cabOnOffset] = 0xFF; // factory 0xFF quirk
      original[MvavePresetLayout.eqOnOffset] = 1;
      original.setRange(19, 24, MvavePresetLayout.patchMagic);
      original.setRange(24, 28, MvavePresetLayout.cabMagic);
      original.fillRange(28, 42, 0x00);
      original[28] = 0x41; // 'A' in cab_name
      original[MvavePresetLayout.cabTypeOffset] = MvavePresetLayout.cabTypeIr;
      original[MvavePresetLayout.volumeOffset] = 84;

      // Distinctive custom 40-byte EQ block at 0x1C00 (7168..7207)
      final customEq = Uint8List.fromList(
        List<int>.generate(40, (i) => (i * 7 + 3) & 0xFF),
      );
      customEq[21] = 0xFE; // reserved byte at 7189
      original.setRange(
        MvavePresetLayout.eqOffset,
        MvavePresetLayout.eqEndOffset,
        customEq,
      );

      // Sentinel bytes inside padding regions (otherwise 0xFF)
      original[6188] = 0xFF;
      original[6500] = 0xA5;
      original[7167] = 0xFF;
      original[7208] = 0xFF;
      original[7800] = 0x5A;
      original[8191] = 0xFF;

      final parsed = MvavePresetBlock.parse(original);
      expect(parsed.name, 'Factory Cab');
      expect(parsed.cabOnRaw, 0xFF);
      expect(parsed.isCabEnabled, isTrue);
      expect(parsed.eqOnRaw, 1);
      expect(parsed.isEqEnabled, isTrue);
      expect(parsed.volume, 84);
      expect(parsed.hasValidMagic, isTrue);
      expect(parsed.eq.rawBytes, customEq);
      expect(parsed.eq.reservedByte, 0xFE);

      // Build new 2,048-sample normalized IR
      final newSamples = Float64List(MvavePresetLayout.irSampleCount);
      newSamples[0] = 1.0; // max positive s24 (+8388607)
      newSamples[1] = -1.0; // min negative s24 (-8388608)
      newSamples[2] = 0.5;
      newSamples[3] = -0.25;
      newSamples[2047] = 0.125;

      final rebuilt = parsed.withIrSamplesNormalized(newSamples);
      final rebuiltBytes = rebuilt.rawBytes;
      expect(rebuiltBytes.length, MvavePresetLayout.presetLength);

      // Every byte BEFORE offset 44 (header, post-NUL leftovers, cab_on=0xFF,
      // eq_on=1, magic, cab_name, cab_type, volume=84) is bit-identical.
      expect(
        rebuiltBytes.sublist(0, MvavePresetLayout.irSamplesOffset),
        original.sublist(0, MvavePresetLayout.irSamplesOffset),
      );

      // Every byte FROM offset 6188 to 8191 (padding1, 40-byte EQ block,
      // padding2) is bit-identical.
      expect(
        rebuiltBytes.sublist(MvavePresetLayout.irEndOffset),
        original.sublist(MvavePresetLayout.irEndOffset),
      );
      expect(rebuilt.cabOnRaw, 0xFF);
      expect(rebuilt.eqOnRaw, 1);
      expect(rebuilt.volume, 84);
      expect(rebuilt.eq.rawBytes, customEq);

      // Verify exact 24-bit signed LE sample round-trip at offset 44.
      final decodedInt24 = rebuilt.extractIrSamplesInt24();
      expect(decodedInt24.length, 2048);
      expect(decodedInt24[0], 8388607);
      expect(decodedInt24[1], -8388608);
      expect(decodedInt24[2], 4194304);
      expect(decodedInt24[3], -2097152);
      expect(decodedInt24[2047], 1048576);

      // Verify little-endian byte order of sample 0 (+8388607 = 0x7FFFFF -> FF FF 7F)
      // and sample 1 (-8388608 = 0x800000 -> 00 00 80).
      expect(rebuiltBytes.sublist(44, 47), <int>[0xFF, 0xFF, 0x7F]);
      expect(rebuiltBytes.sublist(47, 50), <int>[0x00, 0x00, 0x80]);

      final decodedNorm = rebuilt.extractIrSamplesNormalized();
      expect(decodedNorm[0], closeTo(8388607 / 8388608.0, 1e-12));
      expect(decodedNorm[1], -1.0);
      expect(decodedNorm[2], 0.5);
      expect(decodedNorm[3], -0.25);
      expect(decodedNorm[2047], 0.125);
    });

    test('rejects wrong preset length, bad magic, or wrong IR sample count', () {
      expect(
        () => MvavePresetBlock.parse(Uint8List(8191)),
        throwsA(isA<MvaveProtocolException>()),
      );
      expect(
        () => MvavePresetBlock.parse(Uint8List(8192)),
        throwsA(isA<MvaveProtocolException>()),
      );

      final blank = MvavePresetBlock.createBlank(name: 'Test Cab');
      expect(
        () => blank.withIrSamplesNormalized(Float64List(1024)),
        throwsArgumentError,
      );
    });
  });

  group('544-byte name table parser and slot numbering', () {
    test('parses 32 slot names from a 544-byte buffer including leftovers and empty slots', () {
      final buffer = Uint8List(MvavePresetLayout.nameTableLength);

      // Slot 0: normal name with post-NUL leftover bytes
      final s0 = encodeMvaveNameField('TweedDeluxe');
      s0[14] = 0x5A; // leftover 'Z' after NUL
      buffer.setRange(0, 17, s0);

      // Slot 1: empty (all NULs) -> null
      // Slot 27 (display 28): max 16-char name
      final s27 = encodeMvaveNameField('Ampeg SVT 8x10 B');
      buffer.setRange(27 * 17, 28 * 17, s27);

      // Slot 31 (display 32): custom bass cab
      final s31 = encodeMvaveNameField('Work 4050 2 BASS');
      buffer.setRange(31 * 17, 32 * 17, s31);

      final names = parseMvaveNameTable(buffer);
      expect(names.length, 32);
      expect(names[0], 'TweedDeluxe');
      expect(names[1], isNull);
      expect(names[27], 'Ampeg SVT 8x10 B');
      expect(names[31], 'Work 4050 2 BASS');

      expect(
        () => parseMvaveNameTable(Uint8List(543)),
        throwsA(isA<MvaveProtocolException>()),
      );
    });

    test('converts wire slot 0..31 <-> display slot 01..32 accurately', () {
      expect(wireSlotToDisplay(0), 1);
      expect(wireSlotToDisplay(27), 28);
      expect(wireSlotToDisplay(31), 32);
      expect(formatDisplaySlot(0), '01');
      expect(formatDisplaySlot(27), '28');
      expect(formatDisplaySlot(31), '32');
      expect(displaySlotToWire(1), 0);
      expect(displaySlotToWire(28), 27);
      expect(displaySlotToWire(32), 31);
      expect(() => wireSlotToDisplay(-1), throwsRangeError);
      expect(() => wireSlotToDisplay(32), throwsRangeError);
      expect(() => displaySlotToWire(0), throwsRangeError);
      expect(() => displaySlotToWire(33), throwsRangeError);
    });
  });
}

