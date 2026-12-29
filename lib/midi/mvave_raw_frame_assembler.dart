// Pure-Dart M-Vave raw `00 59` BLE notification frame assembler.
//
// Over BLE (`ae42` notify characteristic), the M-Vave IR Box streams raw 8-bit
// `00 59 <cmd> <bodyLen:u24 LE> <body> <cs>` frames directly (without USB-MIDI
// `F0..F7` 7-bit SysEx packing). Notifications may fragment a single frame
// across arbitrary ATT payload boundaries (as small as 20 bytes on MTU=23) or
// coalesce multiple frames into one notification.

import 'dart:typed_data';

import 'mvave_protocol.dart';

/// Maximum assembled raw M-Vave BLE frame length (`16 KB` safety ceiling).
const int mvaveBleMaxFrameBytes = 16384;

/// Reassembles complete checksum-validated M-Vave raw `00 59` frames from
/// arbitrary fragmented or coalesced BLE notification byte chunks.
class MvaveRawFrameAssembler {
  MvaveRawFrameAssembler({
    this.maxFrameBytes = mvaveBleMaxFrameBytes,
  }) : assert(
          maxFrameBytes >= mvaveHeaderLength + 1,
          'maxFrameBytes must fit at least an empty M-Vave frame (7 bytes).',
        );

  /// Hard upper bound on a single raw frame length (default `16,384` bytes).
  final int maxFrameBytes;

  final List<int> _buffer = <int>[];

  int _bytesReceived = 0;
  int _framesEmitted = 0;
  int _resyncDrops = 0;
  int _checksumErrors = 0;

  /// Total raw notification bytes fed into this assembler.
  int get bytesReceived => _bytesReceived;

  /// Total valid checksum-verified frames emitted so far.
  int get framesEmitted => _framesEmitted;

  /// Number of leading/corrupt bytes discarded while resynchronizing on `00 59`.
  int get resyncDrops => _resyncDrops;

  /// Number of candidate frames rejected due to checksum mismatch.
  int get checksumErrors => _checksumErrors;

  /// Number of bytes currently buffered awaiting completion.
  int get bufferedBytes => _buffer.length;

  /// Clears any buffered partial frame bytes.
  ///
  /// Pass `clearCounters: true` to also zero all diagnostic counters.
  void reset({bool clearCounters = false}) {
    _buffer.clear();
    if (clearCounters) {
      _bytesReceived = 0;
      _framesEmitted = 0;
      _resyncDrops = 0;
      _checksumErrors = 0;
    }
  }

  /// Feeds a raw BLE notification chunk and returns all complete,
  /// checksum-validated `00 59` frames assembled from the stream.
  List<Uint8List> feed(List<int> chunk) {
    if (chunk.isEmpty) {
      return const <Uint8List>[];
    }

    _bytesReceived += chunk.length;
    for (int i = 0; i < chunk.length; i++) {
      _buffer.add(chunk[i] & 0xFF);
    }

    final completed = <Uint8List>[];

    while (_buffer.isNotEmpty) {
      // 1. Align on the first `0x00` sync candidate byte.
      if (_buffer[0] != mvaveSyncBytes[0]) {
        final nextZero = _buffer.indexOf(mvaveSyncBytes[0]);
        if (nextZero < 0) {
          _resyncDrops += _buffer.length;
          _buffer.clear();
          break;
        }
        _resyncDrops += nextZero;
        _buffer.removeRange(0, nextZero);
      }

      // 2. Need at least 2 bytes to verify the `00 59` sync header.
      if (_buffer.length < 2) {
        break;
      }
      if (_buffer[1] != mvaveSyncBytes[1]) {
        // Byte 0 is a stray 0x00 not followed by 0x59; drop only byte 0 so
        // a consecutive `00 00 59` sequence still syncs on byte 1.
        _resyncDrops += 1;
        _buffer.removeAt(0);
        continue;
      }

      // 3. Wait for the full 6-byte header (`00 59 <cmd> <bodyLen:u24 LE>`).
      if (_buffer.length < mvaveHeaderLength) {
        break;
      }

      final header = Uint8List.fromList(_buffer.sublist(0, mvaveHeaderLength));
      final totalLen = mvaveFrameLength(header);

      // 4. Reject bogus or oversized lengths exceeding the 16 KB safety cap.
      if (totalLen == null ||
          totalLen < mvaveHeaderLength + 1 ||
          totalLen > maxFrameBytes) {
        _resyncDrops += 1;
        _buffer.removeAt(0);
        continue;
      }

      // 5. Wait until the full declared frame has arrived.
      if (_buffer.length < totalLen) {
        break;
      }

      // 6. Validate trailing checksum `(~sum(body)) & 0xFF`.
      final candidate = Uint8List.fromList(_buffer.sublist(0, totalLen));
      final body = Uint8List.sublistView(
        candidate,
        mvaveHeaderLength,
        totalLen - 1,
      );
      final expectedChecksum = mvaveChecksum(body);
      if (candidate.last != expectedChecksum) {
        _checksumErrors += 1;
        _resyncDrops += 1;
        _buffer.removeAt(0);
        continue;
      }

      // 7. Emit valid frame and advance past it to handle coalesced frames.
      _framesEmitted += 1;
      completed.add(candidate);
      _buffer.removeRange(0, totalLen);
    }

    return completed;
  }
}

