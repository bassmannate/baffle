import 'package:baffle/midi/fake_mvave_transport.dart';
import 'package:baffle/midi/method_channel_mvave_transport.dart';
import 'package:baffle/midi/midi_transport.dart';
import 'package:baffle/midi/mvave_preset_codec.dart';
import 'package:baffle/midi/mvave_protocol.dart';
import 'package:baffle/midi/mvave_read_benchmark.dart';
import 'package:baffle/services/diagnostic_logger.dart';
import 'package:baffle/ui/widgets/mvave_read_benchmark_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Fault-injecting wrapper around [FakeMvaveTransport] for testing truncated
/// reads, single-byte corruption, and timeouts on specific chunk sizes.
class _FaultInjectingMvaveTransport implements MvaveMidiTransport {
  _FaultInjectingMvaveTransport(
    this.inner, {
    this.truncateChunkSize,
    this.corruptChunkSize,
    this.timeoutChunkSize,
  });

  final FakeMvaveTransport inner;
  final int? truncateChunkSize;
  final int? corruptChunkSize;
  final int? timeoutChunkSize;

  int? _lastRequestedLength;
  bool _corruptedOnce = false;
  bool _truncatedOnce = false;

  @override
  bool get isOpen => inner.isOpen;

  @override
  MidiPortInfo? get activeInputPort => inner.activeInputPort;

  @override
  MidiPortInfo? get activeOutputPort => inner.activeOutputPort;

  @override
  Future<List<MidiPortInfo>> listInputPorts() => inner.listInputPorts();

  @override
  Future<List<MidiPortInfo>> listOutputPorts() => inner.listOutputPorts();

  @override
  Future<void> open({
    required MidiPortInfo inputPort,
    required MidiPortInfo outputPort,
  }) =>
      inner.open(inputPort: inputPort, outputPort: outputPort);

  @override
  Future<void> close() => inner.close();

  @override
  Future<void> sendSysEx(Uint8List sysexMessage) async {
    final raw = unwrapMvaveSysEx(sysexMessage);
    if (raw.length >= mvaveHeaderLength + 8 && raw[2] == MvaveCommand.read) {
      final body = Uint8List.sublistView(
        raw,
        mvaveHeaderLength,
        raw.length - 1,
      );
      _lastRequestedLength = body[5] | (body[6] << 8);
    } else {
      _lastRequestedLength = null;
    }
    await inner.sendSysEx(sysexMessage);
  }

  @override
  Future<Uint8List> receiveSysEx({required Duration timeout}) async {
    final reqLen = _lastRequestedLength;
    if (timeoutChunkSize != null && reqLen == timeoutChunkSize) {
      // Drain the queued reply from inner so subsequent chunk sizes stay in sync.
      await inner.receiveSysEx(timeout: timeout);
      throw const MvaveTimeoutException('Simulated timeout during benchmark.');
    }

    final reply = await inner.receiveSysEx(timeout: timeout);
    final frame = decodeMvaveSysExFrame(reply);
    final body = Uint8List.sublistView(
      frame.raw,
      mvaveHeaderLength,
      frame.raw.length - 1,
    );

    if (truncateChunkSize != null &&
        reqLen == truncateChunkSize &&
        !_truncatedOnce &&
        frame.command == MvaveCommand.read &&
        body.length > 10) {
      _truncatedOnce = true;
      final shortenedBody = Uint8List.sublistView(body, 0, body.length - 4);
      return wrapMvaveDeviceReplySysEx(
        buildRawMvaveFrameUnchecked(frame.command, shortenedBody),
      );
    }

    if (corruptChunkSize != null &&
        reqLen == corruptChunkSize &&
        !_corruptedOnce &&
        frame.command == MvaveCommand.read &&
        body.length > 6) {
      _corruptedOnce = true;
      final mutatedBody = Uint8List.fromList(body);
      mutatedBody[mutatedBody.length - 1] ^= 0x01;
      return wrapMvaveDeviceReplySysEx(
        buildRawMvaveFrameUnchecked(frame.command, mutatedBody),
      );
    }

    return reply;
  }
}

Future<FakeMvaveTransport> _openFakeTransport() async {
  final transport = FakeMvaveTransport();
  final inputs = await transport.listInputPorts();
  final outputs = await transport.listOutputPorts();
  await transport.open(inputPort: inputs.first, outputPort: outputs.first);
  return transport;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('MvaveReadBenchmark', () {
    test(
        'default production MethodChannelMvaveTransport readChunkSize is 512 '
        'while benchmark baseline stays 128', () {
      expect(MethodChannelMvaveTransport.defaultReadChunkSize, 512);
      expect(mvaveBenchmarkBaselineChunkSize, 128);
      final transport = MethodChannelMvaveTransport();
      addTearDown(transport.dispose);
      expect(transport.readChunkSize, 512);

      final overrideTransport = MethodChannelMvaveTransport(readChunkSize: 128);
      addTearDown(overrideTransport.dispose);
      expect(overrideTransport.readChunkSize, 128);
    });

    test('all candidate sizes pass byte-for-byte with zero write/save/refresh',
        () async {
      final transport = await _openFakeTransport();
      final logger = DiagnosticLogger();
      final benchmark = MvaveReadBenchmark(
        transport: transport,
        logger: logger,
      );

      final report = await benchmark.run(
        wireSlot: 0,
        deviceName: 'IR-BOX_010',
      );

      expect(report.baselineOk, isTrue);
      expect(report.baselineChunkSize, 128);
      expect(report.baselineByteLength, MvavePresetLayout.presetLength);
      expect(report.results.length, mvaveBenchmarkDefaultCandidates.length);
      for (final result in report.results) {
        expect(result.passed, isTrue, reason: 'chunk ${result.chunkSize} B');
        expect(result.exactByteMatch, isTrue);
        expect(result.errorCount, 0);
        expect(result.passesSucceeded, 2);
        expect(result.lastCrc32, report.baselineCrc32);
      }

      // Strictly read-only: zero writes, saves, or refreshes emitted.
      expect(transport.appliedRefreshModes, isEmpty);
      expect(transport.savedSlots, isEmpty);
      expect(transport.sentFrames, isNotEmpty);
      for (final record in transport.sentFrames) {
        expect(record.rawFrame[2], MvaveCommand.read);
      }

      final text = report.formatPlainTextReport();
      expect(text, contains('Baffle M-Vave Read Chunk Benchmark (Read-Only)'));
      expect(text, contains('native SysEx 16384 B'));
      expect(text, contains('Production default readChunkSize: 512 B'));
      expect(text, contains('Baseline (128 B): PASS'));
      expect(text, contains('PASS'));
    });

    test('truncated / short read is marked FAIL', () async {
      final inner = await _openFakeTransport();
      final transport = _FaultInjectingMvaveTransport(
        inner,
        truncateChunkSize: 256,
      );
      final benchmark = MvaveReadBenchmark(transport: transport);

      final report = await benchmark.run(
        wireSlot: 0,
        candidateChunkSizes: const <int>[128, 256],
      );

      expect(report.baselineOk, isTrue);
      final r128 = report.results.firstWhere((r) => r.chunkSize == 128);
      final r256 = report.results.firstWhere((r) => r.chunkSize == 256);
      expect(r128.passed, isTrue);
      expect(r256.passed, isFalse);
      expect(r256.errorCount, greaterThan(0));
    });

    test('single-byte corruption (CRC32 mismatch) is marked FAIL', () async {
      final inner = await _openFakeTransport();
      final transport = _FaultInjectingMvaveTransport(
        inner,
        corruptChunkSize: 384,
      );
      final benchmark = MvaveReadBenchmark(transport: transport);

      final report = await benchmark.run(
        wireSlot: 0,
        candidateChunkSizes: const <int>[128, 384],
      );

      expect(report.baselineOk, isTrue);
      final r128 = report.results.firstWhere((r) => r.chunkSize == 128);
      final r384 = report.results.firstWhere((r) => r.chunkSize == 384);
      expect(r128.passed, isTrue);
      expect(r384.passed, isFalse);
      expect(r384.exactByteMatch, isFalse);
      expect(r384.errorSummary, contains('CRC32'));
    });

    test('timeout / transport exception is handled gracefully without crashing',
        () async {
      final inner = await _openFakeTransport();
      final transport = _FaultInjectingMvaveTransport(
        inner,
        timeoutChunkSize: 512,
      );
      final benchmark = MvaveReadBenchmark(transport: transport);

      final report = await benchmark.run(
        wireSlot: 0,
        candidateChunkSizes: const <int>[128, 512],
      );

      expect(report.baselineOk, isTrue);
      final r128 = report.results.firstWhere((r) => r.chunkSize == 128);
      final r512 = report.results.firstWhere((r) => r.chunkSize == 512);
      expect(r128.passed, isTrue);
      expect(r512.passed, isFalse);
      expect(r512.errorCount, 2);
      expect(r512.errorSummary, contains('Simulated timeout'));
    });
  });

  group('MvaveReadBenchmarkDialog widget', () {
    testWidgets('renders results table and copies report via Clipboard.setData',
        (tester) async {
      String? copiedText;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (MethodCall call) async {
          if (call.method == 'Clipboard.setData') {
            final args = call.arguments as Map<Object?, Object?>;
            copiedText = args['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(() {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
      });

      final report = MvaveReadBenchmarkReport(
        wireSlot: 0,
        baselineChunkSize: 128,
        baselineElapsedMs: 420.5,
        baselineByteLength: MvavePresetLayout.presetLength,
        baselineCrc32: 0x1234ABCD,
        passesPerCandidate: 2,
        completedAt: DateTime.utc(2026, 4, 10, 12, 0, 0),
        deviceName: 'IR-BOX_010',
        results: const <MvaveChunkBenchmarkResult>[
          MvaveChunkBenchmarkResult(
            chunkSize: 128,
            passed: true,
            passesAttempted: 2,
            passesSucceeded: 2,
            errorCount: 0,
            passElapsedMs: <double>[420.0, 421.0],
            averageElapsedMs: 420.5,
            averageBytesPerSecond: 19481.6,
            exactByteMatch: true,
            lastCrc32: 0x1234ABCD,
          ),
          MvaveChunkBenchmarkResult(
            chunkSize: 256,
            passed: false,
            passesAttempted: 2,
            passesSucceeded: 1,
            errorCount: 1,
            passElapsedMs: <double>[210.0, 215.0],
            averageElapsedMs: 212.5,
            averageBytesPerSecond: 38550.6,
            exactByteMatch: false,
            errorSummary: 'Data mismatch on pass 2',
          ),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MvaveReadBenchmarkDialog(initialReport: report),
          ),
        ),
      );

      expect(find.textContaining('Default chunk 512 B'), findsOneWidget);
      expect(find.textContaining('Baseline (128 B):'), findsOneWidget);
      expect(find.text('Chunk B'), findsOneWidget);
      expect(find.text('Status'), findsOneWidget);
      expect(find.text('Avg ms'), findsOneWidget);
      expect(find.text('B/s'), findsOneWidget);
      expect(find.text('Match'), findsOneWidget);
      expect(find.text('PASS'), findsOneWidget);
      expect(find.text('FAIL'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey<String>('mvave_benchmark_copy_report_button')),
      );
      await tester.pump();

      expect(copiedText, equals(report.formatPlainTextReport()));
      expect(find.text('Copied'), findsOneWidget);
    });
  });
}
