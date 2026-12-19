import 'package:baffle/services/diagnostic_logger.dart';
import 'package:baffle/services/file_drop_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> _simulateNativeCall(
  String channelName,
  String method, [
  Object? arguments,
]) async {
  final ByteData encoded = const StandardMethodCodec().encodeMethodCall(
    MethodCall(method, arguments),
  );
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(channelName, encoded, (_) {});
  await pumpEventQueue();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('FileDropService', () {
    test('delivers valid onFilesDropped paths on Linux and Windows and logs drop count', () async {
      const channelName = 'baffle/test_file_drop_valid';
      final logger = DiagnosticLogger(capacity: 50);
      final service = FileDropService(
        channel: const MethodChannel(channelName),
        platformOverride: FileDropPlatform.linux,
        logger: logger,
      );
      addTearDown(service.dispose);

      expect(service.isSupported, isTrue);
      expect(service.isAttached, isFalse);

      final received = <List<String>>[];
      final sub = service.listen(received.add);
      addTearDown(sub.cancel);

      expect(service.isAttached, isTrue);

      await _simulateNativeCall(channelName, 'onFilesDropped', <Object?>[
        '/home/tester/IRs/01 Clean Twin.wav',
        '/home/tester/IRs/Café Cab 4x12.WAV',
      ]);

      expect(received, <List<String>>[
        <String>[
          '/home/tester/IRs/01 Clean Twin.wav',
          '/home/tester/IRs/Café Cab 4x12.WAV',
        ],
      ]);
      expect(
        logger.entries.any(
          (e) =>
              e.severity == LogSeverity.info &&
              e.category == LogCategory.app &&
              e.message.contains('Received 2 dropped path(s)'),
        ),
        isTrue,
      );
    });

    test('deduplicates dropped paths while preserving original order', () async {
      const channelName = 'baffle/test_file_drop_dedup';
      final service = FileDropService(
        channel: const MethodChannel(channelName),
        platformOverride: FileDropPlatform.windows,
        logger: DiagnosticLogger(capacity: 50),
      );
      addTearDown(service.dispose);

      final received = <List<String>>[];
      final sub = service.listen(received.add);
      addTearDown(sub.cancel);

      await _simulateNativeCall(channelName, 'onFilesDropped', <Object?>[
        r'C:\IRs\zeta.wav',
        r'C:\IRs\alpha.wav',
        r'  C:\IRs\zeta.wav  ',
        r'C:\IRs\middle.WAV',
        r'C:\IRs\alpha.wav',
      ]);

      expect(received, <List<String>>[
        <String>[
          r'C:\IRs\zeta.wav',
          r'C:\IRs\alpha.wav',
          r'C:\IRs\middle.WAV',
        ],
      ]);
    });

    test('safely ignores empty list, null, non-list, non-string, blank entries, and unknown methods', () async {
      const channelName = 'baffle/test_file_drop_malformed';
      final logger = DiagnosticLogger(capacity: 50);
      final service = FileDropService(
        channel: const MethodChannel(channelName),
        platformOverride: FileDropPlatform.linux,
        logger: logger,
      );
      addTearDown(service.dispose);

      final received = <List<String>>[];
      final sub = service.listen(received.add);
      addTearDown(sub.cancel);

      // Empty list -> ignored without emitting
      await _simulateNativeCall(channelName, 'onFilesDropped', <Object?>[]);
      // Null payload -> ignored and logged as warning
      await _simulateNativeCall(channelName, 'onFilesDropped', null);
      // Non-list payloads -> ignored and logged as warning
      await _simulateNativeCall(channelName, 'onFilesDropped', '/tmp/not_list.wav');
      await _simulateNativeCall(
        channelName,
        'onFilesDropped',
        <String, Object?>{'path': '/tmp/a.wav'},
      );
      // List with ONLY invalid/blank entries -> ignored without emitting
      await _simulateNativeCall(channelName, 'onFilesDropped', <Object?>[
        null,
        42,
        true,
        '',
        '   ',
        <String>['nested'],
      ]);
      // Unknown method name -> ignored and logged as warning
      await _simulateNativeCall(channelName, 'unknownDropEvent', <String>[
        '/tmp/should_ignore.wav',
      ]);

      expect(received, isEmpty);

      // Mixed valid + invalid/blank entries -> delivers only valid strings
      await _simulateNativeCall(channelName, 'onFilesDropped', <Object?>[
        '',
        123,
        '/tmp/valid_one.wav',
        null,
        '   ',
        '/tmp/valid_two.WAV',
      ]);

      expect(received, <List<String>>[
        <String>['/tmp/valid_one.wav', '/tmp/valid_two.WAV'],
      ]);
      expect(
        logger.entries.where((e) => e.severity == LogSeverity.warn),
        isNotEmpty,
      );
      expect(
        logger.entries.where((e) => e.severity == LogSeverity.error),
        isEmpty,
      );
    });

    test('acts as a graceful no-op on Android and unsupported platforms', () async {
      const channelName = 'baffle/test_file_drop_android';
      final logger = DiagnosticLogger(capacity: 50);
      final service = FileDropService(
        channel: const MethodChannel(channelName),
        platformOverride: FileDropPlatform.android,
        logger: logger,
      );

      expect(service.isSupported, isFalse);

      final received = <List<String>>[];
      final sub = service.listen(received.add);

      expect(service.isAttached, isFalse);

      await _simulateNativeCall(channelName, 'onFilesDropped', <String>[
        '/storage/emulated/0/Download/cab.wav',
      ]);

      expect(received, isEmpty);

      await sub.cancel();
      service.dispose();
      expect(service.isDisposed, isTrue);
    });

    test('dispose() detaches MethodChannel handler cleanly and ignores subsequent events', () async {
      const channelName = 'baffle/test_file_drop_dispose';
      final logger = DiagnosticLogger(capacity: 50);
      final service = FileDropService(
        channel: const MethodChannel(channelName),
        platformOverride: FileDropPlatform.linux,
        logger: logger,
      );

      final received = <List<String>>[];
      service.listen(received.add);
      expect(service.isAttached, isTrue);

      await _simulateNativeCall(channelName, 'onFilesDropped', <String>[
        '/tmp/before_dispose.wav',
      ]);
      expect(received, hasLength(1));

      service.dispose();
      // Idempotent second dispose call should also not throw
      service.dispose();

      expect(service.isDisposed, isTrue);
      expect(service.isAttached, isFalse);

      final logCountAfterDispose = logger.length;
      await _simulateNativeCall(channelName, 'onFilesDropped', <String>[
        '/tmp/after_dispose.wav',
      ]);

      expect(received, hasLength(1));
      expect(logger.length, logCountAfterDispose);
    });
  });
}

