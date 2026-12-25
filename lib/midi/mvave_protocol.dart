// Pure-Dart M-Vave IR Box USB-MIDI SysEx framing, 8<->7-bit codec, parsers,
// and hard safety guard.
//
// Protocol specification reference derived from MIT-licensed mvave-irbox-tools
// (Copyright (c) 2026 Marco Jardim, https://github.com/marco-jardim/mvave-irbox-tools)
// and verified against live M-Vave IR Box hardware (IR-BOX_010).

import 'dart:typed_data';

/// Sync header bytes starting every inner M-Vave frame (`00 59`).
const List<int> mvaveSyncBytes = <int>[0x00, 0x59];

/// Fixed header length: `sync(2) + cmd(1) + bodyLength(3 LE)`.
const int mvaveHeaderLength = 6;

/// MIDI SysEx start status byte.
const int mvaveSysExStart = 0xF0;

/// MIDI SysEx end status byte.
const int mvaveSysExEnd = 0xF7;

/// Maximum plausible incoming body length before treating framing as corrupt.
const int mvaveMaxBodyLength = 0x10000;

/// Protocol command opcodes.
abstract final class MvaveCommand {
  /// Device -> host ACK/status reply (`0x00`).
  static const int ack = 0x00;

  /// Host -> device name/version query (`0x11`), reply 27-byte body.
  static const int query = 0x11;

  /// Host -> device "other info" query (`0x12`), reply 6 zero bytes.
  static const int otherInfo = 0x12;

  /// Unused MIDI write command (`0x15`); refused by allowlist.
  static const int midiWrite = 0x15;

  /// FORBIDDEN flash erase command (`0x21`); unconditionally refused.
  static const int erase = 0x21;

  /// Host -> device memory/control write (`0x22`).
  static const int write = 0x22;

  /// Host -> device memory read (`0x23`).
  static const int read = 0x23;

  /// FORBIDDEN OTA firmware data command (`0x30`); unconditionally refused.
  static const int otaData = 0x30;
}

/// Memory region type bytes used in READ (`0x23`) and WRITE (`0x22`) frames.
abstract final class MvaveRegionType {
  static const int nor = 0;
  static const int nand = 1;
  static const int sd = 2;
  static const int eff = 3;

  /// Device control region (`type 4`): active slot read and slot select.
  static const int dev = 4;

  /// User preset region (`type 5`): working copy, name table, refresh, save,
  /// and read-only raw preset flash window.
  static const int usr = 5;

  static const int rsv1 = 6;
  static const int rsv2 = 7;
}

/// Verified M-Vave IR Box memory map and protocol limits.
abstract final class MvaveAddress {
  /// Number of preset slots (wire `0..31`, display `01..32`).
  static const int slotCount = 32;

  /// Size of one preset block in bytes (`8,192` / `0x2000`).
  static const int presetByteLength = 8192;

  /// Length of the 32-slot name table in bytes (`32 * 17 = 544`).
  static const int nameTableLength = 544;

  /// Length of the NUL-padded ASCII name field in a `0x11` query reply.
  static const int queryNameLength = 16;

  /// Maximum safe bytes per READ (`0x23`) request.
  static const int maxReadChunk = 1000;

  /// Safe bytes per WRITE (`0x22`) chunk frame.
  static const int writeChunkSize = 173;

  /// Type 4: active slot index (`0..31`), must be read with `length == 1`.
  static const int activeSlot = 0x20000000;

  /// Type 4: select slot `i` at `selectBase + i` with data `[i]`.
  static const int selectBase = 0xE0000000;

  /// Type 5: RAM working copy start (`0x0000`..`0x1FFF`).
  static const int workingCopyBase = 0x00000000;

  /// Type 5: 544-byte name table (MUST be read in a single 544-byte request).
  static const int nameTable = 0x80000000;

  /// Type 5: refresh/apply working copy edits (`data = [mode]`).
  static const int refresh = 0xA0000000;

  /// Type 5: persistent flash save (`saveBase + i`, `data = [0x00]`).
  static const int saveBase = 0xF0000000;

  /// Type 5: read-only raw preset flash start (`32 * 8192 = 262,144` bytes).
  static const int rawFlashBase = 0x70000000;

  /// Exclusive upper bound of readable raw preset flash (`0x70040000`).
  static const int rawFlashEndExclusive = rawFlashBase + slotCount * presetByteLength;

  /// Start of unconditionally write-forbidden flash range (`0x70000000`).
  static const int forbiddenFlashWriteStart = 0x70000000;

  /// Inclusive end of unconditionally write-forbidden flash range (`0x7FFFFFFF`).
  static const int forbiddenFlashWriteEnd = 0x7FFFFFFF;
}

/// Verified working-copy refresh modes sent to type 5 `0xA0000000`.
abstract final class MvaveRefreshMode {
  /// Apply IR samples, `cab_on`, and `eq_on`.
  static const int ir = 1;

  /// Apply EQ band parameters and enable flags (`0x1C00`..`0x1C27`).
  static const int eq = 2;

  /// Apply volume (`0x2B`).
  static const int volume = 3;

  static const Set<int> validModes = <int>{ir, eq, volume};
}

/// Base exception for malformed M-Vave protocol frames or SysEx payloads.
class MvaveProtocolException implements Exception {
  const MvaveProtocolException(
    this.message, {
    this.isNonProtocolMessage = false,
  });

  final String message;

  /// True when the message is a valid non-M-Vave MIDI/SysEx message (e.g.,
  /// Program Change or Universal Device Inquiry `F0 7E ...`) that callers may
  /// safely ignore while awaiting a protocol reply.
  final bool isNonProtocolMessage;

  @override
  String toString() => 'MvaveProtocolException: $message';
}

/// Exception thrown by [MvaveSafetyGuard] whenever a forbidden command,
/// address range, OTA sequence, BLE OTA UUID, or unvalidated SysEx is blocked.
class MvaveSafetyException implements Exception {
  const MvaveSafetyException(this.message);

  final String message;

  @override
  String toString() => 'MvaveSafetyException: $message';
}

/// Exception thrown when a persistent Save is attempted without a verified
/// 32-slot local backup receipt.
class MvaveBackupRequiredException extends MvaveSafetyException {
  const MvaveBackupRequiredException(super.message);

  @override
  String toString() => 'MvaveBackupRequiredException: $message';
}

/// Exception thrown when the device rejects a command or fails readback checks.
class MvaveDeviceException implements Exception {
  const MvaveDeviceException(this.message);

  final String message;

  @override
  String toString() => 'MvaveDeviceException: $message';
}

/// Exception thrown by MIDI transport failures.
class MvaveMidiException implements Exception {
  const MvaveMidiException(this.message);

  final String message;

  @override
  String toString() => 'MvaveMidiException: $message';
}

/// Exception thrown when awaiting a device reply exceeds its timeout.
class MvaveTimeoutException extends MvaveMidiException {
  const MvaveTimeoutException(super.message);

  @override
  String toString() => 'MvaveTimeoutException: $message';
}

/// Exception thrown when a user cancels a multi-slot M-Vave backup between slots.
class MvaveBackupCancelledException extends MvaveMidiException {
  const MvaveBackupCancelledException([
    super.message = '32-slot M-Vave backup cancelled by user.',
  ]);

  @override
  String toString() => 'MvaveBackupCancelledException: $message';
}

/// Hard, non-bypassable safety guard enforced inside the serializer and client
/// layers for all outgoing M-Vave frames, SysEx messages, and BLE UUID checks.
abstract final class MvaveSafetyGuard {
  /// Forbidden USB-MIDI OTA upgrade reboot SysEx (`F0 22 24 35 7F F7`).
  static const List<int> forbiddenOtaSysEx = <int>[
    0xF0,
    0x22,
    0x24,
    0x35,
    0x7F,
    0xF7,
  ];

  /// Forbidden BLE OTA GATT UUIDs (SincoOTA / JieLi `jl_bt_ota`).
  static const String bleOtaServiceUuid =
      '0000ae00-0000-1000-8000-00805f9b34fb';
  static const String bleOtaWriteCharUuid =
      '0000ae01-0000-1000-8000-00805f9b34fb';
  static const String bleOtaNotifyCharUuid =
      '0000ae02-0000-1000-8000-00805f9b34fb';

  /// Short 16-bit BLE OTA UUID identifiers (`ae00`–`ae02`).
  static const Set<String> forbiddenBleOtaShortUuids = <String>{
    'ae00',
    'ae01',
    'ae02',
  };

  /// Safe BLE data service/characteristic UUIDs (reference only; BLE deferred).
  static const String bleDataServiceUuid =
      '0000ae40-0000-1000-8000-00805f9b34fb';
  static const String bleDataWriteCharUuid =
      '0000ae41-0000-1000-8000-00805f9b34fb';
  static const String bleDataNotifyCharUuid =
      '0000ae42-0000-1000-8000-00805f9b34fb';

  /// Returns true if [sysex] matches the forbidden OTA reboot SysEx.
  static bool isForbiddenOtaSysEx(List<int> sysex) {
    if (sysex.length != forbiddenOtaSysEx.length) {
      return false;
    }
    for (int i = 0; i < forbiddenOtaSysEx.length; i++) {
      if ((sysex[i] & 0xFF) != forbiddenOtaSysEx[i]) {
        return false;
      }
    }
    return true;
  }

  /// Returns true if [uuid] refers to any forbidden BLE OTA UUID (`ae00`–`ae02`),
  /// supporting both 16-bit (`ae00`, `0xAE01`) and 128-bit UUID strings.
  static bool isForbiddenBleOtaUuid(String uuid) {
    final normalized = uuid.trim().toLowerCase();
    final strippedPrefix = normalized.startsWith('0x')
        ? normalized.substring(2)
        : normalized;
    if (forbiddenBleOtaShortUuids.contains(strippedPrefix)) {
      return true;
    }
    for (final shortId in forbiddenBleOtaShortUuids) {
      if (strippedPrefix == '0000$shortId' ||
          strippedPrefix.startsWith('0000$shortId-')) {
        return true;
      }
    }
    return false;
  }

  /// Unconditionally throws [MvaveSafetyException] if [uuid] matches a
  /// forbidden BLE OTA UUID (`ae00`–`ae02`).
  static void validateBleUuid(String uuid) {
    if (isForbiddenBleOtaUuid(uuid)) {
      throw MvaveSafetyException(
        'Refusing forbidden BLE OTA UUID "$uuid" (ae00-ae02 are blocked).',
      );
    }
  }

  /// Returns true if any byte in `[address, address + length - 1]` intersects
  /// the forbidden flash write range `0x70000000`–`0x7FFFFFFF`.
  static bool intersectsForbiddenFlashWriteRange(int address, int length) {
    if (length <= 0) {
      return address >= MvaveAddress.forbiddenFlashWriteStart &&
          address <= MvaveAddress.forbiddenFlashWriteEnd;
    }
    final endInclusive = address + length - 1;
    return address <= MvaveAddress.forbiddenFlashWriteEnd &&
        endInclusive >= MvaveAddress.forbiddenFlashWriteStart;
  }

  /// Validates a READ (`0x23`) target against verified safe read regions.
  static void validateReadTarget({
    required int regionType,
    required int address,
    required int length,
  }) {
    if (regionType < 0 || regionType > 0xFF) {
      throw MvaveSafetyException('Invalid read region type: $regionType.');
    }
    if (address < 0 || address > 0xFFFFFFFF) {
      throw MvaveSafetyException(
        'Invalid read address: 0x${address.toRadixString(16)}.',
      );
    }
    if (length < 1 || length > 0xFFFFFF) {
      throw MvaveSafetyException('Invalid read length: $length.');
    }

    if (regionType == MvaveRegionType.dev) {
      if (address == MvaveAddress.activeSlot && length == 1) {
        return;
      }
      throw MvaveSafetyException(
        'Refusing unvalidated type 4 read at 0x${_hex32(address)} (len=$length).',
      );
    }

    if (regionType == MvaveRegionType.usr) {
      // Name table: must be a single exact 544-byte request at 0x80000000.
      if (address == MvaveAddress.nameTable) {
        if (length == MvaveAddress.nameTableLength) {
          return;
        }
        throw MvaveSafetyException(
          'Refusing name-table read with length $length: must be a single '
          '${MvaveAddress.nameTableLength}-byte request at 0x80000000.',
        );
      }

      // RAM working copy: 0x0000..0x1FFF, max 1000 bytes, never cross 8192.
      if (address >= MvaveAddress.workingCopyBase &&
          address < MvaveAddress.presetByteLength) {
        if (length > MvaveAddress.maxReadChunk) {
          throw MvaveSafetyException(
            'Refusing working-copy read of $length bytes '
            '(max ${MvaveAddress.maxReadChunk} bytes per request).',
          );
        }
        if (address + length > MvaveAddress.presetByteLength) {
          throw MvaveSafetyException(
            'Refusing working-copy read crossing preset boundary 8192 '
            '(addr=0x${_hex32(address)}, len=$length).',
          );
        }
        return;
      }

      // Raw preset flash: strictly READ-ONLY window 0x70000000..0x7003FFFF.
      if (address >= MvaveAddress.rawFlashBase &&
          address < MvaveAddress.rawFlashEndExclusive) {
        if (length > MvaveAddress.maxReadChunk) {
          throw MvaveSafetyException(
            'Refusing raw flash read of $length bytes '
            '(max ${MvaveAddress.maxReadChunk} bytes per request).',
          );
        }
        if (address + length > MvaveAddress.rawFlashEndExclusive) {
          throw MvaveSafetyException(
            'Refusing raw flash read past 0x7003FFFF '
            '(addr=0x${_hex32(address)}, len=$length).',
          );
        }
        return;
      }
    }

    throw MvaveSafetyException(
      'Refusing unvalidated read of type $regionType at 0x${_hex32(address)} '
      '(len=$length).',
    );
  }

  /// Validates a WRITE (`0x22`) target against the strict safe allowlist.
  static void validateWriteTarget({
    required int regionType,
    required int address,
    required List<int> data,
  }) {
    if (data.isEmpty) {
      throw const MvaveSafetyException('Refusing empty write payload.');
    }
    if (regionType < 0 || regionType > 0xFF) {
      throw MvaveSafetyException('Invalid write region type: $regionType.');
    }
    if (address < 0 || address > 0xFFFFFFFF) {
      throw MvaveSafetyException(
        'Invalid write address: 0x${address.toRadixString(16)}.',
      );
    }

    // Hard refusal: NEVER write anywhere in 0x70000000-0x7FFFFFFF.
    if (intersectsForbiddenFlashWriteRange(address, data.length)) {
      throw MvaveSafetyException(
        'Refusing forbidden write to flash range 0x70000000-0x7FFFFFFF '
        '(type=$regionType, addr=0x${_hex32(address)}, len=${data.length}).',
      );
    }

    if (data.length > MvaveAddress.writeChunkSize) {
      throw MvaveSafetyException(
        'Refusing write frame of ${data.length} bytes '
        '(max ${MvaveAddress.writeChunkSize} bytes per write frame).',
      );
    }

    if (regionType == MvaveRegionType.dev) {
      final slotIndex = address - MvaveAddress.selectBase;
      if (slotIndex >= 0 &&
          slotIndex < MvaveAddress.slotCount &&
          data.length == 1 &&
          (data[0] & 0xFF) == slotIndex) {
        return;
      }
      throw MvaveSafetyException(
        'Refusing unvalidated type 4 write at 0x${_hex32(address)} '
        '(len=${data.length}).',
      );
    }

    if (regionType == MvaveRegionType.usr) {
      // RAM working copy (0x0000..0x1FFF).
      if (address >= MvaveAddress.workingCopyBase &&
          address + data.length <= MvaveAddress.presetByteLength) {
        return;
      }

      // Refresh / apply (0xA0000000, mode 1/2/3).
      if (address == MvaveAddress.refresh &&
          data.length == 1 &&
          MvaveRefreshMode.validModes.contains(data[0] & 0xFF)) {
        return;
      }

      // Persistent save (0xF0000000 + slot 0..31, data = [0x00]).
      final saveSlot = address - MvaveAddress.saveBase;
      if (saveSlot >= 0 &&
          saveSlot < MvaveAddress.slotCount &&
          data.length == 1 &&
          (data[0] & 0xFF) == 0x00) {
        return;
      }
    }

    throw MvaveSafetyException(
      'Refusing unvalidated write to type $regionType at 0x${_hex32(address)} '
      '(len=${data.length}).',
    );
  }

  /// Validates an outgoing raw `00 59` frame before SysEx wrapping or send.
  static void validateOutgoingRawFrame(Uint8List rawFrame) {
    if (rawFrame.length < mvaveHeaderLength + 1) {
      throw MvaveSafetyException(
        'Refusing truncated outgoing frame (${rawFrame.length} bytes).',
      );
    }
    if (rawFrame[0] != mvaveSyncBytes[0] || rawFrame[1] != mvaveSyncBytes[1]) {
      throw const MvaveSafetyException(
        'Refusing outgoing frame without M-Vave 00 59 sync header.',
      );
    }

    final cmd = rawFrame[2];
    if (cmd == MvaveCommand.erase) {
      throw const MvaveSafetyException(
        'Refusing forbidden ERASE command (0x21).',
      );
    }
    if (cmd == MvaveCommand.otaData) {
      throw const MvaveSafetyException(
        'Refusing forbidden OTA data command (0x30).',
      );
    }

    final bodyLen = _readUint24Le(rawFrame, 3);
    final expectedTotal = mvaveHeaderLength + bodyLen + 1;
    if (rawFrame.length != expectedTotal) {
      throw MvaveSafetyException(
        'Refusing outgoing frame with length mismatch '
        '(declared $expectedTotal bytes, got ${rawFrame.length}).',
      );
    }

    final body = Uint8List.sublistView(
      rawFrame,
      mvaveHeaderLength,
      rawFrame.length - 1,
    );
    final expectedChecksum = mvaveChecksum(body);
    if (rawFrame.last != expectedChecksum) {
      throw MvaveSafetyException(
        'Refusing outgoing frame with invalid checksum '
        '(expected 0x${_hex8(expectedChecksum)}, got 0x${_hex8(rawFrame.last)}).',
      );
    }

    switch (cmd) {
      case MvaveCommand.query:
        if (bodyLen != 0) {
          throw MvaveSafetyException(
            'Refusing 0x11 query frame with non-empty body ($bodyLen bytes).',
          );
        }
        return;

      case MvaveCommand.read:
        if (bodyLen != 8) {
          throw MvaveSafetyException(
            'Refusing 0x23 read frame with invalid body length $bodyLen (expected 8).',
          );
        }
        final regionType = body[0];
        final address = _readUint32Le(body, 1);
        final length = _readUint24Le(body, 5);
        validateReadTarget(
          regionType: regionType,
          address: address,
          length: length,
        );
        return;

      case MvaveCommand.write:
        if (bodyLen < 9) {
          throw MvaveSafetyException(
            'Refusing 0x22 write frame with too-short body ($bodyLen bytes).',
          );
        }
        final regionType = body[0];
        final address = _readUint32Le(body, 1);
        final declaredLen = _readUint24Le(body, 5);
        final data = Uint8List.sublistView(body, 8);
        if (declaredLen != data.length) {
          throw MvaveSafetyException(
            'Refusing 0x22 write frame with mismatched data length '
            '(declared $declaredLen, actual ${data.length}).',
          );
        }
        validateWriteTarget(
          regionType: regionType,
          address: address,
          data: data,
        );
        return;

      default:
        throw MvaveSafetyException(
          'Refusing outgoing command 0x${_hex8(cmd)} outside safe allowlist.',
        );
    }
  }

  /// Validates an outgoing wire SysEx message (`F0 ... F7`) before sending.
  ///
  /// Unconditionally blocks OTA SysEx (`F0 22 24 35 7F F7`), arbitrary
  /// unvalidated SysEx, `0x21` erase frames, and `0x7xxxxxxx` writes.
  static void validateOutgoingSysEx(Uint8List sysex) {
    if (isForbiddenOtaSysEx(sysex)) {
      throw const MvaveSafetyException(
        'Refusing forbidden OTA reboot SysEx (F0 22 24 35 7F F7).',
      );
    }
    if (sysex.length < 2 ||
        sysex.first != mvaveSysExStart ||
        sysex.last != mvaveSysExEnd) {
      throw const MvaveSafetyException(
        'Refusing outgoing message that is not a complete F0...F7 SysEx frame.',
      );
    }

    final Uint8List raw;
    try {
      raw = unwrapMvaveSysEx(sysex);
    } on MvaveProtocolException catch (e) {
      throw MvaveSafetyException(
        'Refusing arbitrary or malformed outgoing SysEx: ${e.message}',
      );
    }
    validateOutgoingRawFrame(raw);
  }
}

/// Computes the M-Vave inverted 8-bit checksum `(~sum(body)) & 0xFF`.
///
/// An empty body yields `0xFF`. Header bytes (`00 59 <cmd> <len:3>`) are
/// excluded.
int mvaveChecksum(List<int> body) {
  int sum = 0;
  for (int i = 0; i < body.length; i++) {
    sum += body[i] & 0xFF;
  }
  return (~sum) & 0xFF;
}

/// Packs 8-bit raw bytes into an LSB-first continuous 7-bit bitstream.
///
/// With [flushZero] set to `true` (default, matching real IR Box hardware), a
/// trailing flush byte is always emitted so `n` bytes encode to
/// `n + (n ~/ 7) + 1` bytes.
Uint8List encode7Bit(Uint8List raw, {bool flushZero = true}) {
  final out = BytesBuilder(copy: false);
  int accum = 0;
  int nbits = 0;
  for (int i = 0; i < raw.length; i++) {
    accum |= (raw[i] & 0xFF) << nbits;
    nbits += 8;
    while (nbits >= 7) {
      out.addByte(accum & 0x7F);
      accum >>= 7;
      nbits -= 7;
    }
  }
  if (nbits > 0 || flushZero) {
    out.addByte(accum & 0x7F);
  }
  return out.takeBytes();
}

/// Unpacks an LSB-first 7-bit bitstream back into 8-bit bytes.
///
/// Emits exactly `(7 * packed.length) ~/ 8` bytes without stripping trailing
/// `0x00` bytes (preserving valid frames whose checksum is `0x00`).
Uint8List decode7Bit(Uint8List packed) {
  final nRaw = (7 * packed.length) ~/ 8;
  final out = Uint8List(nRaw);
  int accum = 0;
  int nbits = 0;
  int outIndex = 0;
  for (int i = 0; i < packed.length; i++) {
    final s = packed[i];
    if (s > 0x7F) {
      throw MvaveProtocolException(
        'Packed 7-bit SysEx byte at index $i is 0x${_hex8(s)} (> 0x7F).',
      );
    }
    accum |= s << nbits;
    nbits += 7;
    if (nbits >= 8) {
      out[outIndex++] = accum & 0xFF;
      accum >>= 8;
      nbits -= 8;
    }
  }
  return out;
}

/// Returns the announced total length (`6 + bodyLen + 1`) of a raw `00 59`
/// frame, or `null` if [raw] does not begin with a complete `00 59` header.
int? mvaveFrameLength(Uint8List raw) {
  if (raw.length < mvaveHeaderLength ||
      raw[0] != mvaveSyncBytes[0] ||
      raw[1] != mvaveSyncBytes[1]) {
    return null;
  }
  return mvaveHeaderLength + _readUint24Le(raw, 3) + 1;
}

/// Wraps a raw `00 59` frame in USB-MIDI SysEx (`F0 <encode7Bit(raw)> F7`)
/// after enforcing [MvaveSafetyGuard.validateOutgoingRawFrame].
Uint8List wrapMvaveSysEx(Uint8List rawFrame, {bool flushZero = true}) {
  MvaveSafetyGuard.validateOutgoingRawFrame(rawFrame);
  final packed = encode7Bit(rawFrame, flushZero: flushZero);
  final out = Uint8List(packed.length + 2);
  out[0] = mvaveSysExStart;
  out.setRange(1, 1 + packed.length, packed);
  out[out.length - 1] = mvaveSysExEnd;
  return out;
}

/// Wraps an arbitrary raw frame in SysEx **for test fixtures / simulated device
/// responses only** (e.g., building device-to-host ACK or READ reply frames).
///
/// Never call this on the host-to-device transmit path; host transmissions must
/// use [wrapMvaveSysEx] and [MvaveSafetyGuard].
Uint8List wrapMvaveDeviceReplySysEx(
  Uint8List rawReplyFrame, {
  bool flushZero = true,
}) {
  final packed = encode7Bit(rawReplyFrame, flushZero: flushZero);
  final out = Uint8List(packed.length + 2);
  out[0] = mvaveSysExStart;
  out.setRange(1, 1 + packed.length, packed);
  out[out.length - 1] = mvaveSysExEnd;
  return out;
}

/// Returns true if [message] is a Universal Device Inquiry / Non-Realtime
/// SysEx (`F0 7E ... F7`).
bool isUniversalDeviceInquirySysEx(Uint8List message) {
  return message.length >= 3 &&
      message.first == mvaveSysExStart &&
      message.last == mvaveSysExEnd &&
      message[1] == 0x7E;
}

/// Unwraps a complete USB-MIDI SysEx (`F0 ... F7`) into a trimmed raw `00 59`
/// frame.
///
/// Accepts payloads both with and without the trailing zero flush byte. Throws
/// [MvaveProtocolException] for non-SysEx messages, Universal Device Inquiry
/// (`F0 7E ...`), non-M-Vave SysEx, truncated frames, or trailing garbage.
Uint8List unwrapMvaveSysEx(Uint8List sysex) {
  if (sysex.isEmpty) {
    throw const MvaveProtocolException(
      'Empty MIDI message.',
      isNonProtocolMessage: true,
    );
  }
  if (sysex.first != mvaveSysExStart) {
    throw MvaveProtocolException(
      'Non-SysEx MIDI message (status 0x${_hex8(sysex.first)}).',
      isNonProtocolMessage: true,
    );
  }
  if (sysex.length < 2 || sysex.last != mvaveSysExEnd) {
    throw const MvaveProtocolException(
      'Incomplete or unterminated SysEx message (missing F7 terminator).',
    );
  }
  if (isUniversalDeviceInquirySysEx(sysex)) {
    throw const MvaveProtocolException(
      'Non-M-Vave Universal Non-Realtime / Device Inquiry SysEx (F0 7E ...).',
      isNonProtocolMessage: true,
    );
  }

  final payload = Uint8List.sublistView(sysex, 1, sysex.length - 1);
  final decoded = decode7Bit(payload);
  if (decoded.length < mvaveHeaderLength) {
    throw MvaveProtocolException(
      'Decoded SysEx too short for M-Vave header (${decoded.length} bytes).',
    );
  }
  if (decoded[0] != mvaveSyncBytes[0] || decoded[1] != mvaveSyncBytes[1]) {
    throw const MvaveProtocolException(
      'SysEx payload does not begin with M-Vave 00 59 sync header.',
      isNonProtocolMessage: true,
    );
  }

  final bodyLen = _readUint24Le(decoded, 3);
  if (bodyLen > mvaveMaxBodyLength) {
    throw MvaveProtocolException(
      'Implausible M-Vave frame body length: $bodyLen.',
    );
  }
  final expectedLen = mvaveHeaderLength + bodyLen + 1;
  if (decoded.length < expectedLen) {
    throw MvaveProtocolException(
      'Truncated M-Vave frame: header announces $expectedLen bytes, '
      'decoded ${decoded.length}.',
    );
  }
  for (int i = expectedLen; i < decoded.length; i++) {
    if (decoded[i] != 0x00) {
      throw MvaveProtocolException(
        'Unexpected non-zero trailing byte 0x${_hex8(decoded[i])} '
        'after M-Vave frame end at index $i.',
      );
    }
  }
  return Uint8List.fromList(decoded.sublist(0, expectedLen));
}

/// Builds a raw `00 59` frame without safety allowlist checks (internal helper
/// for verified builders and simulated device replies).
Uint8List buildRawMvaveFrameUnchecked(int command, List<int> body) {
  if (command < 0 || command > 0xFF) {
    throw ArgumentError.value(command, 'command', 'Command must be 0..255.');
  }
  if (body.length > 0xFFFFFF) {
    throw ArgumentError.value(
      body.length,
      'body.length',
      'Body length exceeds u24 maximum.',
    );
  }
  final out = Uint8List(mvaveHeaderLength + body.length + 1);
  out[0] = mvaveSyncBytes[0];
  out[1] = mvaveSyncBytes[1];
  out[2] = command & 0xFF;
  _writeUint24Le(out, 3, body.length);
  for (int i = 0; i < body.length; i++) {
    out[mvaveHeaderLength + i] = body[i] & 0xFF;
  }
  out[out.length - 1] = mvaveChecksum(body);
  return out;
}

/// Builds the `0x11` device query frame (`00 59 11 00 00 00 FF`).
Uint8List buildMvaveQueryFrame() {
  final frame = buildRawMvaveFrameUnchecked(MvaveCommand.query, const <int>[]);
  MvaveSafetyGuard.validateOutgoingRawFrame(frame);
  return frame;
}

/// Builds a validated `0x23` READ request frame (always 15 bytes).
Uint8List buildMvaveReadFrame({
  required int regionType,
  required int address,
  required int length,
}) {
  MvaveSafetyGuard.validateReadTarget(
    regionType: regionType,
    address: address,
    length: length,
  );
  final body = Uint8List(8);
  body[0] = regionType & 0xFF;
  _writeUint32Le(body, 1, address);
  _writeUint24Le(body, 5, length);
  final frame = buildRawMvaveFrameUnchecked(MvaveCommand.read, body);
  MvaveSafetyGuard.validateOutgoingRawFrame(frame);
  return frame;
}

/// Builds a validated `0x22` WRITE request frame (`15 + data.length` bytes).
Uint8List buildMvaveWriteFrame({
  required int regionType,
  required int address,
  required List<int> data,
}) {
  MvaveSafetyGuard.validateWriteTarget(
    regionType: regionType,
    address: address,
    data: data,
  );
  final body = Uint8List(8 + data.length);
  body[0] = regionType & 0xFF;
  _writeUint32Le(body, 1, address);
  _writeUint24Le(body, 5, data.length);
  for (int i = 0; i < data.length; i++) {
    body[8 + i] = data[i] & 0xFF;
  }
  final frame = buildRawMvaveFrameUnchecked(MvaveCommand.write, body);
  MvaveSafetyGuard.validateOutgoingRawFrame(frame);
  return frame;
}

/// Sealed base class for parsed incoming M-Vave protocol frames.
sealed class MvaveFrame {
  const MvaveFrame({required this.command, required this.raw});

  final int command;
  final Uint8List raw;
}

/// Device -> host ACK/status frame (`cmd 0x00`).
final class MvaveAckFrame extends MvaveFrame {
  const MvaveAckFrame({
    required this.status,
    required super.raw,
  }) : super(command: MvaveCommand.ack);

  /// Status byte (`0x00` = accepted, `0x01` = error), or `null` for empty body.
  final int? status;

  /// True when status is `0x00` (accepted).
  bool get isOk => status == 0x00;
}

/// Device -> host reply to `0x11` query (`IR-BOX_010`, 27-byte body).
final class MvaveQueryReplyFrame extends MvaveFrame {
  const MvaveQueryReplyFrame({
    required this.deviceName,
    required this.rest,
    required this.body,
    required super.raw,
  }) : super(command: MvaveCommand.query);

  /// Decoded NUL-terminated ASCII device/firmware identifier (e.g. `IR-BOX_010`).
  final String deviceName;

  /// Remaining trailing bytes after the 16-byte name field (11 zero bytes on IR-BOX_010).
  final Uint8List rest;

  /// Full 27-byte (or >=16-byte) query body.
  final Uint8List body;
}

/// Device -> host reply to `0x23` READ request.
final class MvaveReadResponseFrame extends MvaveFrame {
  const MvaveReadResponseFrame({
    required this.regionType,
    required this.address,
    required this.length,
    required this.data,
    required super.raw,
  }) : super(command: MvaveCommand.read);

  final int regionType;
  final int address;
  final int length;
  final Uint8List data;
}

/// Any other well-formed `00 59` frame (such as `0x12` other-info reply).
final class MvaveOtherFrame extends MvaveFrame {
  const MvaveOtherFrame({
    required super.command,
    required this.body,
    required super.raw,
  });

  final Uint8List body;
}

/// Parses and checksum-validates a raw `00 59` frame into a typed [MvaveFrame].
///
/// Throws [MvaveProtocolException] on bad sync, truncation, bad checksum, or
/// malformed READ response echo lengths.
MvaveFrame parseMvaveFrame(Uint8List rawFrame) {
  if (rawFrame.length < mvaveHeaderLength + 1) {
    throw MvaveProtocolException(
      'Truncated M-Vave frame: expected at least ${mvaveHeaderLength + 1} '
      'bytes, got ${rawFrame.length}.',
    );
  }
  if (rawFrame[0] != mvaveSyncBytes[0] || rawFrame[1] != mvaveSyncBytes[1]) {
    throw const MvaveProtocolException(
      'Invalid M-Vave frame: missing 00 59 sync header.',
    );
  }

  final cmd = rawFrame[2];
  final bodyLen = _readUint24Le(rawFrame, 3);
  if (bodyLen > mvaveMaxBodyLength) {
    throw MvaveProtocolException('Implausible M-Vave body length: $bodyLen.');
  }
  final expectedTotal = mvaveHeaderLength + bodyLen + 1;
  if (rawFrame.length < expectedTotal) {
    throw MvaveProtocolException(
      'Truncated M-Vave frame: expected $expectedTotal bytes, got ${rawFrame.length}.',
    );
  }
  if (rawFrame.length > expectedTotal) {
    throw MvaveProtocolException(
      'Unexpected extra bytes in M-Vave frame: expected $expectedTotal, '
      'got ${rawFrame.length}.',
    );
  }

  final body = Uint8List.fromList(
    rawFrame.sublist(mvaveHeaderLength, rawFrame.length - 1),
  );
  final expectedCs = mvaveChecksum(body);
  final actualCs = rawFrame.last;
  if (actualCs != expectedCs) {
    throw MvaveProtocolException(
      'M-Vave checksum mismatch on cmd 0x${_hex8(cmd)}: '
      'expected 0x${_hex8(expectedCs)}, got 0x${_hex8(actualCs)}.',
    );
  }

  final rawCopy = Uint8List.fromList(rawFrame);

  if (cmd == MvaveCommand.ack) {
    return MvaveAckFrame(
      status: body.isEmpty ? null : body[0],
      raw: rawCopy,
    );
  }

  if (cmd == MvaveCommand.query && body.length >= MvaveAddress.queryNameLength) {
    final nameBytes = body.sublist(0, MvaveAddress.queryNameLength);
    final rest = Uint8List.fromList(body.sublist(MvaveAddress.queryNameLength));
    return MvaveQueryReplyFrame(
      deviceName: _decodeNulTerminatedAscii(nameBytes),
      rest: rest,
      body: body,
      raw: rawCopy,
    );
  }

  if (cmd == MvaveCommand.read) {
    if (body.length < 8) {
      throw MvaveProtocolException(
        'Malformed 0x23 READ response: body too short (${body.length} bytes).',
      );
    }
    final regionType = body[0];
    final address = _readUint32Le(body, 1);
    final echoedLen = _readUint24Le(body, 5);
    final actualDataLen = body.length - 8;
    if (echoedLen != actualDataLen) {
      throw MvaveProtocolException(
        'Malformed 0x23 READ response: echoed length $echoedLen does not match '
        'payload length $actualDataLen.',
      );
    }
    return MvaveReadResponseFrame(
      regionType: regionType,
      address: address,
      length: echoedLen,
      data: Uint8List.fromList(body.sublist(8)),
      raw: rawCopy,
    );
  }

  return MvaveOtherFrame(command: cmd, body: body, raw: rawCopy);
}

/// Unwraps and parses a complete USB-MIDI SysEx message into a typed [MvaveFrame].
MvaveFrame decodeMvaveSysExFrame(Uint8List sysex) {
  return parseMvaveFrame(unwrapMvaveSysEx(sysex));
}

/// Collects complete `F0 ... F7` SysEx messages from an arbitrary MIDI byte
/// stream, skipping real-time bytes (`0xF8`–`0xFF`) and ignoring non-SysEx
/// channel messages (such as Program Change `0xC0 ..`).
class MvaveSysExAssembler {
  List<int>? _buffer;
  final List<String> _errors = <String>[];
  int _ignoredBytes = 0;

  /// True while a SysEx message has started (`0xF0`) and awaits `0xF7`.
  bool get inProgress => _buffer != null;

  /// Non-fatal stream reassembly errors observed so far.
  List<String> get errors => List<String>.unmodifiable(_errors);

  /// Count of non-SysEx MIDI bytes skipped outside `F0 ... F7`.
  int get ignoredBytes => _ignoredBytes;

  /// Resets any partial SysEx buffer.
  void reset() {
    _buffer = null;
  }

  /// Feeds raw MIDI bytes and returns all complete `F0 ... F7` messages found.
  List<Uint8List> feed(List<int> data) {
    final completed = <Uint8List>[];
    for (int i = 0; i < data.length; i++) {
      final b = data[i] & 0xFF;
      if (b >= 0xF8) {
        // Real-time MIDI messages may legally interleave inside SysEx.
        continue;
      }
      if (b == mvaveSysExStart) {
        if (_buffer != null) {
          _errors.add(
            'SysEx restarted before F7; dropped ${_buffer!.length} bytes.',
          );
        }
        _buffer = <int>[b];
      } else if (b == mvaveSysExEnd) {
        if (_buffer == null) {
          _errors.add('Stray F7 outside SysEx.');
          _ignoredBytes++;
        } else {
          _buffer!.add(b);
          completed.add(Uint8List.fromList(_buffer!));
          _buffer = null;
        }
      } else if (b >= 0x80) {
        // Any non-realtime status byte aborts an open SysEx.
        if (_buffer != null) {
          _errors.add(
            'SysEx aborted by status 0x${_hex8(b)}; dropped ${_buffer!.length} bytes.',
          );
          _buffer = null;
        }
        _ignoredBytes++;
      } else if (_buffer != null) {
        _buffer!.add(b);
      } else {
        _ignoredBytes++;
      }
    }
    return completed;
  }
}

/// Yields `(address, length)` pairs for chunked READ operations (<= 1,000 B).
Iterable<({int address, int length})> iterMvaveReadChunks(
  int baseAddress,
  int totalLength, {
  int chunkSize = MvaveAddress.maxReadChunk,
}) sync* {
  if (chunkSize < 1 || chunkSize > MvaveAddress.maxReadChunk) {
    throw ArgumentError.value(
      chunkSize,
      'chunkSize',
      'Read chunk size must be 1..${MvaveAddress.maxReadChunk}.',
    );
  }
  if (totalLength < 0) {
    throw ArgumentError.value(
      totalLength,
      'totalLength',
      'Read length cannot be negative.',
    );
  }
  for (int offset = 0; offset < totalLength; offset += chunkSize) {
    final remaining = totalLength - offset;
    yield (
      address: baseAddress + offset,
      length: remaining < chunkSize ? remaining : chunkSize,
    );
  }
}

/// Yields `(address, chunkBytes)` pairs for chunked WRITE operations (173 B).
Iterable<({int address, Uint8List chunk})> iterMvaveWriteChunks(
  int baseAddress,
  Uint8List data, {
  int chunkSize = MvaveAddress.writeChunkSize,
}) sync* {
  if (chunkSize < 1 || chunkSize > MvaveAddress.writeChunkSize) {
    throw ArgumentError.value(
      chunkSize,
      'chunkSize',
      'Write chunk size must be 1..${MvaveAddress.writeChunkSize}.',
    );
  }
  for (int offset = 0; offset < data.length; offset += chunkSize) {
    final end = (offset + chunkSize < data.length)
        ? offset + chunkSize
        : data.length;
    yield (
      address: baseAddress + offset,
      chunk: Uint8List.fromList(data.sublist(offset, end)),
    );
  }
}

String _decodeNulTerminatedAscii(List<int> bytes) {
  final sb = StringBuffer();
  for (final b in bytes) {
    if (b == 0) {
      break;
    }
    if (b >= 0x20 && b <= 0x7E) {
      sb.writeCharCode(b);
    } else {
      sb.write('\uFFFD');
    }
  }
  return sb.toString();
}

int _readUint24Le(Uint8List bytes, int offset) {
  return bytes[offset] | (bytes[offset + 1] << 8) | (bytes[offset + 2] << 16);
}

int _readUint32Le(Uint8List bytes, int offset) {
  return bytes[offset] |
      (bytes[offset + 1] << 8) |
      (bytes[offset + 2] << 16) |
      (bytes[offset + 3] << 24);
}

void _writeUint24Le(Uint8List out, int offset, int value) {
  out[offset] = value & 0xFF;
  out[offset + 1] = (value >> 8) & 0xFF;
  out[offset + 2] = (value >> 16) & 0xFF;
}

void _writeUint32Le(Uint8List out, int offset, int value) {
  out[offset] = value & 0xFF;
  out[offset + 1] = (value >> 8) & 0xFF;
  out[offset + 2] = (value >> 16) & 0xFF;
  out[offset + 3] = (value >> 24) & 0xFF;
}

String _hex8(int value) => (value & 0xFF).toRadixString(16).padLeft(2, '0');

String _hex32(int value) =>
    (value & 0xFFFFFFFF).toRadixString(16).padLeft(8, '0').toUpperCase();

