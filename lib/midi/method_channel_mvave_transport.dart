// Zero-dependency MethodChannel implementation of [MvaveMidiTransport] backed
// by native USB-MIDI bridges on Linux (ALSA RawMIDI), Windows (WinMM), and
// Android (MidiManager) over `MethodChannel('baffle/midi')`.

import 'dart:async';
import 'dart:collection';

import 'package:flutter/services.dart';

import '../services/diagnostic_logger.dart';
import 'midi_transport.dart';
import 'mvave_protocol.dart';

/// Typed error codes returned by native `baffle/midi` bridges or raised by
/// [MethodChannelMvaveTransport].
enum MvaveMidiErrorCode {
  portBusy,
  portNotFound,
  permissionDenied,
  notSupported,
  disconnected,
  portClosed,
  invalidArgs,
  openFailed,
  sendFailed,
  unknown;

  /// Parses a native error code string from [PlatformException.code].
  static MvaveMidiErrorCode fromNativeCode(String? rawCode) {
    switch (rawCode) {
      case 'portBusy':
        return MvaveMidiErrorCode.portBusy;
      case 'portNotFound':
        return MvaveMidiErrorCode.portNotFound;
      case 'permissionDenied':
        return MvaveMidiErrorCode.permissionDenied;
      case 'notSupported':
        return MvaveMidiErrorCode.notSupported;
      case 'disconnected':
        return MvaveMidiErrorCode.disconnected;
      case 'portClosed':
        return MvaveMidiErrorCode.portClosed;
      case 'invalidArgs':
        return MvaveMidiErrorCode.invalidArgs;
      case 'openFailed':
        return MvaveMidiErrorCode.openFailed;
      case 'sendFailed':
        return MvaveMidiErrorCode.sendFailed;
      default:
        return MvaveMidiErrorCode.unknown;
    }
  }
}

/// Typed exception thrown by [MethodChannelMvaveTransport] for native MIDI
/// bridge errors, busy ports, missing devices, and mid-transfer disconnects.
class MvaveMidiBridgeException extends MvaveMidiException {
  const MvaveMidiBridgeException({
    required this.code,
    required String message,
    this.details,
  }) : super(message);

  final MvaveMidiErrorCode code;
  final String? details;

  /// Builds a user-friendly exception from a native [PlatformException].
  factory MvaveMidiBridgeException.fromPlatformException(
    PlatformException error, {
    String? portName,
  }) {
    final code = MvaveMidiErrorCode.fromNativeCode(error.code);
    final rawDetails = error.message;
    final target = (portName != null && portName.isNotEmpty)
        ? '"$portName"'
        : 'the selected MIDI port';
    final friendlyMessage = switch (code) {
      MvaveMidiErrorCode.portBusy =>
        'MIDI port $target is currently busy. Close CubeSuite, any DAW, or '
            'other MIDI monitor holding the pedal and try again.',
      MvaveMidiErrorCode.portNotFound =>
        'MIDI port $target was not found or is disconnected. '
            'Reconnect the pedal and refresh ports.',
      MvaveMidiErrorCode.permissionDenied =>
        'Permission denied opening $target. Check OS MIDI/USB permissions.',
      MvaveMidiErrorCode.notSupported =>
        'USB-MIDI is not supported on this platform or device.',
      MvaveMidiErrorCode.disconnected =>
        'MIDI device disconnected: ${rawDetails ?? 'connection lost'}.',
      MvaveMidiErrorCode.portClosed =>
        'MIDI port is not open. Connect to the pedal first.',
      MvaveMidiErrorCode.invalidArgs =>
        rawDetails ?? 'Invalid MIDI command arguments.',
      MvaveMidiErrorCode.openFailed =>
        'Could not open $target${rawDetails != null ? ': $rawDetails' : '.'}',
      MvaveMidiErrorCode.sendFailed =>
        'Failed to send MIDI SysEx${rawDetails != null ? ': $rawDetails' : '.'}',
      MvaveMidiErrorCode.unknown =>
        rawDetails ?? 'Unexpected MIDI bridge error (${error.code}).',
    };
    return MvaveMidiBridgeException(
      code: code,
      message: friendlyMessage,
      details: rawDetails,
    );
  }

  @override
  String toString() => 'MvaveMidiBridgeException(${code.name}): $message';
}

/// Zero-dependency [MvaveMidiTransport] backed by `MethodChannel('baffle/midi')`.
///
/// Enforces [MvaveSafetyGuard.validateOutgoingSysEx] before forwarding any
/// bytes to native OS MIDI layers, defaults [readChunkSize] to `512` bytes
/// (verified on Linux Mint IR-BOX_010; configurable down to `128` bytes if a
/// platform needs a conservative fallback), and fails pending waiters
/// immediately on disconnect or close instead of hanging until timeout.
class MethodChannelMvaveTransport implements MvaveMidiTransport {
  MethodChannelMvaveTransport({
    MethodChannel? channel,
    DiagnosticLogger? logger,
    this.readChunkSize = defaultReadChunkSize,
  })  : _channel = channel ?? const MethodChannel(channelName),
        _logger = logger ?? DiagnosticLogger.instance {
    if (readChunkSize < 1 || readChunkSize > MvaveAddress.maxReadChunk) {
      throw ArgumentError.value(
        readChunkSize,
        'readChunkSize',
        'Read chunk size must be 1..${MvaveAddress.maxReadChunk} bytes.',
      );
    }
    _attachHandler();
  }

  /// Shared native platform channel name on Linux, Windows, and Android.
  static const String channelName = 'baffle/midi';

  /// Default READ (`0x23`) chunk size (`512` B; divides 8,192 B slots into 16
  /// exact chunks and sits well below `MvaveAddress.maxReadChunk` = 1,000 B
  /// and native 4,096 B RX buffers). Pass `readChunkSize: 128` to the
  /// constructor if a platform needs the conservative fallback.
  static const int defaultReadChunkSize = 512;

  /// Maximum queued unread SysEx messages retained in memory.
  static const int maxQueuedMessages = 256;

  final MethodChannel _channel;
  final DiagnosticLogger _logger;

  /// Preferred READ (`0x23`) chunk size for clients using this transport.
  final int readChunkSize;

  final MvaveSysExAssembler _assembler = MvaveSysExAssembler();
  final Queue<Uint8List> _rxQueue = Queue<Uint8List>();
  final StreamController<String> _disconnectController =
      StreamController<String>.broadcast();

  bool _isOpen = false;
  bool _isDisposed = false;
  bool _handlerAttached = false;
  MidiPortInfo? _activeInputPort;
  MidiPortInfo? _activeOutputPort;

  Completer<Uint8List>? _rxWaiter;
  Timer? _rxTimer;

  /// Broadcast stream emitting disconnect reasons when the pedal unplugs or a
  /// native read/write loop fails.
  Stream<String> get onDisconnected => _disconnectController.stream;

  @override
  bool get isOpen => _isOpen;

  @override
  MidiPortInfo? get activeInputPort => _activeInputPort;

  @override
  MidiPortInfo? get activeOutputPort => _activeOutputPort;

  /// Returns `true` when the current OS provides a native `baffle/midi` bridge.
  Future<bool> isSupported() async {
    try {
      final supported = await _channel.invokeMethod<bool>('isSupported');
      return supported ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// Read-only port probe safe to call on a periodic hotplug timer without
  /// installing or replacing the [MethodChannel] callback handler used by an
  /// active [MethodChannelMvaveTransport] instance.
  ///
  /// Invokes `listPorts` directly (all native bridges return an empty list when
  /// MIDI is unsupported), applies [timeout], and never calls
  /// `setMethodCallHandler`, `openPort`, `closePort`, or `sendSysEx`.
  static Future<List<MidiPortInfo>> probePorts({
    MethodChannel channel = const MethodChannel(channelName),
    Duration timeout = const Duration(milliseconds: 500),
  }) async {
    try {
      final rawList = await channel
          .invokeMethod<List<Object?>>('listPorts')
          .timeout(timeout);
      return _parsePortList(rawList);
    } on MissingPluginException {
      return const <MidiPortInfo>[];
    } on PlatformException {
      return const <MidiPortInfo>[];
    } on TimeoutException {
      return const <MidiPortInfo>[];
    }
  }

  static List<MidiPortInfo> _parsePortList(List<Object?>? rawList) {
    if (rawList == null) {
      return const <MidiPortInfo>[];
    }
    final ports = <MidiPortInfo>[];
    for (final item in rawList) {
      if (item is! Map) {
        continue;
      }
      final rawId = item['id'];
      final rawName = item['name'];
      if (rawId is! String || rawId.isEmpty) {
        continue;
      }
      final name = rawName is String && rawName.trim().isNotEmpty
          ? rawName.trim()
          : rawId;
      final isInput = item['isInput'] is bool ? item['isInput'] as bool : false;
      final isOutput =
          item['isOutput'] is bool ? item['isOutput'] as bool : false;
      ports.add(
        MidiPortInfo(
          id: rawId,
          name: name,
          isInput: isInput,
          isOutput: isOutput,
        ),
      );
    }
    return List<MidiPortInfo>.unmodifiable(ports);
  }

  /// Enumerates all MIDI ports reported by the native bridge.
  Future<List<MidiPortInfo>> listPorts() async {
    try {
      final rawList = await _channel.invokeMethod<List<Object?>>('listPorts');
      return _parsePortList(rawList);
    } on MissingPluginException {
      return const <MidiPortInfo>[];
    } on PlatformException catch (e) {
      throw MvaveMidiBridgeException.fromPlatformException(e);
    }
  }

  @override
  Future<List<MidiPortInfo>> listInputPorts() async {
    final ports = await listPorts();
    return ports.where((p) => p.isInput).toList(growable: false);
  }

  @override
  Future<List<MidiPortInfo>> listOutputPorts() async {
    final ports = await listPorts();
    return ports.where((p) => p.isOutput).toList(growable: false);
  }

  @override
  Future<void> open({
    required MidiPortInfo inputPort,
    required MidiPortInfo outputPort,
  }) async {
    _ensureNotDisposed();
    _attachHandler();
    if (inputPort.id != outputPort.id) {
      throw MvaveMidiBridgeException(
        code: MvaveMidiErrorCode.invalidArgs,
        message: 'Native MIDI bridge expects a paired bidirectional port '
            '(got input "${inputPort.id}" and output "${outputPort.id}").',
      );
    }
    try {
      await _channel.invokeMethod<void>(
        'openPort',
        <String, Object?>{'portId': inputPort.id},
      );
      _assembler.reset();
      _rxQueue.clear();
      _activeInputPort = inputPort;
      _activeOutputPort = outputPort;
      _isOpen = true;
      _logger.info(
        LogCategory.midi,
        'Opened native MIDI port "${inputPort.name}" (${inputPort.id}).',
      );
    } on MissingPluginException {
      throw const MvaveMidiBridgeException(
        code: MvaveMidiErrorCode.notSupported,
        message: 'USB-MIDI is not supported on this platform or device.',
      );
    } on PlatformException catch (e) {
      throw MvaveMidiBridgeException.fromPlatformException(
        e,
        portName: inputPort.name,
      );
    }
  }

  @override
  Future<void> close() async {
    final wasOpen = _isOpen;
    _isOpen = false;
    _activeInputPort = null;
    _activeOutputPort = null;
    _assembler.reset();
    _rxQueue.clear();
    _failPendingWaiter(
      const MvaveMidiBridgeException(
        code: MvaveMidiErrorCode.portClosed,
        message: 'MIDI port was closed.',
      ),
    );
    try {
      await _channel.invokeMethod<void>('closePort');
    } on MissingPluginException {
      // Ignore on unsupported platforms.
    } on PlatformException catch (e) {
      _logger.warn(
        LogCategory.midi,
        'Warning while closing MIDI port: ${e.message ?? e.code}.',
      );
    }
    if (wasOpen) {
      _logger.info(LogCategory.midi, 'Closed native MIDI port.');
    }
  }

  @override
  Future<void> sendSysEx(Uint8List sysexMessage) async {
    // Hard safety gate enforced at the transport boundary as well as client.
    MvaveSafetyGuard.validateOutgoingSysEx(sysexMessage);

    if (!_isOpen) {
      throw const MvaveMidiBridgeException(
        code: MvaveMidiErrorCode.portClosed,
        message: 'MIDI port is not open. Connect to the pedal first.',
      );
    }

    try {
      await _channel.invokeMethod<void>(
        'sendSysEx',
        <String, Object?>{'bytes': Uint8List.fromList(sysexMessage)},
      );
    } on MissingPluginException {
      throw const MvaveMidiBridgeException(
        code: MvaveMidiErrorCode.notSupported,
        message: 'USB-MIDI is not supported on this platform or device.',
      );
    } on PlatformException catch (e) {
      throw MvaveMidiBridgeException.fromPlatformException(
        e,
        portName: _activeOutputPort?.name,
      );
    }
  }

  @override
  Future<Uint8List> receiveSysEx({required Duration timeout}) {
    if (!_isOpen) {
      return Future<Uint8List>.error(
        const MvaveMidiBridgeException(
          code: MvaveMidiErrorCode.portClosed,
          message: 'MIDI port is not open. Connect to the pedal first.',
        ),
      );
    }
    if (_rxQueue.isNotEmpty) {
      return Future<Uint8List>.value(_rxQueue.removeFirst());
    }
    if (_rxWaiter != null && !_rxWaiter!.isCompleted) {
      return Future<Uint8List>.error(
        const MvaveMidiException(
          'Concurrent receiveSysEx calls are not permitted.',
        ),
      );
    }

    final completer = Completer<Uint8List>();
    _rxWaiter = completer;
    _rxTimer?.cancel();
    _rxTimer = Timer(timeout, () {
      if (_rxWaiter == completer && !completer.isCompleted) {
        _rxWaiter = null;
        _rxTimer = null;
        completer.completeError(
          MvaveTimeoutException(
            'Timed out waiting for M-Vave SysEx reply after '
            '${timeout.inMilliseconds} ms.',
          ),
        );
      }
    });
    return completer.future;
  }

  /// Releases native channel callbacks, closes any active port, and closes the
  /// disconnect stream. Safe to call multiple times.
  Future<void> dispose() async {
    if (_isDisposed) {
      return;
    }
    _isDisposed = true;
    await close();
    _detachHandler();
    await _disconnectController.close();
  }

  void _ensureNotDisposed() {
    if (_isDisposed) {
      throw const MvaveMidiBridgeException(
        code: MvaveMidiErrorCode.portClosed,
        message: 'MIDI transport has been disposed.',
      );
    }
  }

  void _attachHandler() {
    if (_handlerAttached || _isDisposed) {
      return;
    }
    _channel.setMethodCallHandler(_handleNativeCall);
    _handlerAttached = true;
  }

  void _detachHandler() {
    if (!_handlerAttached) {
      return;
    }
    _handlerAttached = false;
    try {
      _channel.setMethodCallHandler(null);
    } catch (_) {
      // Ignore teardown errors during shutdown.
    }
  }

  Future<Object?> _handleNativeCall(MethodCall call) async {
    if (_isDisposed) {
      return null;
    }

    switch (call.method) {
      case 'onSysEx':
        _handleIncomingSysEx(call.arguments);
        return null;
      case 'onDisconnected':
        final reason = call.arguments is String &&
                (call.arguments as String).trim().isNotEmpty
            ? (call.arguments as String).trim()
            : 'MIDI device disconnected.';
        _handleDisconnected(reason);
        return null;
      default:
        _logger.debug(
          LogCategory.midi,
          'Ignored unexpected native callback "${call.method}" on $channelName.',
        );
        return null;
    }
  }

  void _handleIncomingSysEx(Object? payload) {
    if (!_isOpen) {
      return;
    }
    final List<int> rawBytes;
    if (payload is Uint8List) {
      rawBytes = payload;
    } else if (payload is List) {
      final converted = <int>[];
      for (final entry in payload) {
        if (entry is int) {
          converted.add(entry & 0xFF);
        } else {
          return;
        }
      }
      rawBytes = converted;
    } else {
      return;
    }

    if (rawBytes.isEmpty) {
      return;
    }

    final completed = _assembler.feed(rawBytes);
    for (final message in completed) {
      final waiter = _rxWaiter;
      if (waiter != null && !waiter.isCompleted) {
        _rxWaiter = null;
        _rxTimer?.cancel();
        _rxTimer = null;
        waiter.complete(message);
      } else {
        if (_rxQueue.length >= maxQueuedMessages) {
          _rxQueue.removeFirst();
        }
        _rxQueue.addLast(message);
      }
    }
  }

  void _handleDisconnected(String reason) {
    final wasOpen = _isOpen;
    _isOpen = false;
    _activeInputPort = null;
    _activeOutputPort = null;
    _assembler.reset();
    _rxQueue.clear();
    _failPendingWaiter(
      MvaveMidiBridgeException(
        code: MvaveMidiErrorCode.disconnected,
        message: 'MIDI device disconnected: $reason',
        details: reason,
      ),
    );
    if (wasOpen) {
      _logger.warn(LogCategory.midi, 'MIDI device disconnected: $reason');
    }
    if (!_disconnectController.isClosed) {
      _disconnectController.add(reason);
    }
  }

  void _failPendingWaiter(Object error) {
    _rxTimer?.cancel();
    _rxTimer = null;
    final waiter = _rxWaiter;
    _rxWaiter = null;
    if (waiter != null && !waiter.isCompleted) {
      waiter.completeError(error);
    }
  }
}
