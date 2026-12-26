// Pure-Dart M-Vave IR Box 8,192-byte preset block and 544-byte name table codec.
//
// Preset layout specification derived from MIT-licensed mvave-irbox-tools
// (Copyright (c) 2026 Marco Jardim, https://github.com/marco-jardim/mvave-irbox-tools).

import 'dart:convert';
import 'dart:typed_data';

import '../dsp/wav_codec.dart';
import 'mvave_protocol.dart';

/// Byte layout constants for an 8,192-byte M-Vave IR Box preset block and the
/// 544-byte 32-slot name table.
abstract final class MvavePresetLayout {
  static const int slotCount = 32;
  static const int presetLength = 8192;

  static const int nameStride = 17;
  static const int nameMaxChars = 16;
  static const int nameTableLength = slotCount * nameStride; // 544

  static const int headerOffset = 0;
  static const int headerLength = 24;
  static const int cabOnOffset = 17; // 0x0011
  static const int eqOnOffset = 18; // 0x0012
  static const int patchMagicOffset = 19; // 0x0013
  static const List<int> patchMagic = <int>[0x70, 0x61, 0x74, 0x63, 0x68]; // "patch"

  static const int irBlockOffset = 24; // 0x0018
  static const List<int> cabMagic = <int>[0x43, 0x41, 0x42, 0x00]; // "CAB\0"
  static const int cabNameOffset = 28; // 0x001C
  static const int cabNameLength = 14;
  static const int cabTypeOffset = 42; // 0x002A
  static const int cabTypeIr = 0x02;
  static const int volumeOffset = 43; // 0x002B
  static const int volumeMax = 127;

  static const int irSamplesOffset = 44; // 0x002C
  static const int irSampleCount = 2048;
  static const int irSampleRate = 44100;
  static const int irByteLength = irSampleCount * Pcm24Codec.bytesPerSample; // 6144
  static const int irEndOffset = irSamplesOffset + irByteLength; // 6188 (0x182C)
  static const int irBlockLength = irEndOffset - irBlockOffset; // 6164

  /// First unused `0xFF` padding region (`6188..7167`, 980 bytes).
  static const int padding1Offset = irEndOffset; // 6188
  static const int padding1Length = eqOffset - padding1Offset; // 980

  /// 40-byte 9-band EQ block (`0x1C00`, offsets `7168..7207`).
  static const int eqOffset = 7168; // 0x1C00
  static const int eqLength = 40;
  static const int eqEndOffset = eqOffset + eqLength; // 7208 (0x1C28)
  static const int eqReservedOffset = eqOffset + 21; // 7189 (0x1C15)

  /// Second unused `0xFF` padding region (`7208..8191`, 984 bytes).
  static const int padding2Offset = eqEndOffset; // 7208
  static const int padding2Length = presetLength - padding2Offset; // 984
}

/// Validates a 0-based protocol wire slot index (`0..31`).
void validateWireSlotIndex(int wireSlot) {
  if (wireSlot < 0 || wireSlot >= MvavePresetLayout.slotCount) {
    throw RangeError.range(
      wireSlot,
      0,
      MvavePresetLayout.slotCount - 1,
      'wireSlot',
    );
  }
}

/// Converts a 0-based wire slot index (`0..31`) to a 1-based display slot (`1..32`).
int wireSlotToDisplay(int wireSlot) {
  validateWireSlotIndex(wireSlot);
  return wireSlot + 1;
}

/// Converts a 1-based display slot (`1..32`) to a 0-based wire slot index (`0..31`).
int displaySlotToWire(int displaySlot) {
  if (displaySlot < 1 || displaySlot > MvavePresetLayout.slotCount) {
    throw RangeError.range(
      displaySlot,
      1,
      MvavePresetLayout.slotCount,
      'displaySlot',
    );
  }
  return displaySlot - 1;
}

/// Formats a 0-based wire slot index (`0..31`) as two-digit display text (`01`..`32`).
String formatDisplaySlot(int wireSlot) {
  return wireSlotToDisplay(wireSlot).toString().padLeft(2, '0');
}

/// Decodes a NUL-terminated printable ASCII name field (up to first NUL).
/// Returns `null` when empty.
String? decodeMvaveNameField(Uint8List field) {
  final sb = StringBuffer();
  for (int i = 0; i < field.length; i++) {
    final b = field[i];
    if (b == 0) {
      break;
    }
    if (b >= 0x20 && b <= 0x7E) {
      sb.writeCharCode(b);
    }
  }
  final result = sb.toString();
  return result.isEmpty ? null : result;
}

/// Encodes a preset name into a 17-byte NUL-padded ASCII field (1..16 printable
/// ASCII characters `0x20..0x7E`).
Uint8List encodeMvaveNameField(String name) {
  if (name.isEmpty) {
    throw ArgumentError.value(name, 'name', 'Preset name must not be empty.');
  }
  if (name.length > MvavePresetLayout.nameMaxChars) {
    throw ArgumentError.value(
      name,
      'name',
      'Preset name must be at most ${MvavePresetLayout.nameMaxChars} characters.',
    );
  }
  final out = Uint8List(MvavePresetLayout.nameStride);
  for (int i = 0; i < name.length; i++) {
    final code = name.codeUnitAt(i);
    if (code < 0x20 || code > 0x7E) {
      throw ArgumentError.value(
        name,
        'name',
        'Preset name must contain printable ASCII (0x20..0x7E) only.',
      );
    }
    out[i] = code;
  }
  return out;
}

/// Parses the 544-byte M-Vave name table (32 × 17-byte NUL-terminated ASCII
/// entries, indexed by wire slot `0..31`).
List<String?> parseMvaveNameTable(Uint8List bytes) {
  if (bytes.length != MvavePresetLayout.nameTableLength) {
    throw MvaveProtocolException(
      'Name table must be exactly ${MvavePresetLayout.nameTableLength} bytes, '
      'got ${bytes.length}.',
    );
  }
  final names = <String?>[];
  for (int i = 0; i < MvavePresetLayout.slotCount; i++) {
    final start = i * MvavePresetLayout.nameStride;
    final slice = Uint8List.sublistView(
      bytes,
      start,
      start + MvavePresetLayout.nameStride,
    );
    names.add(decodeMvaveNameField(slice));
  }
  return List<String?>.unmodifiable(names);
}

/// Immutable parsed representation of the 40-byte 9-band EQ block at `0x1C00`.
///
/// Retains [rawBytes] verbatim (including the reserved byte at offset `+21` /
/// preset offset `7189`) so untouched EQ bytes round-trip bit-identically.
class MvaveEqBlock {
  MvaveEqBlock._({
    required Uint8List rawBytes,
    required this.bandEnable,
    required this.peakQRaw,
    required this.peakGainTenthsDb,
    required this.lowShelfGainTenthsDb,
    required this.highShelfGainTenthsDb,
    required this.reservedByte,
    required this.peakFreqHz,
    required this.lowShelfFreqHz,
    required this.highShelfFreqHz,
    required this.lpfFreqHz,
    required this.hpfFreqHz,
  }) : _rawBytes = Uint8List.fromList(rawBytes);

  /// Parses an exact 40-byte EQ block.
  factory MvaveEqBlock.parse(Uint8List bytes) {
    if (bytes.length != MvavePresetLayout.eqLength) {
      throw MvaveProtocolException(
        'EQ block must be ${MvavePresetLayout.eqLength} bytes, got ${bytes.length}.',
      );
    }
    return MvaveEqBlock._(
      rawBytes: bytes,
      bandEnable: List<int>.unmodifiable(bytes.sublist(0, 9)),
      peakQRaw: List<int>.unmodifiable(bytes.sublist(9, 14)),
      peakGainTenthsDb: List<int>.unmodifiable(
        <int>[for (int i = 14; i < 19; i++) _toInt8(bytes[i])],
      ),
      lowShelfGainTenthsDb: _toInt8(bytes[19]),
      highShelfGainTenthsDb: _toInt8(bytes[20]),
      reservedByte: bytes[21],
      peakFreqHz: List<int>.unmodifiable(
        <int>[for (int i = 0; i < 5; i++) _readUint16Le(bytes, 22 + 2 * i)],
      ),
      lowShelfFreqHz: _readUint16Le(bytes, 32),
      highShelfFreqHz: _readUint16Le(bytes, 34),
      lpfFreqHz: _readUint16Le(bytes, 36),
      hpfFreqHz: _readUint16Le(bytes, 38),
    );
  }

  /// Creates the factory-default 40-byte EQ block observed on IR-BOX_010.
  factory MvaveEqBlock.factoryDefault() {
    final buf = Uint8List(MvavePresetLayout.eqLength);
    // enable[0..8] = 0 (all disabled)
    // peak Q[0..4] = 5 (Q 0.5)
    for (int i = 9; i < 14; i++) {
      buf[i] = 5;
    }
    // gains[14..20] = 0
    buf[21] = 0xFF; // reserved byte observed as 0xFF
    const defaultPeakFreqs = <int>[100, 400, 1000, 2000, 4000];
    for (int i = 0; i < 5; i++) {
      _writeUint16Le(buf, 22 + 2 * i, defaultPeakFreqs[i]);
    }
    _writeUint16Le(buf, 32, 80); // low shelf
    _writeUint16Le(buf, 34, 12000); // high shelf
    _writeUint16Le(buf, 36, 18000); // LPF
    _writeUint16Le(buf, 38, 40); // HPF
    return MvaveEqBlock.parse(buf);
  }

  /// Encodes all 9 EQ bands into an exact 40-byte block matching the verified
  /// `0x1C00..0x1C27` hardware layout.
  ///
  /// Preserves [reservedByte] (`0x1C15`, observed `0xFF`) verbatim and clamps
  /// out-of-range values to verified hardware limits.
  factory MvaveEqBlock.encode({
    required List<int> bandEnable,
    required List<int> peakQRaw,
    required List<int> peakGainTenthsDb,
    required int lowShelfGainTenthsDb,
    required int highShelfGainTenthsDb,
    required int reservedByte,
    required List<int> peakFreqHz,
    required int lowShelfFreqHz,
    required int highShelfFreqHz,
    required int lpfFreqHz,
    required int hpfFreqHz,
  }) {
    if (bandEnable.length != 9) {
      throw ArgumentError.value(
        bandEnable.length,
        'bandEnable.length',
        'Expected 9 band enable flags.',
      );
    }
    if (peakQRaw.length != 5) {
      throw ArgumentError.value(
        peakQRaw.length,
        'peakQRaw.length',
        'Expected 5 peak Q values.',
      );
    }
    if (peakGainTenthsDb.length != 5) {
      throw ArgumentError.value(
        peakGainTenthsDb.length,
        'peakGainTenthsDb.length',
        'Expected 5 peak gain values.',
      );
    }
    if (peakFreqHz.length != 5) {
      throw ArgumentError.value(
        peakFreqHz.length,
        'peakFreqHz.length',
        'Expected 5 peak frequency values.',
      );
    }

    final buf = Uint8List(MvavePresetLayout.eqLength);
    for (int i = 0; i < 9; i++) {
      buf[i] = bandEnable[i] != 0 ? 1 : 0;
    }
    for (int i = 0; i < 5; i++) {
      buf[9 + i] = peakQRaw[i].clamp(1, 160);
    }
    for (int i = 0; i < 5; i++) {
      buf[14 + i] = peakGainTenthsDb[i].clamp(-120, 120) & 0xFF;
    }
    buf[19] = lowShelfGainTenthsDb.clamp(-120, 120) & 0xFF;
    buf[20] = highShelfGainTenthsDb.clamp(-120, 120) & 0xFF;
    buf[21] = reservedByte & 0xFF;
    for (int i = 0; i < 5; i++) {
      _writeUint16Le(buf, 22 + 2 * i, peakFreqHz[i].clamp(20, 20000));
    }
    _writeUint16Le(buf, 32, lowShelfFreqHz.clamp(20, 20000));
    _writeUint16Le(buf, 34, highShelfFreqHz.clamp(20, 20000));
    _writeUint16Le(buf, 36, lpfFreqHz.clamp(20, 20000));
    _writeUint16Le(buf, 38, hpfFreqHz.clamp(20, 20000));
    return MvaveEqBlock.parse(buf);
  }

  /// Returns a copy with specified fields updated while preserving
  /// [reservedByte] (`0x1C15`) and all untouched fields verbatim.
  MvaveEqBlock copyWith({
    List<int>? bandEnable,
    List<int>? peakQRaw,
    List<int>? peakGainTenthsDb,
    int? lowShelfGainTenthsDb,
    int? highShelfGainTenthsDb,
    List<int>? peakFreqHz,
    int? lowShelfFreqHz,
    int? highShelfFreqHz,
    int? lpfFreqHz,
    int? hpfFreqHz,
  }) {
    return MvaveEqBlock.encode(
      bandEnable: bandEnable ?? this.bandEnable,
      peakQRaw: peakQRaw ?? this.peakQRaw,
      peakGainTenthsDb: peakGainTenthsDb ?? this.peakGainTenthsDb,
      lowShelfGainTenthsDb: lowShelfGainTenthsDb ?? this.lowShelfGainTenthsDb,
      highShelfGainTenthsDb:
          highShelfGainTenthsDb ?? this.highShelfGainTenthsDb,
      reservedByte: reservedByte,
      peakFreqHz: peakFreqHz ?? this.peakFreqHz,
      lowShelfFreqHz: lowShelfFreqHz ?? this.lowShelfFreqHz,
      highShelfFreqHz: highShelfFreqHz ?? this.highShelfFreqHz,
      lpfFreqHz: lpfFreqHz ?? this.lpfFreqHz,
      hpfFreqHz: hpfFreqHz ?? this.hpfFreqHz,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! MvaveEqBlock) return false;
    for (int i = 0; i < _rawBytes.length; i++) {
      if (_rawBytes[i] != other._rawBytes[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(_rawBytes);

  final Uint8List _rawBytes;

  /// Copy of the exact 40-byte EQ payload.
  Uint8List get rawBytes => Uint8List.fromList(_rawBytes);

  /// 9 enable flags: `[hpf, lowShelf, peak1..5, highShelf, lpf]`.
  final List<int> bandEnable;

  /// 5 peak Q values in tenths (`1..160` -> `Q 0.1..16.0`).
  final List<int> peakQRaw;

  /// 5 peak gains in signed tenths of a dB (`-120..+120`).
  final List<int> peakGainTenthsDb;

  /// Low-shelf gain in signed tenths of a dB.
  final int lowShelfGainTenthsDb;

  /// High-shelf gain in signed tenths of a dB.
  final int highShelfGainTenthsDb;

  /// Reserved byte at `0x1C15` (preset offset `7189`, observed `0xFF`).
  final int reservedByte;

  /// 5 peak center frequencies in Hz.
  final List<int> peakFreqHz;
  final int lowShelfFreqHz;
  final int highShelfFreqHz;
  final int lpfFreqHz;
  final int hpfFreqHz;
}

/// Immutable 8,192-byte M-Vave IR Box preset block codec.
///
/// Always retains the full 8,192-byte buffer so rebuilding a preset with a new
/// IR preserves ALL untouched bytes verbatim — including `0xFF` padding at
/// `6188..7167` and `7208..8191`, occasional `cab_on = 0xFF` on factory slots,
/// post-NUL name leftovers, `cab_name`, `volume` at `0x2B`, and the 40-byte EQ
/// block at `0x1C00`.
class MvavePresetBlock {
  MvavePresetBlock._(Uint8List rawBytes)
      : _rawBytes = Uint8List.fromList(rawBytes),
        eq = MvaveEqBlock.parse(
          Uint8List.sublistView(
            rawBytes,
            MvavePresetLayout.eqOffset,
            MvavePresetLayout.eqEndOffset,
          ),
        );

  /// Parses an 8,192-byte raw preset block.
  ///
  /// When [validateMagic] is `true` (default), verifies `"patch"` at offset 19
  /// and `"CAB\0"` at offset 24.
  factory MvavePresetBlock.parse(
    Uint8List bytes, {
    bool validateMagic = true,
  }) {
    if (bytes.length != MvavePresetLayout.presetLength) {
      throw MvaveProtocolException(
        'Preset block must be exactly ${MvavePresetLayout.presetLength} bytes, '
        'got ${bytes.length}.',
      );
    }
    if (validateMagic) {
      if (!_matchesBytes(
        bytes,
        MvavePresetLayout.patchMagicOffset,
        MvavePresetLayout.patchMagic,
      )) {
        throw const MvaveProtocolException(
          'Preset block missing "patch" magic at offset 19.',
        );
      }
      if (!_matchesBytes(
        bytes,
        MvavePresetLayout.irBlockOffset,
        MvavePresetLayout.cabMagic,
      )) {
        throw const MvaveProtocolException(
          'Preset block missing "CAB\\0" magic at offset 24.',
        );
      }
    }
    return MvavePresetBlock._(bytes);
  }

  /// Creates a valid blank 8,192-byte preset block filled with `0xFF` in
  /// unused padding regions and factory-default EQ settings.
  factory MvavePresetBlock.createBlank({
    required String name,
    int cabOnRaw = 1,
    int eqOnRaw = 0,
    int volume = 100,
    List<double>? irSamplesNormalized,
    MvaveEqBlock? eqBlock,
  }) {
    if (cabOnRaw < 0 || cabOnRaw > 0xFF) {
      throw RangeError.range(cabOnRaw, 0, 0xFF, 'cabOnRaw');
    }
    if (eqOnRaw < 0 || eqOnRaw > 0xFF) {
      throw RangeError.range(eqOnRaw, 0, 0xFF, 'eqOnRaw');
    }
    if (volume < 0 || volume > MvavePresetLayout.volumeMax) {
      throw RangeError.range(volume, 0, MvavePresetLayout.volumeMax, 'volume');
    }

    final raw = Uint8List(MvavePresetLayout.presetLength)..fillRange(
      0,
      MvavePresetLayout.presetLength,
      0xFF,
    );

    // Header (0..23)
    raw.setRange(0, MvavePresetLayout.nameStride, encodeMvaveNameField(name));
    raw[MvavePresetLayout.cabOnOffset] = cabOnRaw;
    raw[MvavePresetLayout.eqOnOffset] = eqOnRaw;
    raw.setRange(
      MvavePresetLayout.patchMagicOffset,
      MvavePresetLayout.headerLength,
      MvavePresetLayout.patchMagic,
    );

    // CAB header (24..43)
    raw.setRange(
      MvavePresetLayout.irBlockOffset,
      MvavePresetLayout.irBlockOffset + MvavePresetLayout.cabMagic.length,
      MvavePresetLayout.cabMagic,
    );
    raw.fillRange(
      MvavePresetLayout.cabNameOffset,
      MvavePresetLayout.cabNameOffset + MvavePresetLayout.cabNameLength,
      0x00,
    );
    raw[MvavePresetLayout.cabTypeOffset] = MvavePresetLayout.cabTypeIr;
    raw[MvavePresetLayout.volumeOffset] = volume;

    // IR payload (44..6187)
    if (irSamplesNormalized != null) {
      if (irSamplesNormalized.length != MvavePresetLayout.irSampleCount) {
        throw ArgumentError.value(
          irSamplesNormalized.length,
          'irSamplesNormalized.length',
          'M-Vave IR must contain exactly ${MvavePresetLayout.irSampleCount} samples.',
        );
      }
      final pcm = Pcm24Codec.encodeNormalized(irSamplesNormalized);
      raw.setRange(
        MvavePresetLayout.irSamplesOffset,
        MvavePresetLayout.irEndOffset,
        pcm,
      );
    } else {
      raw.fillRange(
        MvavePresetLayout.irSamplesOffset,
        MvavePresetLayout.irEndOffset,
        0x00,
      );
    }

    // EQ block (7168..7207)
    final eq = eqBlock ?? MvaveEqBlock.factoryDefault();
    raw.setRange(
      MvavePresetLayout.eqOffset,
      MvavePresetLayout.eqEndOffset,
      eq.rawBytes,
    );

    return MvavePresetBlock._(raw);
  }

  final Uint8List _rawBytes;

  /// Parsed 40-byte EQ block at `0x1C00`.
  final MvaveEqBlock eq;

  /// Defensive copy of all 8,192 preset bytes.
  Uint8List get rawBytes => Uint8List.fromList(_rawBytes);

  /// 24-byte header (`0x0000..0x0017`: name, `cab_on`, `eq_on`, `"patch"`).
  Uint8List get headerBytes => Uint8List.fromList(
        _rawBytes.sublist(0, MvavePresetLayout.headerLength),
      );

  /// 6,164-byte IR block (`0x0018..0x182B`: CAB header including volume at
  /// `0x2B` + 2,048 signed 24-bit LE samples).
  Uint8List get irBlockBytes => Uint8List.fromList(
        _rawBytes.sublist(
          MvavePresetLayout.irBlockOffset,
          MvavePresetLayout.irEndOffset,
        ),
      );

  /// 6,144-byte raw 24-bit LE PCM IR sample payload (`44..6187`).
  Uint8List get irPcmBytes => Uint8List.fromList(
        _rawBytes.sublist(
          MvavePresetLayout.irSamplesOffset,
          MvavePresetLayout.irEndOffset,
        ),
      );

  /// 40-byte raw EQ block (`7168..7207`).
  Uint8List get eqBytes => eq.rawBytes;

  /// Untouched 17-byte raw name field (`0..16`, preserving any post-NUL bytes).
  Uint8List get rawNameField =>
      Uint8List.fromList(_rawBytes.sublist(0, MvavePresetLayout.nameStride));

  /// Decoded preset name (empty string if unset).
  String get name => decodeMvaveNameField(rawNameField) ?? '';

  /// Raw `cab_on` byte at `0x0011` (may be `0x00`, `0x01`, or `0xFF` on factory slots).
  int get cabOnRaw => _rawBytes[MvavePresetLayout.cabOnOffset];

  /// Non-zero `cab_on` indicates the cabinet IR is active.
  bool get isCabEnabled => cabOnRaw != 0;

  /// Raw `eq_on` byte at `0x0012`.
  int get eqOnRaw => _rawBytes[MvavePresetLayout.eqOnOffset];

  /// Non-zero `eq_on` indicates the 9-band EQ is active.
  bool get isEqEnabled => eqOnRaw != 0;

  /// True when `"patch"` magic is intact at offset 19.
  bool get hasPatchMagic => _matchesBytes(
        _rawBytes,
        MvavePresetLayout.patchMagicOffset,
        MvavePresetLayout.patchMagic,
      );

  /// True when `"CAB\0"` magic is intact at offset 24.
  bool get hasCabMagic => _matchesBytes(
        _rawBytes,
        MvavePresetLayout.irBlockOffset,
        MvavePresetLayout.cabMagic,
      );

  /// True when both `"patch"` and `"CAB\0"` markers are valid.
  bool get hasValidMagic => hasPatchMagic && hasCabMagic;

  /// Decoded 14-byte cab name field at offset 28 (empty string in factory slots).
  String get cabName =>
      decodeMvaveNameField(
        Uint8List.sublistView(
          _rawBytes,
          MvavePresetLayout.cabNameOffset,
          MvavePresetLayout.cabNameOffset + MvavePresetLayout.cabNameLength,
        ),
      ) ??
      '';

  /// Cab type byte at `0x002A` (`0x02` for IR).
  int get cabType => _rawBytes[MvavePresetLayout.cabTypeOffset];

  /// Preset volume/level byte at `0x002B` (`0..127`).
  int get volume => _rawBytes[MvavePresetLayout.volumeOffset];

  /// First unused padding slice (`6188..7167`, 980 bytes).
  Uint8List get padding1 => Uint8List.fromList(
        _rawBytes.sublist(
          MvavePresetLayout.padding1Offset,
          MvavePresetLayout.eqOffset,
        ),
      );

  /// Second unused padding slice (`7208..8191`, 984 bytes).
  Uint8List get padding2 => Uint8List.fromList(
        _rawBytes.sublist(
          MvavePresetLayout.padding2Offset,
          MvavePresetLayout.presetLength,
        ),
      );

  /// Decodes the 2,048-sample IR into normalized `Float64List` samples in
  /// `[-1.0, 1.0)` using the shared [Pcm24Codec] from `lib/dsp/wav_codec.dart`.
  Float64List extractIrSamplesNormalized() {
    return Pcm24Codec.decodeNormalized(
      Uint8List.sublistView(
        _rawBytes,
        MvavePresetLayout.irSamplesOffset,
        MvavePresetLayout.irEndOffset,
      ),
    );
  }

  /// Decodes the 2,048-sample IR into signed 24-bit integer values using
  /// [Pcm24Codec].
  Int32List extractIrSamplesInt24() {
    return Pcm24Codec.decodeInt24(
      Uint8List.sublistView(
        _rawBytes,
        MvavePresetLayout.irSamplesOffset,
        MvavePresetLayout.irEndOffset,
      ),
    );
  }

  /// Returns a rebuilt 8,192-byte preset block replacing only the 2,048-sample
  /// IR (and any explicitly supplied header/level overrides) while preserving
  /// EVERY untouched byte verbatim (`0xFF` padding, `cab_on = 0xFF`, `eq_on`,
  /// `volume`, `cab_name`, `cab_type`, and the 40-byte EQ block).
  MvavePresetBlock withIrSamplesNormalized(
    List<double> samples, {
    String? name,
    int? cabOnRaw,
    int? eqOnRaw,
    int? volume,
    String? cabName,
  }) {
    if (samples.length != MvavePresetLayout.irSampleCount) {
      throw ArgumentError.value(
        samples.length,
        'samples.length',
        'M-Vave IR requires exactly ${MvavePresetLayout.irSampleCount} samples.',
      );
    }
    return _withEncodedIrBytes(
      Pcm24Codec.encodeNormalized(samples),
      name: name,
      cabOnRaw: cabOnRaw,
      eqOnRaw: eqOnRaw,
      volume: volume,
      cabName: cabName,
    );
  }

  /// Same as [withIrSamplesNormalized], taking signed 24-bit integer samples.
  MvavePresetBlock withIrSamplesInt24(
    List<int> samples, {
    String? name,
    int? cabOnRaw,
    int? eqOnRaw,
    int? volume,
    String? cabName,
  }) {
    if (samples.length != MvavePresetLayout.irSampleCount) {
      throw ArgumentError.value(
        samples.length,
        'samples.length',
        'M-Vave IR requires exactly ${MvavePresetLayout.irSampleCount} samples.',
      );
    }
    return _withEncodedIrBytes(
      Pcm24Codec.encodeInt24(samples),
      name: name,
      cabOnRaw: cabOnRaw,
      eqOnRaw: eqOnRaw,
      volume: volume,
      cabName: cabName,
    );
  }

  /// Returns a rebuilt 8,192-byte preset block with updated header metadata
  /// while preserving IR samples, padding, volume, and EQ bit-identically.
  MvavePresetBlock withHeader({
    String? name,
    int? cabOnRaw,
    int? eqOnRaw,
  }) {
    final next = Uint8List.fromList(_rawBytes);
    if (name != null) {
      next.setRange(
        0,
        MvavePresetLayout.nameStride,
        encodeMvaveNameField(name),
      );
    }
    if (cabOnRaw != null) {
      if (cabOnRaw < 0 || cabOnRaw > 0xFF) {
        throw RangeError.range(cabOnRaw, 0, 0xFF, 'cabOnRaw');
      }
      next[MvavePresetLayout.cabOnOffset] = cabOnRaw;
    }
    if (eqOnRaw != null) {
      if (eqOnRaw < 0 || eqOnRaw > 0xFF) {
        throw RangeError.range(eqOnRaw, 0, 0xFF, 'eqOnRaw');
      }
      next[MvavePresetLayout.eqOnOffset] = eqOnRaw;
    }
    return MvavePresetBlock._(next);
  }

  /// Returns a rebuilt 8,192-byte preset block updating only the 40-byte EQ
  /// block at `0x1C00..0x1C27` (and optionally `eq_on` at `0x0012`) while
  /// preserving ALL other bytes verbatim (`name`, post-NUL leftovers, `cab_on`
  /// including `0xFF`, `"patch"`, `"CAB\0"`, `cab_name`, `cab_type`, `volume`,
  /// 6,144-byte IR payload, `padding1`, and `padding2`).
  MvavePresetBlock withEq({
    required MvaveEqBlock eqBlock,
    int? eqOnRaw,
  }) {
    final next = Uint8List.fromList(_rawBytes);
    next.setRange(
      MvavePresetLayout.eqOffset,
      MvavePresetLayout.eqEndOffset,
      eqBlock.rawBytes,
    );
    if (eqOnRaw != null) {
      if (eqOnRaw < 0 || eqOnRaw > 0xFF) {
        throw RangeError.range(eqOnRaw, 0, 0xFF, 'eqOnRaw');
      }
      next[MvavePresetLayout.eqOnOffset] = eqOnRaw;
    }
    return MvavePresetBlock._(next);
  }

  MvavePresetBlock _withEncodedIrBytes(
    Uint8List pcmBytes, {
    String? name,
    int? cabOnRaw,
    int? eqOnRaw,
    int? volume,
    String? cabName,
  }) {
    assert(pcmBytes.length == MvavePresetLayout.irByteLength);
    final next = Uint8List.fromList(_rawBytes);

    if (name != null) {
      next.setRange(
        0,
        MvavePresetLayout.nameStride,
        encodeMvaveNameField(name),
      );
    }
    if (cabOnRaw != null) {
      if (cabOnRaw < 0 || cabOnRaw > 0xFF) {
        throw RangeError.range(cabOnRaw, 0, 0xFF, 'cabOnRaw');
      }
      next[MvavePresetLayout.cabOnOffset] = cabOnRaw;
    }
    if (eqOnRaw != null) {
      if (eqOnRaw < 0 || eqOnRaw > 0xFF) {
        throw RangeError.range(eqOnRaw, 0, 0xFF, 'eqOnRaw');
      }
      next[MvavePresetLayout.eqOnOffset] = eqOnRaw;
    }
    if (cabName != null) {
      final encoded = ascii.encode(cabName);
      if (encoded.length > MvavePresetLayout.cabNameLength) {
        throw ArgumentError.value(
          cabName,
          'cabName',
          'Cab name must be at most ${MvavePresetLayout.cabNameLength} ASCII bytes.',
        );
      }
      next.fillRange(
        MvavePresetLayout.cabNameOffset,
        MvavePresetLayout.cabNameOffset + MvavePresetLayout.cabNameLength,
        0x00,
      );
      next.setRange(
        MvavePresetLayout.cabNameOffset,
        MvavePresetLayout.cabNameOffset + encoded.length,
        encoded,
      );
    }
    if (volume != null) {
      if (volume < 0 || volume > MvavePresetLayout.volumeMax) {
        throw RangeError.range(volume, 0, MvavePresetLayout.volumeMax, 'volume');
      }
      next[MvavePresetLayout.volumeOffset] = volume;
    }

    next.setRange(
      MvavePresetLayout.irSamplesOffset,
      MvavePresetLayout.irEndOffset,
      pcmBytes,
    );
    return MvavePresetBlock._(next);
  }
}

bool _matchesBytes(Uint8List data, int offset, List<int> expected) {
  if (offset + expected.length > data.length) {
    return false;
  }
  for (int i = 0; i < expected.length; i++) {
    if (data[offset + i] != expected[i]) {
      return false;
    }
  }
  return true;
}

int _toInt8(int b) => b >= 128 ? b - 256 : b;

int _readUint16Le(Uint8List bytes, int offset) =>
    bytes[offset] | (bytes[offset + 1] << 8);

void _writeUint16Le(Uint8List bytes, int offset, int value) {
  bytes[offset] = value & 0xFF;
  bytes[offset + 1] = (value >> 8) & 0xFF;
}

