// Deterministic in-memory fake M-Vave IR Box USB-MIDI transport for unit tests.
//
// Simulates real IR-BOX_010 hardware state: 32 flash slots (8,192 bytes each),
// RAM working copy, active slot selection, single-request 544-byte name table
// quirk (ignoring offsets), read-only 0x70000000 raw flash window, 173-byte
// chunked RAM writes, Refresh(1/2/3), and Save(0xF0000000 + slot).

import 'dart:collection';
import 'dart:typed_data';

import 'midi_transport.dart';
import 'mvave_preset_codec.dart';
import 'mvave_protocol.dart';

/// Recorded outbound write or read frame observed by [FakeMvaveTransport].
class FakeMvaveFrameRecord {
  const FakeMvaveFrameRecord({
    required this.sysex,
    required this.rawFrame,
  });

  final Uint8List sysex;
  final Uint8List rawFrame;
}

/// Deterministic in-memory M-Vave IR Box simulator implementing
/// [MvaveMidiTransport] for pure-Dart unit testing.
class FakeMvaveTransport implements MvaveMidiTransport {
  FakeMvaveTransport({
    this.deviceName = 'IR-BOX_010',
    int initialActiveSlot = 0,
    List<Uint8List>? initialFlashSlots,
    List<MidiPortInfo>? inputPorts,
    List<MidiPortInfo>? outputPorts,
    this.emitFlushZeroByte = true,
  })  : _inputPorts = inputPorts ??
            const <MidiPortInfo>[
              MidiPortInfo(
                id: 'hw:1,0,0',
                name: 'SINCO MIDI 1',
                isInput: true,
              ),
            ],
        _outputPorts = outputPorts ??
            const <MidiPortInfo>[
              MidiPortInfo(
                id: 'hw:1,0,0',
                name: 'SINCO MIDI 1',
                isOutput: true,
              ),
            ] {
    validateWireSlotIndex(initialActiveSlot);
    _activeSlot = initialActiveSlot;

    if (initialFlashSlots != null) {
      if (initialFlashSlots.length != MvavePresetLayout.slotCount) {
        throw ArgumentError.value(
          initialFlashSlots.length,
          'initialFlashSlots.length',
          'Expected ${MvavePresetLayout.slotCount} preset blocks.',
        );
      }
      _flashSlots = <Uint8List>[
        for (final block in initialFlashSlots) Uint8List.fromList(block),
      ];
    } else {
      _flashSlots = List<Uint8List>.generate(
        MvavePresetLayout.slotCount,
        (slot) => MvavePresetBlock.createBlank(
          name: 'Slot ${(slot + 1).toString().padLeft(2, '0')}',
          cabOnRaw: (slot == 6 || slot == 24 || slot == 29) ? 0xFF : 1,
          eqOnRaw: 0,
          volume: 100,
        ).rawBytes,
      );
    }
    _workingCopy = Uint8List.fromList(_flashSlots[_activeSlot]);
  }

  /// Firmware/device string returned by `0x11` query (16-byte NUL-padded + 11 zeros).
  final String deviceName;

  /// Whether simulated replies include the trailing flush byte (hardware default: true).
  final bool emitFlushZeroByte;

  final List<MidiPortInfo> _inputPorts;
  final List<MidiPortInfo> _outputPorts;

  bool _isOpen = false;
  MidiPortInfo? _activeInputPort;
  MidiPortInfo? _activeOutputPort;

  late int _activeSlot;
  late List<Uint8List> _flashSlots;
  late Uint8List _workingCopy;

  final Queue<Uint8List> _rxQueue = Queue<Uint8List>();
  final List<FakeMvaveFrameRecord> _sentRecords = <FakeMvaveFrameRecord>[];
  final List<int> _appliedRefreshModes = <int>[];
  final List<int> _savedSlots = <int>[];

  /// Optional non-protocol or noise MIDI messages enqueued ahead of the next
  /// simulated device reply (e.g., Program Change or Universal Device Inquiry).
  final Queue<Uint8List> noiseBeforeNextReply = Queue<Uint8List>();

  /// When true, [receiveSysEx] immediately throws [MvaveTimeoutException].
  bool simulateTimeout = false;

  /// When true, corrupts the checksum byte of the next generated reply.
  bool corruptNextReplyChecksum = false;

  /// When true, returns error ACK status `0x01` for the next WRITE command.
  bool rejectNextWriteWithErrorAck = false;

  /// Optional fault-injection hook invoked immediately after a Save command
  /// copies the RAM working copy into [_flashSlots]. Tests may mutate
  /// `flashBytes` to simulate read-back verification mismatches.
  void Function(int wireSlot, Uint8List flashBytes)? onAfterFlashSave;

  /// Current active 0-based slot index inside the simulated pedal.
  int get activeSlotIndex => _activeSlot;

  /// Defensive snapshot of a stored flash slot (`0..31`).
  Uint8List flashSlotBytes(int wireSlot) {
    validateWireSlotIndex(wireSlot);
    return Uint8List.fromList(_flashSlots[wireSlot]);
  }

  /// Defensive snapshot of the RAM working copy (`8,192` bytes).
  Uint8List get workingCopyBytes => Uint8List.fromList(_workingCopy);

  /// All wire SysEx & decoded raw frames sent by the host.
  List<FakeMvaveFrameRecord> get sentFrames =>
      List<FakeMvaveFrameRecord>.unmodifiable(_sentRecords);

  /// History of refresh modes (`1`, `2`, `3`) applied via `0xA0000000`.
  List<int> get appliedRefreshModes =>
      List<int>.unmodifiable(_appliedRefreshModes);

  /// History of 0-based slot indices saved to flash via `0xF0000000 + slot`.
  List<int> get savedSlots => List<int>.unmodifiable(_savedSlots);

  @override
  bool get isOpen => _isOpen;

  @override
  MidiPortInfo? get activeInputPort => _activeInputPort;

  @override
  MidiPortInfo? get activeOutputPort => _activeOutputPort;

  @override
  Future<List<MidiPortInfo>> listInputPorts() async =>
      List<MidiPortInfo>.unmodifiable(_inputPorts);

  @override
  Future<List<MidiPortInfo>> listOutputPorts() async =>
      List<MidiPortInfo>.unmodifiable(_outputPorts);

  @override
  Future<void> open({
    required MidiPortInfo inputPort,
    required MidiPortInfo outputPort,
  }) async {
    _activeInputPort = inputPort;
    _activeOutputPort = outputPort;
    _isOpen = true;
    _rxQueue.clear();
  }

  @override
  Future<void> close() async {
    _isOpen = false;
    _activeInputPort = null;
    _activeOutputPort = null;
    _rxQueue.clear();
  }

  @override
  Future<void> sendSysEx(Uint8List sysexMessage) async {
    if (!_isOpen) {
      throw const MvaveMidiException('MIDI transport is not open.');
    }

    final raw = unwrapMvaveSysEx(sysexMessage);
    _sentRecords.add(
      FakeMvaveFrameRecord(
        sysex: Uint8List.fromList(sysexMessage),
        rawFrame: raw,
      ),
    );

    // Flush any queued test noise ahead of the simulated device reply.
    while (noiseBeforeNextReply.isNotEmpty) {
      _rxQueue.addLast(noiseBeforeNextReply.removeFirst());
    }

    if (simulateTimeout) {
      return;
    }

    final replyRaw = _handleRawRequest(raw);
    if (replyRaw == null) {
      return;
    }

    if (corruptNextReplyChecksum) {
      corruptNextReplyChecksum = false;
      replyRaw[replyRaw.length - 1] ^= 0xFF;
    }

    _rxQueue.addLast(
      wrapMvaveDeviceReplySysEx(replyRaw, flushZero: emitFlushZeroByte),
    );
  }

  @override
  Future<Uint8List> receiveSysEx({required Duration timeout}) async {
    if (!_isOpen) {
      throw const MvaveMidiException('MIDI transport is not open.');
    }
    if (simulateTimeout || _rxQueue.isEmpty) {
      throw MvaveTimeoutException(
        'Timed out waiting for M-Vave SysEx reply after '
        '${timeout.inMilliseconds} ms.',
      );
    }
    return _rxQueue.removeFirst();
  }

  Uint8List? _handleRawRequest(Uint8List raw) {
    final cmd = raw[2];
    final bodyLen = raw[3] | (raw[4] << 8) | (raw[5] << 16);
    final body = Uint8List.sublistView(raw, 6, 6 + bodyLen);

    if (cmd == MvaveCommand.query) {
      final replyBody = Uint8List(27);
      for (int i = 0; i < deviceName.length && i < 16; i++) {
        replyBody[i] = deviceName.codeUnitAt(i) & 0x7F;
      }
      return buildRawMvaveFrameUnchecked(MvaveCommand.query, replyBody);
    }

    if (cmd == MvaveCommand.read && body.length == 8) {
      final regionType = body[0];
      final addr = _u32Le(body, 1);
      final length = _u24Le(body, 5);
      return _handleRead(regionType, addr, length);
    }

    if (cmd == MvaveCommand.write && body.length >= 9) {
      final regionType = body[0];
      final addr = _u32Le(body, 1);
      final data = Uint8List.sublistView(body, 8);
      return _handleWrite(regionType, addr, data);
    }

    return _ack(0x01);
  }

  Uint8List _handleRead(int regionType, int addr, int length) {
    if (regionType != MvaveRegionType.dev &&
        regionType != MvaveRegionType.usr) {
      return _ack(0x01);
    }

    Uint8List data;
    if (regionType == MvaveRegionType.dev) {
      if (addr == MvaveAddress.activeSlot && length == 1) {
        data = Uint8List.fromList(<int>[_activeSlot]);
      } else {
        // Real hardware returns stale buffer outside active-slot len 1.
        data = Uint8List(length)..fillRange(0, length, 0xFF);
      }
    } else {
      // regionType == TYPE_USR (5)
      if (addr >= MvaveAddress.nameTable &&
          addr < MvaveAddress.nameTable + MvavePresetLayout.nameTableLength) {
        // Simulates real hardware quirk: ignores offset into name table and
        // always starts from entry 0.
        final table = _buildNameTableBytes();
        data = Uint8List(length);
        final copyLen = length < table.length ? length : table.length;
        data.setRange(0, copyLen, table);
      } else if (addr >= 0 && addr + length <= MvavePresetLayout.presetLength) {
        data = Uint8List.fromList(_workingCopy.sublist(addr, addr + length));
      } else if (addr >= MvaveAddress.rawFlashBase &&
          addr + length <= MvaveAddress.rawFlashEndExclusive) {
        data = Uint8List(length);
        for (int i = 0; i < length; i++) {
          final flashOffset = (addr - MvaveAddress.rawFlashBase) + i;
          final slotIdx = flashOffset ~/ MvavePresetLayout.presetLength;
          final inSlot = flashOffset % MvavePresetLayout.presetLength;
          data[i] = _flashSlots[slotIdx][inSlot];
        }
      } else {
        data = Uint8List(length)..fillRange(0, length, 0xFF);
      }
    }

    final replyBody = Uint8List(8 + data.length);
    replyBody[0] = regionType;
    _putU32Le(replyBody, 1, addr);
    _putU24Le(replyBody, 5, data.length);
    replyBody.setRange(8, 8 + data.length, data);
    return buildRawMvaveFrameUnchecked(MvaveCommand.read, replyBody);
  }

  Uint8List _handleWrite(int regionType, int addr, Uint8List data) {
    if (rejectNextWriteWithErrorAck) {
      rejectNextWriteWithErrorAck = false;
      return _ack(0x01);
    }

    if (regionType == MvaveRegionType.dev) {
      final slotIndex = addr - MvaveAddress.selectBase;
      if (slotIndex >= 0 &&
          slotIndex < MvavePresetLayout.slotCount &&
          data.length == 1 &&
          data[0] == slotIndex) {
        _activeSlot = slotIndex;
        _workingCopy = Uint8List.fromList(_flashSlots[slotIndex]);
        return _ack(0x00);
      }
      return _ack(0x01);
    }

    if (regionType == MvaveRegionType.usr) {
      if (addr >= 0 && addr + data.length <= MvavePresetLayout.presetLength) {
        _workingCopy.setRange(addr, addr + data.length, data);
        return _ack(0x00);
      }
      if (addr == MvaveAddress.refresh &&
          data.length == 1 &&
          MvaveRefreshMode.validModes.contains(data[0])) {
        _appliedRefreshModes.add(data[0]);
        return _ack(0x00);
      }
      final saveSlot = addr - MvaveAddress.saveBase;
      if (saveSlot >= 0 &&
          saveSlot < MvavePresetLayout.slotCount &&
          data.length == 1 &&
          data[0] == 0x00) {
        _flashSlots[saveSlot] = Uint8List.fromList(_workingCopy);
        onAfterFlashSave?.call(saveSlot, _flashSlots[saveSlot]);
        _savedSlots.add(saveSlot);
        return _ack(0x00);
      }
    }

    return _ack(0x01);
  }

  Uint8List _buildNameTableBytes() {
    final table = Uint8List(MvavePresetLayout.nameTableLength);
    for (int i = 0; i < MvavePresetLayout.slotCount; i++) {
      final start = i * MvavePresetLayout.nameStride;
      table.setRange(
        start,
        start + MvavePresetLayout.nameStride,
        _flashSlots[i],
      );
    }
    return table;
  }

  Uint8List _ack(int status) {
    return buildRawMvaveFrameUnchecked(MvaveCommand.ack, <int>[status]);
  }
}

int _u24Le(Uint8List b, int off) => b[off] | (b[off + 1] << 8) | (b[off + 2] << 16);

int _u32Le(Uint8List b, int off) =>
    b[off] | (b[off + 1] << 8) | (b[off + 2] << 16) | (b[off + 3] << 24);

void _putU24Le(Uint8List out, int off, int value) {
  out[off] = value & 0xFF;
  out[off + 1] = (value >> 8) & 0xFF;
  out[off + 2] = (value >> 16) & 0xFF;
}

void _putU32Le(Uint8List out, int off, int value) {
  out[off] = value & 0xFF;
  out[off + 1] = (value >> 8) & 0xFF;
  out[off + 2] = (value >> 16) & 0xFF;
  out[off + 3] = (value >> 24) & 0xFF;
}

