// Pure-Dart, strictly read-only M-Vave IR Box readChunkSize benchmark.
//
// Runs through the live [MvaveMidiTransport] (MethodChannel('baffle/midi') in
// production, or a fake transport in tests) using only read-only `0x23` READ
// commands against the raw preset flash window (`type 5`, `0x70000000 + slot *
// 8192`). Zero write (`0x22`), Save, or Refresh commands are ever issued.
//
// Native MIDI bridge buffer ceilings verified across all platforms:
// - Linux ALSA RawMIDI (`linux/runner/midi_bridge.cc`):
//     kMaxSysExBytes = 16,384 B, kReadBufferBytes = 4,096 B
// - Windows WinMM (`windows/runner/midi_bridge.h`):
//     kMaxSysExBytes = 16,384 B, kRxBufferSize = 4,096 B (x4 buffers)
// - Android MidiManager (`android/.../MidiBridge.kt`):
//     MAX_SYSEX_BYTES = 16,384 B (reassembled across fragmented onSend calls)
// - Protocol ceiling (`MvaveAddress.maxReadChunk`):
//     1,000 B raw payload per READ (`0x23`) request.
//
// Even at 512 B raw payload, an 8->7-bit encoded SysEx reply is ~602 bytes,
// well below the 4,096 B native read chunk buffer and 16,384 B SysEx ceiling.

import 'dart:typed_data';

import '../services/diagnostic_logger.dart';
import 'method_channel_mvave_transport.dart';
import 'midi_transport.dart';
import 'mvave_client.dart';
import 'mvave_preset_codec.dart';
import 'mvave_protocol.dart';

/// Native SysEx reassembly buffer ceiling across Linux, Windows, and Android.
const int mvaveNativeMaxSysExBytes = 16384;

/// Native per-read chunk buffer size on Linux (ALSA) and Windows (WinMM).
const int mvaveNativeReadBufferBytes = 4096;

/// Production baseline chunk size (remains 128 B in [MethodChannelMvaveTransport]).
const int mvaveBenchmarkBaselineChunkSize =
    MethodChannelMvaveTransport.defaultReadChunkSize;

/// Default candidate chunk sizes evaluated by [MvaveReadBenchmark].
const List<int> mvaveBenchmarkDefaultCandidates = <int>[
  128,
  192,
  240,
  256,
  384,
  512,
];

/// Standard IEEE 802.3 CRC32 (polynomial `0xEDB88320`) in pure Dart.
int computeMvaveCrc32(Uint8List bytes) {
  int crc = 0xFFFFFFFF;
  for (int i = 0; i < bytes.length; i++) {
    crc ^= bytes[i];
    for (int bit = 0; bit < 8; bit++) {
      if ((crc & 1) != 0) {
        crc = (crc >>> 1) ^ 0xEDB88320;
      } else {
        crc = crc >>> 1;
      }
    }
  }
  return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

/// Formats a 32-bit CRC as uppercase 8-character hex (e.g. `A1B2C3D4`).
String formatCrc32Hex(int crc32) =>
    (crc32 & 0xFFFFFFFF).toRadixString(16).toUpperCase().padLeft(8, '0');

/// Result for a single candidate `readChunkSize` across all benchmark passes.
class MvaveChunkBenchmarkResult {
  const MvaveChunkBenchmarkResult({
    required this.chunkSize,
    required this.passed,
    required this.passesAttempted,
    required this.passesSucceeded,
    required this.errorCount,
    required this.passElapsedMs,
    required this.averageElapsedMs,
    required this.averageBytesPerSecond,
    required this.exactByteMatch,
    this.lastCrc32,
    this.errorSummary,
  });

  final int chunkSize;
  final bool passed;
  final int passesAttempted;
  final int passesSucceeded;
  final int errorCount;
  final List<double> passElapsedMs;
  final double averageElapsedMs;
  final double averageBytesPerSecond;
  final bool exactByteMatch;
  final int? lastCrc32;
  final String? errorSummary;

  String get statusLabel => passed ? 'PASS' : 'FAIL';

  String get matchLabel => exactByteMatch ? 'EXACT' : 'MISMATCH';
}

/// Complete report emitted by [MvaveReadBenchmark.run].
class MvaveReadBenchmarkReport {
  const MvaveReadBenchmarkReport({
    required this.wireSlot,
    required this.baselineChunkSize,
    required this.baselineElapsedMs,
    required this.baselineByteLength,
    required this.baselineCrc32,
    required this.passesPerCandidate,
    required this.results,
    required this.completedAt,
    this.baselineError,
    this.deviceName,
    this.nativeSysExCeilingBytes = mvaveNativeMaxSysExBytes,
    this.nativeReadBufferBytes = mvaveNativeReadBufferBytes,
    this.protocolMaxReadChunkBytes = MvaveAddress.maxReadChunk,
  });

  final int wireSlot;
  final int baselineChunkSize;
  final double baselineElapsedMs;
  final int baselineByteLength;
  final int baselineCrc32;
  final int passesPerCandidate;
  final List<MvaveChunkBenchmarkResult> results;
  final DateTime completedAt;
  final String? baselineError;
  final String? deviceName;
  final int nativeSysExCeilingBytes;
  final int nativeReadBufferBytes;
  final int protocolMaxReadChunkBytes;

  bool get baselineOk =>
      baselineError == null &&
      baselineByteLength == MvavePresetLayout.presetLength;

  String get displaySlotLabel => formatDisplaySlot(wireSlot);

  /// Emits a plain-text copyable benchmark report suitable for clipboard export.
  String formatPlainTextReport() {
    final buf = StringBuffer()
      ..writeln('Baffle M-Vave Read Chunk Benchmark (Read-Only)')
      ..writeln('Timestamp: ${completedAt.toUtc().toIso8601String()}')
      ..writeln(
        'Device: ${deviceName ?? 'Unknown'} | '
        'Slot: display $displaySlotLabel (wire $wireSlot) | '
        'Block: ${MvavePresetLayout.presetLength} B',
      )
      ..writeln(
        'Ceilings: native SysEx $nativeSysExCeilingBytes B, '
        'native RX buffer $nativeReadBufferBytes B, '
        'protocol maxReadChunk $protocolMaxReadChunkBytes B',
      )
      ..writeln(
        'Production default readChunkSize: '
        '${MethodChannelMvaveTransport.defaultReadChunkSize} B | '
        'Passes/candidate: $passesPerCandidate',
      );

    if (!baselineOk) {
      buf.writeln(
        'Baseline ($baselineChunkSize B): FAIL '
        '(${baselineError ?? 'received $baselineByteLength B'})',
      );
      return buf.toString().trimRight();
    }

    buf
      ..writeln(
        'Baseline ($baselineChunkSize B): PASS | '
        '${baselineElapsedMs.toStringAsFixed(1)} ms | '
        'CRC32 ${formatCrc32Hex(baselineCrc32)}',
      )
      ..writeln()
      ..writeln('Chunk B | Status | Avg ms  | B/s       | Match    | Errors')
      ..writeln('--------+--------+---------+-----------+----------+-------');

    for (final r in results) {
      final chunkCol = r.chunkSize.toString().padLeft(7);
      final statusCol = r.statusLabel.padRight(6);
      final msCol = r.averageElapsedMs.toStringAsFixed(1).padLeft(7);
      final bpsCol = r.averageBytesPerSecond.toStringAsFixed(0).padLeft(9);
      final matchCol = r.matchLabel.padRight(8);
      final errCol = r.errorCount.toString();
      buf.writeln(
        '$chunkCol | $statusCol | $msCol | $bpsCol | $matchCol | $errCol',
      );
      if (r.errorSummary != null && r.errorSummary!.isNotEmpty) {
        buf.writeln('  note (${r.chunkSize} B): ${r.errorSummary}');
      }
    }

    return buf.toString().trimRight();
  }
}

/// Strictly read-only M-Vave `readChunkSize` benchmark runner.
class MvaveReadBenchmark {
  MvaveReadBenchmark({
    required MvaveMidiTransport transport,
    MvaveIrBoxClient? client,
    DiagnosticLogger? logger,
    Duration commandTimeout = const Duration(seconds: 2),
  })  : _logger = logger ?? DiagnosticLogger.instance,
        _client = client ??
            MvaveIrBoxClient(
              transport: transport,
              logger: logger,
              commandTimeout: commandTimeout,
              readChunkSize: mvaveBenchmarkBaselineChunkSize,
            );

  final DiagnosticLogger _logger;
  final MvaveIrBoxClient _client;

  /// Filters [candidates] to chunk sizes strictly within the protocol and
  /// native bridge SysEx buffer ceilings.
  static List<int> filterCandidateChunkSizes(List<int> candidates) {
    final seen = <int>{};
    final filtered = <int>[];
    for (final size in candidates) {
      if (size < 1 || size > MvaveAddress.maxReadChunk) {
        continue;
      }
      // Worst-case 8->7-bit encoded SysEx reply length for a READ response:
      // F0 + 7bit(header(6) + region(1) + addr(4) + payload(size)) + F7.
      final rawFrameLen = mvaveHeaderLength + 5 + size;
      final encodedSysExLen = 2 + ((rawFrameLen * 8 + 6) ~/ 7);
      if (encodedSysExLen > mvaveNativeMaxSysExBytes) {
        continue;
      }
      if (seen.add(size)) {
        filtered.add(size);
      }
    }
    return List<int>.unmodifiable(filtered);
  }

  /// Runs the read-only benchmark on [wireSlot] (`0..31`, defaults to `0`).
  ///
  /// 1. Establishes a baseline read at `128 B`.
  /// 2. Runs [passesPerCandidate] (default `2`) passes for each candidate size.
  /// 3. Verifies exact length (`8,192 B`), full byte-for-byte equality, and
  ///    CRC32 match against the `128 B` baseline.
  Future<MvaveReadBenchmarkReport> run({
    int wireSlot = 0,
    List<int> candidateChunkSizes = mvaveBenchmarkDefaultCandidates,
    int passesPerCandidate = 2,
    String? deviceName,
    void Function(String status)? onProgress,
  }) async {
    validateWireSlotIndex(wireSlot);
    if (passesPerCandidate < 1) {
      throw ArgumentError.value(
        passesPerCandidate,
        'passesPerCandidate',
        'Must run at least 1 pass per candidate.',
      );
    }

    final candidates = filterCandidateChunkSizes(candidateChunkSizes);
    final displayLabel = formatDisplaySlot(wireSlot);
    _logger.info(
      LogCategory.midi,
      'Starting read-only M-Vave readChunkSize benchmark on slot $displayLabel '
      '(wire $wireSlot), candidates=$candidates, passes=$passesPerCandidate.',
    );

    // Step 1: Establish 128 B baseline.
    onProgress?.call(
      'Reading $mvaveBenchmarkBaselineChunkSize B baseline (slot $displayLabel)...',
    );
    final baselineWatch = Stopwatch()..start();
    Uint8List? baselineBytes;
    String? baselineError;
    try {
      baselineBytes = await _client.readRawFlashSlot(
        wireSlot,
        chunkSize: mvaveBenchmarkBaselineChunkSize,
      );
      baselineWatch.stop();
      if (baselineBytes.length != MvavePresetLayout.presetLength) {
        baselineError =
            'Baseline read truncated: expected ${MvavePresetLayout.presetLength} B, '
            'got ${baselineBytes.length} B.';
      }
    } catch (e) {
      baselineWatch.stop();
      baselineError = 'Baseline read failed: $e';
    }

    final baselineElapsedMs = baselineWatch.elapsedMicroseconds / 1000.0;
    if (baselineError != null || baselineBytes == null) {
      _logger.warn(
        LogCategory.midi,
        'M-Vave readChunkSize benchmark aborted: $baselineError',
      );
      return MvaveReadBenchmarkReport(
        wireSlot: wireSlot,
        baselineChunkSize: mvaveBenchmarkBaselineChunkSize,
        baselineElapsedMs: baselineElapsedMs,
        baselineByteLength: baselineBytes?.length ?? 0,
        baselineCrc32: 0,
        passesPerCandidate: passesPerCandidate,
        results: const <MvaveChunkBenchmarkResult>[],
        completedAt: DateTime.now(),
        baselineError: baselineError,
        deviceName: deviceName ?? _client.lastDeviceName,
      );
    }

    final baselineCrc = computeMvaveCrc32(baselineBytes);
    _logger.info(
      LogCategory.midi,
      'Benchmark baseline ($mvaveBenchmarkBaselineChunkSize B): '
      '${baselineBytes.length} B in ${baselineElapsedMs.toStringAsFixed(1)} ms '
      '(CRC32 ${formatCrc32Hex(baselineCrc)}).',
    );

    // Step 2: Evaluate each candidate chunk size.
    final results = <MvaveChunkBenchmarkResult>[];
    for (final chunkSize in candidates) {
      final passMs = <double>[];
      int passesSucceeded = 0;
      int errorCount = 0;
      bool allPassesMatched = true;
      int? lastCrc;
      String? firstError;

      for (int pass = 1; pass <= passesPerCandidate; pass++) {
        onProgress?.call(
          'Testing $chunkSize B chunk (pass $pass/$passesPerCandidate)...',
        );
        final watch = Stopwatch()..start();
        try {
          final data = await _client.readRawFlashSlot(
            wireSlot,
            chunkSize: chunkSize,
          );
          watch.stop();
          final elapsedMs = watch.elapsedMicroseconds / 1000.0;
          passMs.add(elapsedMs);

          if (data.length != MvavePresetLayout.presetLength) {
            errorCount++;
            allPassesMatched = false;
            firstError ??=
                'Truncated read on pass $pass: got ${data.length} B '
                '(expected ${MvavePresetLayout.presetLength} B).';
            continue;
          }

          final crc = computeMvaveCrc32(data);
          lastCrc = crc;
          final bytesEqual = _bytesEqual(baselineBytes, data);
          if (!bytesEqual || crc != baselineCrc) {
            errorCount++;
            allPassesMatched = false;
            firstError ??=
                'Data mismatch on pass $pass: CRC32 ${formatCrc32Hex(crc)} '
                '!= baseline ${formatCrc32Hex(baselineCrc)}.';
            continue;
          }

          passesSucceeded++;
        } catch (e) {
          watch.stop();
          passMs.add(watch.elapsedMicroseconds / 1000.0);
          errorCount++;
          allPassesMatched = false;
          firstError ??= 'Pass $pass error: $e';
        }
      }

      final avgMs = passMs.isEmpty
          ? 0.0
          : passMs.reduce((a, b) => a + b) / passMs.length;
      final avgBps = avgMs > 0
          ? (MvavePresetLayout.presetLength * 1000.0) / avgMs
          : 0.0;
      final passed = errorCount == 0 &&
          passesSucceeded == passesPerCandidate &&
          allPassesMatched;

      final result = MvaveChunkBenchmarkResult(
        chunkSize: chunkSize,
        passed: passed,
        passesAttempted: passesPerCandidate,
        passesSucceeded: passesSucceeded,
        errorCount: errorCount,
        passElapsedMs: List<double>.unmodifiable(passMs),
        averageElapsedMs: avgMs,
        averageBytesPerSecond: avgBps,
        exactByteMatch: allPassesMatched && passesSucceeded > 0,
        lastCrc32: lastCrc,
        errorSummary: firstError,
      );
      results.add(result);

      _logger.info(
        LogCategory.midi,
        'Benchmark $chunkSize B: ${result.statusLabel} | '
        'avg ${avgMs.toStringAsFixed(1)} ms | '
        '${avgBps.toStringAsFixed(0)} B/s | '
        'match=${result.matchLabel} | errors=$errorCount',
      );
    }

    return MvaveReadBenchmarkReport(
      wireSlot: wireSlot,
      baselineChunkSize: mvaveBenchmarkBaselineChunkSize,
      baselineElapsedMs: baselineElapsedMs,
      baselineByteLength: baselineBytes.length,
      baselineCrc32: baselineCrc,
      passesPerCandidate: passesPerCandidate,
      results: List<MvaveChunkBenchmarkResult>.unmodifiable(results),
      completedAt: DateTime.now(),
      deviceName: deviceName ?? _client.lastDeviceName,
    );
  }

  static bool _bytesEqual(Uint8List a, Uint8List b) {
    if (a.length != b.length) {
      return false;
    }
    for (int i = 0; i < a.length; i++) {
      if (a[i] != b[i]) {
        return false;
      }
    }
    return true;
  }
}

