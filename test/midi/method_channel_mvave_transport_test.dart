import 'package:baffle/midi/method_channel_mvave_transport.dart';
import 'package:baffle/midi/midi_transport.dart';
import 'package:baffle/midi/mvave_protocol.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> _simulateNativeCallback(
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

  group('MethodChannelMvaveTransport', () {
    late String channelName;
    late MethodChannel channel;
    late List<MethodCall> calls;
    late Object? Function(MethodCall call)? handler;

    setUp(() {
      channelName =
          'baffle/test_midi_${DateTime.now().microsecondsSinceEpoch}';
      channel = MethodChannel(channelName);
      calls = <MethodCall>[];
      handler = null;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (handler != null) {
          return handler!(call);
        }
        return null;
      });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('defaults readChunkSize to 512 B and supports explicit 128 B override',
        () async {
      final transport = MethodChannelMvaveTransport(channel: channel);
      addTearDown(transport.dispose);

      expect(MethodChannelMvaveTransport.defaultReadChunkSize, 512);
      expect(transport.readChunkSize, 512);

      final fallbackTransport = MethodChannelMvaveTransport(
        channel: channel,
        readChunkSize: 128,
      );
      addTearDown(fallbackTransport.dispose);
      expect(fallbackTransport.readChunkSize, 128);
    });

    test('isSupported handles true, false, and MissingPluginException', () async {
      final transport = MethodChannelMvaveTransport(channel: channel);
      addTearDown(transport.dispose);

      handler = (_) => true;
      expect(await transport.isSupported(), isTrue);

      handler = (_) => false;
      expect(await transport.isSupported(), isFalse);

      handler = (_) => throw MissingPluginException();
      expect(await transport.isSupported(), isFalse);
    });

    test('listPorts parses bidirectional ports cleanly', () async {
      handler = (call) {
        if (call.method == 'listPorts') {
          return <Object?>[
            <String, Object?>{
              'id': 'hw:1,0,0',
              'name': 'SINCO MIDI 1 (hw:1,0,0)',
              'isInput': true,
              'isOutput': true,
            },
            <String, Object?>{
              'id': 'in:0',
              'name': 'Input Only',
              'isInput': true,
              'isOutput': false,
            },
          ];
        }
        return null;
      };

      final transport = MethodChannelMvaveTransport(channel: channel);
      addTearDown(transport.dispose);

      final all = await transport.listPorts();
      expect(all, hasLength(2));
      expect(all.first.id, 'hw:1,0,0');
      expect(all.first.name, 'SINCO MIDI 1 (hw:1,0,0)');
      expect(all.first.isInput, isTrue);
      expect(all.first.isOutput, isTrue);

      expect(await transport.listInputPorts(), hasLength(2));
      expect(await transport.listOutputPorts(), hasLength(1));
    });

    test('openPort succeeds and maps typed native errors including portBusy', () async {
      const port = MidiPortInfo(
        id: 'hw:1,0,0',
        name: 'SINCO MIDI 1',
        isInput: true,
        isOutput: true,
      );
      final transport = MethodChannelMvaveTransport(channel: channel);
      addTearDown(transport.dispose);

      // Success
      await transport.open(inputPort: port, outputPort: port);
      expect(transport.isOpen, isTrue);
      expect(transport.activeInputPort, port);
      expect(transport.activeOutputPort, port);
      expect(calls.last.method, 'openPort');
      expect(calls.last.arguments, <String, Object?>{'portId': 'hw:1,0,0'});

      // portBusy -> mentions CubeSuite / DAW
      handler = (_) => throw PlatformException(
            code: 'portBusy',
            message: 'Device or resource busy',
          );
      await expectLater(
        () => transport.open(inputPort: port, outputPort: port),
        throwsA(
          isA<MvaveMidiBridgeException>()
              .having((e) => e.code, 'code', MvaveMidiErrorCode.portBusy)
              .having((e) => e.message, 'message', contains('CubeSuite'))
              .having((e) => e.message, 'message', contains('DAW')),
        ),
      );

      // portNotFound, permissionDenied, notSupported, openFailed
      for (final pair in <(String, MvaveMidiErrorCode)>[
        ('portNotFound', MvaveMidiErrorCode.portNotFound),
        ('permissionDenied', MvaveMidiErrorCode.permissionDenied),
        ('notSupported', MvaveMidiErrorCode.notSupported),
        ('openFailed', MvaveMidiErrorCode.openFailed),
      ]) {
        handler = (_) => throw PlatformException(code: pair.$1, message: 'err');
        await expectLater(
          () => transport.open(inputPort: port, outputPort: port),
          throwsA(
            isA<MvaveMidiBridgeException>()
                .having((e) => e.code, 'code', pair.$2),
          ),
        );
      }
    });

    test('sendSysEx enforces MvaveSafetyGuard before touching native channel', () async {
      const port = MidiPortInfo(
        id: 'hw:1,0,0',
        name: 'SINCO MIDI 1',
        isInput: true,
        isOutput: true,
      );
      final transport = MethodChannelMvaveTransport(channel: channel);
      addTearDown(transport.dispose);
      await transport.open(inputPort: port, outputPort: port);
      calls.clear();

      // 1. Forbidden OTA reboot SysEx
      await expectLater(
        () => transport.sendSysEx(
          Uint8List.fromList(MvaveSafetyGuard.forbiddenOtaSysEx),
        ),
        throwsA(isA<MvaveSafetyException>()),
      );

      // 2. Forbidden ERASE (0x21)
      final eraseRaw = buildRawMvaveFrameUnchecked(
        MvaveCommand.erase,
        <int>[5, 0, 0, 0, 0, 0, 0, 0],
      );
      await expectLater(
        () => transport.sendSysEx(wrapMvaveDeviceReplySysEx(eraseRaw)),
        throwsA(isA<MvaveSafetyException>()),
      );

      // 3. Forbidden write to 0x70000000
      final flashWriteBody = Uint8List(9)
        ..[0] = MvaveRegionType.usr
        ..[1] = 0x00
        ..[2] = 0x00
        ..[3] = 0x00
        ..[4] = 0x70
        ..[5] = 0x01
        ..[8] = 0x00;
      final flashWriteRaw = buildRawMvaveFrameUnchecked(
        MvaveCommand.write,
        flashWriteBody,
      );
      await expectLater(
        () => transport.sendSysEx(wrapMvaveDeviceReplySysEx(flashWriteRaw)),
        throwsA(isA<MvaveSafetyException>()),
      );

      // 4. Arbitrary unvalidated SysEx
      await expectLater(
        () => transport.sendSysEx(Uint8List.fromList(<int>[0xF0, 0x01, 0x02, 0xF7])),
        throwsA(isA<MvaveSafetyException>()),
      );

      // NONE of the forbidden messages reached the native bridge.
      expect(calls, isEmpty);

      // Valid 0x11 query passes and forwards to native channel.
      final validQuery = wrapMvaveSysEx(buildMvaveQueryFrame());
      await transport.sendSysEx(validQuery);
      expect(calls, hasLength(1));
      expect(calls.single.method, 'sendSysEx');
    });

    test('reassembles complete and fragmented incoming SysEx with realtime bytes', () async {
      const port = MidiPortInfo(
        id: 'hw:1,0,0',
        name: 'SINCO MIDI 1',
        isInput: true,
        isOutput: true,
      );
      final transport = MethodChannelMvaveTransport(channel: channel);
      addTearDown(transport.dispose);
      await transport.open(inputPort: port, outputPort: port);

      final expected = Uint8List.fromList(<int>[0xF0, 0x00, 0x32, 0x11, 0x7F, 0xF7]);
      final rxFuture = transport.receiveSysEx(
        timeout: const Duration(seconds: 2),
      );

      // Fragmented across two callbacks with interleaved 0xF8 realtime clock.
      await _simulateNativeCallback(
        channelName,
        'onSysEx',
        Uint8List.fromList(<int>[0xF0, 0x00, 0xF8, 0x32]),
      );
      await _simulateNativeCallback(
        channelName,
        'onSysEx',
        Uint8List.fromList(<int>[0x11, 0xF8, 0x7F, 0xF7]),
      );

      final received = await rxFuture;
      expect(received, expected);

      // Queued complete message arriving before receiveSysEx() is returned immediately.
      await _simulateNativeCallback(channelName, 'onSysEx', expected);
      final queued = await transport.receiveSysEx(
        timeout: const Duration(milliseconds: 200),
      );
      expect(queued, expected);
    });

    test('onDisconnected immediately fails pending receiveSysEx waiter', () async {
      const port = MidiPortInfo(
        id: 'hw:1,0,0',
        name: 'SINCO MIDI 1',
        isInput: true,
        isOutput: true,
      );
      final transport = MethodChannelMvaveTransport(channel: channel);
      addTearDown(transport.dispose);
      await transport.open(inputPort: port, outputPort: port);

      final reasons = <String>[];
      final sub = transport.onDisconnected.listen(reasons.add);
      addTearDown(sub.cancel);

      final waiter = transport.receiveSysEx(
        timeout: const Duration(seconds: 30),
      );
      final expectation = expectLater(
        waiter,
        throwsA(
          isA<MvaveMidiBridgeException>()
              .having((e) => e.code, 'code', MvaveMidiErrorCode.disconnected),
        ),
      );

      await _simulateNativeCallback(
        channelName,
        'onDisconnected',
        'USB cable unplugged',
      );
      await expectation;

      expect(transport.isOpen, isFalse);
      expect(reasons, <String>['USB cable unplugged']);
    });

    test('probePorts parses ports and handles MissingPlugin/Platform/Timeout gracefully', () async {
      handler = (call) {
        if (call.method == 'listPorts') {
          return <Object?>[
            <String, Object?>{
              'id': 'hw:1,0,0',
              'name': 'SINCO MIDI 1 (hw:1,0,0)',
              'isInput': true,
              'isOutput': true,
            },
          ];
        }
        return null;
      };
      final parsed = await MethodChannelMvaveTransport.probePorts(
        channel: channel,
      );
      expect(parsed, hasLength(1));
      expect(parsed.first.id, 'hw:1,0,0');
      expect(calls.map((c) => c.method), <String>['listPorts']);

      handler = (_) => throw MissingPluginException();
      expect(
        await MethodChannelMvaveTransport.probePorts(channel: channel),
        isEmpty,
      );

      handler = (_) => throw PlatformException(code: 'unavailable');
      expect(
        await MethodChannelMvaveTransport.probePorts(channel: channel),
        isEmpty,
      );

      handler = (_) async {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        return const <Object?>[];
      };
      expect(
        await MethodChannelMvaveTransport.probePorts(
          channel: channel,
          timeout: const Duration(milliseconds: 20),
        ),
        isEmpty,
      );
    });

    test('probePorts does not disturb an open transport handler or active port', () async {
      const port = MidiPortInfo(
        id: 'hw:1,0,0',
        name: 'SINCO MIDI 1',
        isInput: true,
        isOutput: true,
      );
      handler = (call) {
        if (call.method == 'listPorts') {
          return <Object?>[
            <String, Object?>{
              'id': port.id,
              'name': port.name,
              'isInput': true,
              'isOutput': true,
            },
          ];
        }
        return null;
      };

      final transport = MethodChannelMvaveTransport(channel: channel);
      addTearDown(transport.dispose);
      await transport.open(inputPort: port, outputPort: port);

      final probed = await MethodChannelMvaveTransport.probePorts(
        channel: channel,
      );
      expect(probed, hasLength(1));
      expect(transport.isOpen, isTrue);
      expect(transport.activeInputPort?.id, port.id);
      expect(calls.any((c) => c.method == 'closePort'), isFalse);

      final expected = Uint8List.fromList(<int>[
        0xF0,
        0x00,
        0x32,
        0x11,
        0x7F,
        0xF7,
      ]);
      await _simulateNativeCallback(channelName, 'onSysEx', expected);
      final received = await transport.receiveSysEx(
        timeout: const Duration(milliseconds: 200),
      );
      expect(received, expected);
    });
  });
}
