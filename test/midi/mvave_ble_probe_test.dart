import 'dart:async';

import 'package:baffle/midi/mvave_ble_bridge.dart';
import 'package:baffle/midi/mvave_preset_codec.dart';
import 'package:baffle/midi/mvave_protocol.dart';
import 'package:baffle/midi/mvave_read_benchmark.dart';
import 'package:baffle/services/diagnostic_logger.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _makeQueryReplyRaw({String name = 'IR-BOX_010'}) {
  final body = Uint8List(27);
  for (int i = 0; i < name.length && i < 16; i++) {
    body[i] = name.codeUnitAt(i);
  }
  return buildRawMvaveFrameUnchecked(MvaveCommand.query, body);
}

Uint8List _makeReadReplyRaw({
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

Uint8List _makeTestNameTable() {
  final table = Uint8List(MvaveAddress.nameTableLength);
  final sampleNames = <int, String>{
    0: 'Marshall 1960',
    1: 'Mesa V30',
    4: 'Ampeg 8x10',
  };
  sampleNames.forEach((slot, name) {
    final encoded = encodeMvaveNameField(name);
    table.setRange(
      slot * MvavePresetLayout.nameStride,
      (slot + 1) * MvavePresetLayout.nameStride,
      encoded,
    );
  });
  return table;
}

Uint8List _makeSlot01Header128() {
  final block = MvavePresetBlock.createBlank(
    name: 'Marshall 1960',
    cabOnRaw: 1,
    eqOnRaw: 0,
    volume: 100,
  ).rawBytes;
  return Uint8List.fromList(block.sublist(0, 128));
}

Future<void> _emitNativeCallback(
  MethodChannel channel,
  String method,
  Object? arguments,
) async {
  final encoded = const StandardMethodCodec().encodeMethodCall(
    MethodCall(method, arguments),
  );
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(channel.name, encoded, (_) {});
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('MvaveBleBridge platform support & read-only enforcement', () {
    test('reports isSupported == false and safely no-ops on non-Android platforms', () async {
      const channel = MethodChannel('baffle/ble_test_desktop');
      final nativeCalls = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        nativeCalls.add(call.method);
        return true;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final bridge = MvaveBleBridge(
        channel: channel,
        logger: DiagnosticLogger(capacity: 32),
        isAndroidOverride: false,
      );
      addTearDown(bridge.dispose);

      expect(await bridge.isSupported(), isFalse);
      expect(await bridge.hasPermissions(), isFalse);
      expect(await bridge.requestPermissions(), isFalse);
      expect(await bridge.isBluetoothEnabled(), isFalse);

      await bridge.stopScan();
      await bridge.disconnect();

      expect(
        () => bridge.startScan(),
        throwsA(
          isA<MvaveBleException>().having(
            (e) => e.code,
            'code',
            MvaveBleErrorCode.notSupported,
          ),
        ),
      );
      expect(
        () => bridge.connect('AA:BB:CC:DD:EE:FF'),
        throwsA(
          isA<MvaveBleException>().having(
            (e) => e.code,
            'code',
            MvaveBleErrorCode.notSupported,
          ),
        ),
      );

      // Native channel should never have been invoked on non-Android.
      expect(nativeCalls, isEmpty);
    });

    test('rejects write/refresh/save/select frames before invoking native sendRawBytes', () async {
      const channel = MethodChannel('baffle/ble_test_readonly');
      final nativeCalls = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        nativeCalls.add(call.method);
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final bridge = MvaveBleBridge(
        channel: channel,
        logger: DiagnosticLogger(capacity: 32),
        isAndroidOverride: true,
      );
      addTearDown(bridge.dispose);

      final forbiddenWrites = <Uint8List>[
        buildMvaveWriteFrame(
          regionType: MvaveRegionType.usr,
          address: 0x0000,
          data: const <int>[0x55],
        ),
        buildMvaveWriteFrame(
          regionType: MvaveRegionType.usr,
          address: MvaveAddress.refresh,
          data: const <int>[MvaveRefreshMode.ir],
        ),
        buildMvaveWriteFrame(
          regionType: MvaveRegionType.usr,
          address: MvaveAddress.saveBase,
          data: const <int>[0x00],
        ),
        buildMvaveWriteFrame(
          regionType: MvaveRegionType.dev,
          address: MvaveAddress.selectBase,
          data: const <int>[0x00],
        ),
      ];

      for (final frame in forbiddenWrites) {
        await expectLater(
          () => bridge.sendRawBytes(frame),
          throwsA(isA<MvaveSafetyException>()),
        );
      }

      // Zero calls ever reached the native BLE bridge.
      expect(nativeCalls, isEmpty);
    });
  });

  group('runMvaveBleProbe end-to-end with fake MethodChannel', () {
    test(
      'probes settle-delay fallback (300ms timeout -> 1000ms timeout -> 3000ms pass), '
      'reassembles 20-byte fragmented 544B name table & 128B slot read, disconnects, '
      'and formats complete report',
      () async {
        const channel = MethodChannel('baffle/ble_test_probe_fallback');
        final nameTableBytes = _makeTestNameTable();
        final slot01Bytes = _makeSlot01Header128();
        final queryReply = _makeQueryReplyRaw(name: 'IR-BOX_010');
        final nameTableReply = _makeReadReplyRaw(
          regionType: MvaveRegionType.usr,
          address: MvaveAddress.nameTable,
          data: nameTableBytes,
        );
        final slot01Reply = _makeReadReplyRaw(
          regionType: MvaveRegionType.usr,
          address: MvaveAddress.rawFlashBase,
          data: slot01Bytes,
        );

        int querySendCount = 0;
        int disconnectCount = 0;
        final sentCommands = <int>[];

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
          switch (call.method) {
            case 'connect':
              unawaited(
                _emitNativeCallback(
                  channel,
                  'onDiagnostic',
                  'MTU negotiated: mtu=23, effectivePayload=20B',
                ),
              );
              return <String, Object?>{
                'address': '11:22:33:44:55:66',
                'mtu': 23,
                'payloadSize': 20,
                'writeCharProperties': 0x0C,
                'writeCharPropertiesText': 'WRITE_NO_RESP|WRITE',
                'selectedWriteType': 'WRITE_TYPE_DEFAULT',
                'notifyCharProperties': 0x10,
                'notifyCharPropertiesText': 'NOTIFY',
                'servicesSummary':
                    'ae00[OTA-BLOCKED](ae01[OTA-BLOCKED],ae02[OTA-BLOCKED]); '
                    'ae40(ae41:WRITE_NO_RESP|WRITE,ae42:NOTIFY)',
                'otaServicePresent': true,
                'cccdWriteTimeMs': 42,
                'androidSdkInt': 34,
                'deviceModel': 'Google Pixel 8',
              };
            case 'sendRawBytes':
              final bytes = (call.arguments as Map)['bytes'] as Uint8List;
              final cmd = bytes[2];
              sentCommands.add(cmd);

              if (cmd == MvaveCommand.query) {
                querySendCount++;
                // Fail attempts 1 & 2 via timeout; reply on attempt 3 (3000 ms).
                if (querySendCount == 3) {
                  scheduleMicrotask(() async {
                    for (int i = 0; i < queryReply.length; i += 20) {
                      final end = i + 20 < queryReply.length ? i + 20 : queryReply.length;
                      await _emitNativeCallback(
                        channel,
                        'onRawBytes',
                        Uint8List.fromList(queryReply.sublist(i, end)),
                      );
                    }
                  });
                }
              } else if (cmd == MvaveCommand.read) {
                final reqAddress = bytes[7] |
                    (bytes[8] << 8) |
                    (bytes[9] << 16) |
                    (bytes[10] << 24);
                final reply = reqAddress == MvaveAddress.nameTable
                    ? nameTableReply
                    : slot01Reply;
                scheduleMicrotask(() async {
                  // Fragment across 20-byte ATT notifications (MTU=23 worst case).
                  for (int i = 0; i < reply.length; i += 20) {
                    final end = i + 20 < reply.length ? i + 20 : reply.length;
                    await _emitNativeCallback(
                      channel,
                      'onRawBytes',
                      Uint8List.fromList(reply.sublist(i, end)),
                    );
                  }
                });
              }
              return null;
            case 'disconnect':
              disconnectCount++;
              return null;
            case 'stopScan':
              return null;
            default:
              return null;
          }
        });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null);
        });

        final logger = DiagnosticLogger(capacity: 128);
        final bridge = MvaveBleBridge(
          channel: channel,
          logger: logger,
          isAndroidOverride: true,
        );
        addTearDown(bridge.dispose);

        final recordedSleeps = <Duration>[];
        final scanned = MvaveBleScanDevice(
          address: '11:22:33:44:55:66',
          name: 'IR-BOX',
          rssi: -58,
          serviceUuids: const <String>[MvaveSafetyGuard.bleDataServiceUuid],
          seenAt: DateTime.utc(2026, 12, 28, 12, 0, 0),
        );

        final report = await runMvaveBleProbe(
          bridge: bridge,
          address: scanned.address,
          scannedDevice: scanned,
          logger: logger,
          queryTimeout: const Duration(milliseconds: 30),
          readTimeout: const Duration(seconds: 2),
          settleDelayTargets: const <Duration>[
            Duration(milliseconds: 300),
            Duration(milliseconds: 1000),
            Duration(milliseconds: 3000),
          ],
          delay: (d) async {
            recordedSleeps.add(d);
          },
          nowProvider: () => DateTime.utc(2026, 12, 28, 12, 0, 5),
        );

        // Verify settle delay schedule walked 300ms -> 1000ms -> 3000ms.
        expect(recordedSleeps.map((d) => d.inMilliseconds).toList(), <int>[300, 700, 2000]);
        expect(report.queryAttempts, hasLength(3));
        expect(report.queryAttempts[0].succeeded, isFalse);
        expect(report.queryAttempts[0].targetSettleMs, 300);
        expect(report.queryAttempts[1].succeeded, isFalse);
        expect(report.queryAttempts[1].targetSettleMs, 1000);
        expect(report.queryAttempts[2].succeeded, isTrue);
        expect(report.queryAttempts[2].targetSettleMs, 3000);
        expect(report.queryAttempts[2].deviceName, 'IR-BOX_010');

        // Verify strictly read-only commands sent: 3x 0x11 query + 2x 0x23 READ.
        expect(
          sentCommands,
          <int>[
            MvaveCommand.query,
            MvaveCommand.query,
            MvaveCommand.query,
            MvaveCommand.read,
            MvaveCommand.read,
          ],
        );

        // Verify 544-byte name table reassembly + CRC32.
        expect(report.nameTableRead, isNotNull);
        expect(report.nameTableRead!.succeeded, isTrue);
        expect(report.nameTableRead!.receivedBytes, 544);
        expect(report.nameTableRead!.notificationCount, greaterThan(25));
        expect(report.nameTableRead!.crc32, computeMvaveCrc32(nameTableBytes));
        expect(report.nameTableRead!.detailSummary, contains('3/32 named slots'));
        expect(report.nameTableRead!.detailSummary, contains('Marshall 1960'));

        // Verify 128-byte slot 01 flash read reassembly + CRC32 + magic.
        expect(report.slotChunkRead, isNotNull);
        expect(report.slotChunkRead!.succeeded, isTrue);
        expect(report.slotChunkRead!.receivedBytes, 128);
        expect(report.slotChunkRead!.notificationCount, greaterThanOrEqualTo(7));
        expect(report.slotChunkRead!.crc32, computeMvaveCrc32(slot01Bytes));
        expect(report.slotChunkRead!.detailSummary, contains('patchMagic=true'));
        expect(report.slotChunkRead!.detailSummary, contains('cabMagic=true'));

        // Always disconnects cleanly in finally.
        expect(disconnectCount, 1);
        expect(report.allChecksPassed, isTrue);

        // Verify formatted plain-text report contents.
        final text = report.formatPlainTextReport();
        expect(text, contains('Milestone 7B'));
        expect(text, contains('Google Pixel 8'));
        expect(text, contains('ae40InAdv=true'));
        expect(text, contains('MTU=23, effectivePayload=20 B'));
        expect(text, contains('WRITE_TYPE_DEFAULT'));
        expect(text, contains('otaServicePresent=true'));
        expect(text, contains('IR-BOX_010'));
        expect(text, contains(formatCrc32Hex(computeMvaveCrc32(nameTableBytes))));
        expect(text, contains(formatCrc32Hex(computeMvaveCrc32(slot01Bytes))));
        expect(text, contains('Assembler Totals:'));
        expect(text, contains('frames=3'));
      },
    );

    test('succeeds immediately on 300ms settle attempt without extra retries', () async {
      const channel = MethodChannel('baffle/ble_test_probe_fast');
      final queryReply = _makeQueryReplyRaw(name: 'IR-BOX_010');
      final nameTableBytes = _makeTestNameTable();
      final slot01Bytes = _makeSlot01Header128();

      int disconnectCount = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'connect':
            return <String, Object?>{
              'address': 'AA:BB:CC:DD:EE:01',
              'mtu': 247,
              'payloadSize': 244,
              'writeCharProperties': 0x08,
              'writeCharPropertiesText': 'WRITE',
              'selectedWriteType': 'WRITE_TYPE_DEFAULT',
              'notifyCharProperties': 0x10,
              'notifyCharPropertiesText': 'NOTIFY',
              'servicesSummary': 'ae40(ae41:WRITE,ae42:NOTIFY)',
              'otaServicePresent': false,
              'cccdWriteTimeMs': 18,
            };
          case 'sendRawBytes':
            final bytes = (call.arguments as Map)['bytes'] as Uint8List;
            final cmd = bytes[2];
            if (cmd == MvaveCommand.query) {
              scheduleMicrotask(
                () => _emitNativeCallback(channel, 'onRawBytes', queryReply),
              );
            } else if (cmd == MvaveCommand.read) {
              final reqAddr = bytes[7] |
                  (bytes[8] << 8) |
                  (bytes[9] << 16) |
                  (bytes[10] << 24);
              final reply = reqAddr == MvaveAddress.nameTable
                  ? _makeReadReplyRaw(
                      regionType: MvaveRegionType.usr,
                      address: MvaveAddress.nameTable,
                      data: nameTableBytes,
                    )
                  : _makeReadReplyRaw(
                      regionType: MvaveRegionType.usr,
                      address: MvaveAddress.rawFlashBase,
                      data: slot01Bytes,
                    );
              scheduleMicrotask(
                () => _emitNativeCallback(channel, 'onRawBytes', reply),
              );
            }
            return null;
          case 'disconnect':
            disconnectCount++;
            return null;
          default:
            return null;
        }
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final bridge = MvaveBleBridge(
        channel: channel,
        logger: DiagnosticLogger(capacity: 64),
        isAndroidOverride: true,
      );
      addTearDown(bridge.dispose);

      final sleeps = <int>[];
      final report = await runMvaveBleProbe(
        bridge: bridge,
        address: 'AA:BB:CC:DD:EE:01',
        delay: (d) async => sleeps.add(d.inMilliseconds),
      );

      expect(sleeps, <int>[300]);
      expect(report.queryAttempts, hasLength(1));
      expect(report.queryAttempts.single.succeeded, isTrue);
      expect(report.allChecksPassed, isTrue);
      expect(disconnectCount, 1);
    });
  });
}
