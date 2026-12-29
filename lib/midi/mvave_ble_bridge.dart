// Zero-dependency Android-only BLE GATT bridge & strictly read-only hardware
// probe runner for the M-Vave IR Box (Milestone 7B spike).
//
// Safety invariants:
// - Linux, Windows, macOS, and web report `isSupported == false` and no-op.
// - Enforces `MvaveSafetyGuard.validateBleUuid` and blocks OTA UUIDs
//   (`0000ae00`, `0000ae01`, `0000ae02`) unconditionally.
// - Enforces `MvaveSafetyGuard.validateOutgoingRawFrame` PLUS an explicit
//   Milestone 7B read-only command allowlist permitting ONLY `0x11` (query)
//   and `0x23` (READ). Zero writes, refreshes, selects, saves, or erases.

import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../services/diagnostic_logger.dart';
import 'mvave_preset_codec.dart';
import 'mvave_protocol.dart';
import 'mvave_raw_frame_assembler.dart';
import 'mvave_read_benchmark.dart';

/// Explicit Milestone 7B read-only command allowlist for outgoing BLE frames.
const Set<int> mvaveBleReadOnlyAllowedCommands = <int>{
  MvaveCommand.query, // 0x11
  MvaveCommand.read, // 0x23
};

/// Validates an outgoing raw M-Vave frame for Milestone 7B strictly read-only
/// BLE operation.
///
/// Enforces [MvaveSafetyGuard.validateOutgoingRawFrame] AND rejects every
/// command opcode outside [mvaveBleReadOnlyAllowedCommands] (`0x11`, `0x23`).
void validateBleReadOnlyOutgoingRawFrame(Uint8List rawFrame) {
  MvaveSafetyGuard.validateOutgoingRawFrame(rawFrame);
  final cmd = rawFrame[2];
  if (!mvaveBleReadOnlyAllowedCommands.contains(cmd)) {
    final hex = cmd.toRadixString(16).toUpperCase().padLeft(2, '0');
    throw MvaveSafetyException(
      'Milestone 7B BLE spike is strictly read-only: refusing outgoing command '
      '0x$hex (only 0x11 query and 0x23 READ are permitted).',
    );
  }
}

/// Validates that [uuid] is not a forbidden M-Vave BLE OTA UUID (`ae00`–`ae02`).
void validateBleDataUuid(String uuid) {
  MvaveSafetyGuard.validateBleUuid(uuid);
}

/// Structured error codes returned by native `baffle/ble` (`BleBridge.kt`) or
/// raised by [MvaveBleBridge].
enum MvaveBleErrorCode {
  notSupported,
  permissionDenied,
  bluetoothOff,
  invalidArgs,
  connectFailed,
  serviceNotFound,
  charNotFound,
  otaBlocked,
  writeFailed,
  notConnected,
  busy,
  timeout,
  unknown;

  static MvaveBleErrorCode fromNativeCode(String? rawCode) {
    return switch (rawCode) {
      'notSupported' => MvaveBleErrorCode.notSupported,
      'permissionDenied' => MvaveBleErrorCode.permissionDenied,
      'bluetoothOff' => MvaveBleErrorCode.bluetoothOff,
      'invalidArgs' => MvaveBleErrorCode.invalidArgs,
      'connectFailed' => MvaveBleErrorCode.connectFailed,
      'serviceNotFound' => MvaveBleErrorCode.serviceNotFound,
      'charNotFound' => MvaveBleErrorCode.charNotFound,
      'otaBlocked' => MvaveBleErrorCode.otaBlocked,
      'writeFailed' => MvaveBleErrorCode.writeFailed,
      'notConnected' => MvaveBleErrorCode.notConnected,
      'busy' => MvaveBleErrorCode.busy,
      'timeout' => MvaveBleErrorCode.timeout,
      _ => MvaveBleErrorCode.unknown,
    };
  }
}

/// Typed exception raised by [MvaveBleBridge] for BLE channel and GATT errors.
class MvaveBleException implements Exception {
  const MvaveBleException({
    required this.code,
    required this.message,
    this.details,
  });

  final MvaveBleErrorCode code;
  final String message;
  final String? details;

  factory MvaveBleException.fromPlatformException(PlatformException error) {
    final code = MvaveBleErrorCode.fromNativeCode(error.code);
    return MvaveBleException(
      code: code,
      message: error.message ?? 'BLE bridge error (${error.code}).',
      details: error.details?.toString(),
    );
  }

  @override
  String toString() => 'MvaveBleException(${code.name}): $message';
}

/// Single peripheral seen during an Android BLE scan.
class MvaveBleScanDevice {
  const MvaveBleScanDevice({
    required this.address,
    required this.name,
    required this.rssi,
    required this.serviceUuids,
    required this.seenAt,
  });

  final String address;
  final String name;
  final int rssi;
  final List<String> serviceUuids;
  final DateTime seenAt;

  /// True if `ae40` (`0000ae40-0000-1000-8000-00805f9b34fb`) appeared in ADV.
  bool get advertisesAe40 {
    for (final uuid in serviceUuids) {
      final norm = uuid.trim().toLowerCase();
      if (norm == 'ae40' ||
          norm == '0xae40' ||
          norm == '0000ae40' ||
          norm == MvaveSafetyGuard.bleDataServiceUuid ||
          norm.startsWith('0000ae40-')) {
        return true;
      }
    }
    return false;
  }

  /// True if the advertised name or service UUIDs suggest an M-Vave IR Box.
  bool get isLikelyMvaveDevice {
    if (advertisesAe40) return true;
    final upper = name.toUpperCase();
    return upper.contains('IR-BOX') ||
        upper.contains('IR BOX') ||
        upper.contains('SINCO') ||
        upper.contains('M-VAVE') ||
        upper.contains('MVAVE');
  }

  String get displayName => name.trim().isNotEmpty ? name.trim() : '(Unnamed BLE)';
}

/// GATT connection & negotiation metadata returned by `BleBridge.kt`.
class MvaveBleConnectionInfo {
  const MvaveBleConnectionInfo({
    required this.address,
    required this.mtu,
    required this.payloadSize,
    required this.writeCharProperties,
    required this.writeCharPropertiesText,
    required this.selectedWriteType,
    required this.notifyCharProperties,
    required this.notifyCharPropertiesText,
    required this.servicesSummary,
    required this.otaServicePresent,
    required this.cccdWriteTimeMs,
    this.androidSdkInt,
    this.deviceModel,
  });

  final String address;
  final int mtu;
  final int payloadSize;
  final int writeCharProperties;
  final String writeCharPropertiesText;
  final String selectedWriteType;
  final int notifyCharProperties;
  final String notifyCharPropertiesText;
  final String servicesSummary;
  final bool otaServicePresent;
  final int cccdWriteTimeMs;
  final int? androidSdkInt;
  final String? deviceModel;

  factory MvaveBleConnectionInfo.fromMap(
    Map<Object?, Object?> raw, {
    required String fallbackAddress,
  }) {
    int readInt(String key, int fallback) {
      final v = raw[key];
      if (v is int) return v;
      if (v is num) return v.toInt();
      return fallback;
    }

    String readStr(String key, String fallback) {
      final v = raw[key];
      return v is String ? v : fallback;
    }

    final mtu = readInt('mtu', 23);
    final payloadSize = readInt('payloadSize', mtu > 23 ? mtu - 3 : 20);
    final writeProps = readInt('writeCharProperties', 0);
    final notifyProps = readInt('notifyCharProperties', 0);
    final sdkRaw = raw['androidSdkInt'];
    final modelRaw = raw['deviceModel'];

    return MvaveBleConnectionInfo(
      address: readStr('address', fallbackAddress),
      mtu: mtu,
      payloadSize: payloadSize,
      writeCharProperties: writeProps,
      writeCharPropertiesText: readStr(
        'writeCharPropertiesText',
        '0x${writeProps.toRadixString(16)}',
      ),
      selectedWriteType: readStr('selectedWriteType', 'WRITE_TYPE_DEFAULT'),
      notifyCharProperties: notifyProps,
      notifyCharPropertiesText: readStr(
        'notifyCharPropertiesText',
        '0x${notifyProps.toRadixString(16)}',
      ),
      servicesSummary: readStr('servicesSummary', ''),
      otaServicePresent: raw['otaServicePresent'] == true,
      cccdWriteTimeMs: readInt('cccdWriteTimeMs', 0),
      androidSdkInt: sdkRaw is num ? sdkRaw.toInt() : null,
      deviceModel: modelRaw is String && modelRaw.trim().isNotEmpty
          ? modelRaw.trim()
          : null,
    );
  }
}

/// Zero-dependency Dart wrapper over Android `MethodChannel('baffle/ble')`.
///
/// Reports `isSupported == false` and cleanly no-ops on Linux, Windows, macOS,
/// and web.
class MvaveBleBridge {
  MvaveBleBridge({
    MethodChannel? channel,
    DiagnosticLogger? logger,
    bool? isAndroidOverride,
  })  : _channel = channel ?? const MethodChannel(channelName),
        _logger = logger ?? DiagnosticLogger.instance,
        _isAndroid = isAndroidOverride ?? isAndroidPlatform {
    if (_isAndroid) {
      _attachHandler();
    }
  }

  static const String channelName = 'baffle/ble';

  static bool get isAndroidPlatform =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  final MethodChannel _channel;
  final DiagnosticLogger _logger;
  final bool _isAndroid;

  final StreamController<MvaveBleScanDevice> _scanController =
      StreamController<MvaveBleScanDevice>.broadcast();
  final StreamController<Uint8List> _rawBytesController =
      StreamController<Uint8List>.broadcast();
  final StreamController<String> _diagnosticController =
      StreamController<String>.broadcast();
  final StreamController<String> _disconnectController =
      StreamController<String>.broadcast();

  bool _handlerAttached = false;
  bool _isDisposed = false;

  Stream<MvaveBleScanDevice> get onScanResult => _scanController.stream;
  Stream<Uint8List> get onRawBytes => _rawBytesController.stream;
  Stream<String> get onDiagnostic => _diagnosticController.stream;
  Stream<String> get onDisconnected => _disconnectController.stream;

  /// Returns `false` on non-Android platforms or Android devices without BLE.
  Future<bool> isSupported() async {
    if (!_isAndroid || _isDisposed) {
      return false;
    }
    try {
      final supported = await _channel.invokeMethod<bool>('isSupported');
      return supported ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<bool> hasPermissions() async {
    if (!_isAndroid || _isDisposed) {
      return false;
    }
    try {
      final granted = await _channel.invokeMethod<bool>('hasPermissions');
      return granted ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<bool> requestPermissions() async {
    if (!_isAndroid || _isDisposed) {
      return false;
    }
    try {
      final granted = await _channel.invokeMethod<bool>('requestPermissions');
      return granted ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException catch (e) {
      throw MvaveBleException.fromPlatformException(e);
    }
  }

  Future<bool> isBluetoothEnabled() async {
    if (!_isAndroid || _isDisposed) {
      return false;
    }
    try {
      final enabled = await _channel.invokeMethod<bool>('isBluetoothEnabled');
      return enabled ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<void> startScan({
    Duration timeout = const Duration(seconds: 12),
  }) async {
    _assertAndroidSupported();
    _attachHandler();
    try {
      await _channel.invokeMethod<void>(
        'startScan',
        <String, Object?>{'timeoutMs': timeout.inMilliseconds},
      );
    } on MissingPluginException {
      throw const MvaveBleException(
        code: MvaveBleErrorCode.notSupported,
        message: 'BLE is not supported on this platform.',
      );
    } on PlatformException catch (e) {
      throw MvaveBleException.fromPlatformException(e);
    }
  }

  Future<void> stopScan() async {
    if (!_isAndroid || _isDisposed) {
      return;
    }
    try {
      await _channel.invokeMethod<void>('stopScan');
    } on MissingPluginException {
      // Safe no-op.
    } on PlatformException catch (e) {
      _logger.warn(LogCategory.midi, 'BLE stopScan warning: ${e.message ?? e.code}');
    }
  }

  /// Connects to [address] and binds ONLY the verified M-Vave data GATT UUIDs
  /// (`ae40` / `ae41` / `ae42`), never OTA UUIDs (`ae00`–`ae02`).
  Future<MvaveBleConnectionInfo> connect(
    String address, {
    String? preferredWriteType,
  }) async {
    _assertAndroidSupported();
    _attachHandler();

    // Enforce OTA UUID denylist before issuing any GATT connect call.
    validateBleDataUuid(MvaveSafetyGuard.bleDataServiceUuid);
    validateBleDataUuid(MvaveSafetyGuard.bleDataWriteCharUuid);
    validateBleDataUuid(MvaveSafetyGuard.bleDataNotifyCharUuid);

    final trimmed = address.trim();
    if (trimmed.isEmpty) {
      throw const MvaveBleException(
        code: MvaveBleErrorCode.invalidArgs,
        message: 'BLE connect requires a non-empty device address.',
      );
    }

    try {
      final args = <String, Object?>{
        'address': trimmed,
        if (preferredWriteType != null && preferredWriteType.isNotEmpty)
          'preferredWriteType': preferredWriteType,
      };
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'connect',
        args,
      );
      if (raw == null) {
        throw const MvaveBleException(
          code: MvaveBleErrorCode.connectFailed,
          message: 'Native BLE connect returned null metadata.',
        );
      }
      return MvaveBleConnectionInfo.fromMap(raw, fallbackAddress: trimmed);
    } on MissingPluginException {
      throw const MvaveBleException(
        code: MvaveBleErrorCode.notSupported,
        message: 'BLE is not supported on this platform.',
      );
    } on PlatformException catch (e) {
      throw MvaveBleException.fromPlatformException(e);
    }
  }

  Future<void> disconnect() async {
    if (!_isAndroid || _isDisposed) {
      return;
    }
    try {
      await _channel.invokeMethod<void>('disconnect');
    } on MissingPluginException {
      // Safe no-op.
    } on PlatformException catch (e) {
      _logger.warn(LogCategory.midi, 'BLE disconnect warning: ${e.message ?? e.code}');
    }
  }

  /// Sends a raw M-Vave `00 59` frame over BLE (`ae41`) after enforcing
  /// [validateBleReadOnlyOutgoingRawFrame] and [MvaveSafetyGuard.validateBleUuid].
  ///
  /// Strictly rejects any write/save/refresh/select/erase/OTA frame before
  /// touching the native channel.
  Future<void> sendRawBytes(
    Uint8List rawFrame, {
    String? writeType,
  }) async {
    // Hard read-only & OTA safety gates BEFORE platform checks or channel I/O.
    validateBleDataUuid(MvaveSafetyGuard.bleDataServiceUuid);
    validateBleDataUuid(MvaveSafetyGuard.bleDataWriteCharUuid);
    validateBleDataUuid(MvaveSafetyGuard.bleDataNotifyCharUuid);
    validateBleReadOnlyOutgoingRawFrame(rawFrame);

    _assertAndroidSupported();

    try {
      await _channel.invokeMethod<void>(
        'sendRawBytes',
        <String, Object?>{
          'bytes': Uint8List.fromList(rawFrame),
          if (writeType != null && writeType.isNotEmpty) 'writeType': writeType,
        },
      );
    } on MissingPluginException {
      throw const MvaveBleException(
        code: MvaveBleErrorCode.notSupported,
        message: 'BLE is not supported on this platform.',
      );
    } on PlatformException catch (e) {
      throw MvaveBleException.fromPlatformException(e);
    }
  }

  Future<void> dispose() async {
    if (_isDisposed) {
      return;
    }
    _isDisposed = true;
    await stopScan();
    await disconnect();
    _detachHandler();
    await _scanController.close();
    await _rawBytesController.close();
    await _diagnosticController.close();
    await _disconnectController.close();
  }

  void _assertAndroidSupported() {
    if (!_isAndroid) {
      throw const MvaveBleException(
        code: MvaveBleErrorCode.notSupported,
        message: 'BLE is supported on Android only (desktop uses USB-MIDI).',
      );
    }
    if (_isDisposed) {
      throw const MvaveBleException(
        code: MvaveBleErrorCode.notConnected,
        message: 'BLE bridge has been disposed.',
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
      // Ignore teardown errors.
    }
  }

  Future<Object?> _handleNativeCall(MethodCall call) async {
    if (_isDisposed) return null;

    switch (call.method) {
      case 'onScanResult':
        final args = call.arguments;
        if (args is Map) {
          final address = args['address'];
          if (address is String && address.isNotEmpty) {
            final name = args['name'] is String ? args['name'] as String : '';
            final rssi = args['rssi'] is num ? (args['rssi'] as num).toInt() : -100;
            final uuidsRaw = args['serviceUuids'];
            final uuids = <String>[];
            if (uuidsRaw is List) {
              for (final item in uuidsRaw) {
                if (item is String && item.isNotEmpty) {
                  uuids.add(item.toLowerCase());
                }
              }
            }
            if (!_scanController.isClosed) {
              _scanController.add(
                MvaveBleScanDevice(
                  address: address,
                  name: name,
                  rssi: rssi,
                  serviceUuids: List<String>.unmodifiable(uuids),
                  seenAt: DateTime.now(),
                ),
              );
            }
          }
        }
        return null;

      case 'onRawBytes':
        final bytes = _coerceBytes(call.arguments);
        if (bytes != null && bytes.isNotEmpty && !_rawBytesController.isClosed) {
          _rawBytesController.add(bytes);
        }
        return null;

      case 'onDiagnostic':
        if (call.arguments is String) {
          final msg = (call.arguments as String).trim();
          if (msg.isNotEmpty) {
            _logger.debug(LogCategory.midi, '[BLE] $msg');
            if (!_diagnosticController.isClosed) {
              _diagnosticController.add(msg);
            }
          }
        }
        return null;

      case 'onDisconnected':
        final reason = call.arguments is String &&
                (call.arguments as String).trim().isNotEmpty
            ? (call.arguments as String).trim()
            : 'BLE peripheral disconnected.';
        _logger.warn(LogCategory.midi, '[BLE] $reason');
        if (!_disconnectController.isClosed) {
          _disconnectController.add(reason);
        }
        return null;

      default:
        return null;
    }
  }

  Uint8List? _coerceBytes(Object? payload) {
    if (payload is Uint8List) return payload;
    if (payload is List) {
      final out = Uint8List(payload.length);
      for (int i = 0; i < payload.length; i++) {
        final item = payload[i];
        if (item is! int) return null;
        out[i] = item & 0xFF;
      }
      return out;
    }
    return null;
  }
}

/// Single attempt outcome during the post-CCCD `0x11` settle-delay probe.
class MvaveBleQueryAttemptResult {
  const MvaveBleQueryAttemptResult({
    required this.attemptNumber,
    required this.targetSettleMs,
    required this.actualElapsedSinceCccdMs,
    required this.roundTripMs,
    required this.succeeded,
    this.rawReplyHex,
    this.deviceName,
    this.parsedSummary,
    this.error,
  });

  final int attemptNumber;
  final int targetSettleMs;
  final int actualElapsedSinceCccdMs;
  final double roundTripMs;
  final bool succeeded;
  final String? rawReplyHex;
  final String? deviceName;
  final String? parsedSummary;
  final String? error;
}

/// Snapshot of [MvaveRawFrameAssembler] counters for a single read probe.
class MvaveBleAssemblerStats {
  const MvaveBleAssemblerStats({
    required this.bytesReceived,
    required this.framesEmitted,
    required this.resyncDrops,
    required this.checksumErrors,
  });

  final int bytesReceived;
  final int framesEmitted;
  final int resyncDrops;
  final int checksumErrors;
}

/// Outcome of a read-only `0x23` BLE read probe (544 B name table or 128 B slot).
class MvaveBleReadProbeResult {
  const MvaveBleReadProbeResult({
    required this.label,
    required this.regionType,
    required this.address,
    required this.requestedBytes,
    required this.succeeded,
    required this.elapsedMs,
    required this.notificationCount,
    required this.receivedBytes,
    required this.assemblerStats,
    this.crc32,
    this.bytesPerSecond,
    this.detailSummary,
    this.error,
  });

  final String label;
  final int regionType;
  final int address;
  final int requestedBytes;
  final bool succeeded;
  final double elapsedMs;
  final int notificationCount;
  final int receivedBytes;
  final MvaveBleAssemblerStats assemblerStats;
  final int? crc32;
  final double? bytesPerSecond;
  final String? detailSummary;
  final String? error;
}

/// Full structured report emitted by [runMvaveBleProbe].
class MvaveBleProbeReport {
  const MvaveBleProbeReport({
    required this.startedAt,
    required this.completedAt,
    required this.targetAddress,
    required this.queryAttempts,
    required this.totalAssemblerStats,
    required this.diagnosticLines,
    this.scannedDevice,
    this.connectionInfo,
    this.connectElapsedMs,
    this.connectError,
    this.nameTableRead,
    this.slotChunkRead,
  });

  final DateTime startedAt;
  final DateTime completedAt;
  final String targetAddress;
  final MvaveBleScanDevice? scannedDevice;
  final MvaveBleConnectionInfo? connectionInfo;
  final double? connectElapsedMs;
  final String? connectError;
  final List<MvaveBleQueryAttemptResult> queryAttempts;
  final MvaveBleReadProbeResult? nameTableRead;
  final MvaveBleReadProbeResult? slotChunkRead;
  final MvaveBleAssemblerStats totalAssemblerStats;
  final List<String> diagnosticLines;

  bool get querySucceeded => queryAttempts.any((a) => a.succeeded);

  bool get allChecksPassed =>
      connectError == null &&
      querySucceeded &&
      (nameTableRead?.succeeded ?? false) &&
      (slotChunkRead?.succeeded ?? false);

  /// Formats a plain-text report suitable for `Clipboard.setData` sharing.
  String formatPlainTextReport() {
    final buf = StringBuffer()
      ..writeln('Baffle M-Vave BLE Hardware Probe Report (Read-Only, Milestone 7B)')
      ..writeln('Started   : ${startedAt.toUtc().toIso8601String()}')
      ..writeln('Completed : ${completedAt.toUtc().toIso8601String()}')
      ..writeln(
        'Host      : ${connectionInfo?.deviceModel ?? Platform.operatingSystem} '
        '(SDK ${connectionInfo?.androidSdkInt ?? 'n/a'} | '
        '${Platform.operatingSystemVersion})',
      )
      ..writeln(
        'Target    : ${scannedDevice?.displayName ?? '(direct address)'} '
        '[$targetAddress]'
        '${scannedDevice != null ? ' | RSSI ${scannedDevice!.rssi} dBm' : ''}',
      )
      ..writeln(
        'ADV Info  : ae40InAdv=${scannedDevice?.advertisesAe40 ?? false} | '
        'uuids=${scannedDevice == null || scannedDevice!.serviceUuids.isEmpty ? '(none)' : scannedDevice!.serviceUuids.join(', ')}',
      );

    if (connectError != null) {
      buf
        ..writeln()
        ..writeln('GATT Connect: FAIL ($connectError)');
    } else if (connectionInfo != null) {
      final info = connectionInfo!;
      buf
        ..writeln()
        ..writeln(
          'GATT Connect: PASS '
          '(${connectElapsedMs != null ? '${connectElapsedMs!.toStringAsFixed(1)} ms' : 'n/a'})',
        )
        ..writeln(
          'MTU / Payload : MTU=${info.mtu}, effectivePayload=${info.payloadSize} B, '
          'cccdWrite=${info.cccdWriteTimeMs} ms',
        )
        ..writeln(
          'Write Char    : ae41 props=0x${info.writeCharProperties.toRadixString(16)} '
          '(${info.writeCharPropertiesText}) | selected=${info.selectedWriteType}',
        )
        ..writeln(
          'Notify Char   : ae42 props=0x${info.notifyCharProperties.toRadixString(16)} '
          '(${info.notifyCharPropertiesText})',
        )
        ..writeln('OTA Service   : otaServicePresent=${info.otaServicePresent} (blocked; logged only)')
        ..writeln(
          'Services      : ${info.servicesSummary.isEmpty ? '(none)' : info.servicesSummary}',
        );
    }

    buf
      ..writeln()
      ..writeln('--- Step 1: Post-CCCD Settle Delay & 0x11 Query Probe ---');
    if (queryAttempts.isEmpty) {
      buf.writeln('(not run)');
    } else {
      for (final a in queryAttempts) {
        final status = a.succeeded ? 'PASS' : 'FAIL';
        buf.writeln(
          'Attempt ${a.attemptNumber} (target ${a.targetSettleMs} ms, '
          'sent at +${a.actualElapsedSinceCccdMs} ms post-CCCD): '
          '$status | RTT ${a.roundTripMs.toStringAsFixed(1)} ms',
        );
        if (a.succeeded) {
          buf
            ..writeln('  parsed : ${a.parsedSummary ?? a.deviceName ?? 'OK'}')
            ..writeln('  rawHex : ${a.rawReplyHex ?? ''}');
        } else if (a.error != null) {
          buf.writeln('  error  : ${a.error}');
        }
      }
    }

    buf
      ..writeln()
      ..writeln('--- Step 2: 544-Byte Name Table Read (type 5, 0x80000000) ---');
    _writeReadSection(buf, nameTableRead);

    buf
      ..writeln()
      ..writeln('--- Step 3: 128-Byte Slot 01 Raw Flash Read (type 5, 0x70000000) ---');
    _writeReadSection(buf, slotChunkRead);

    buf
      ..writeln()
      ..writeln(
        'Assembler Totals: bytes=${totalAssemblerStats.bytesReceived}, '
        'frames=${totalAssemblerStats.framesEmitted}, '
        'resyncDrops=${totalAssemblerStats.resyncDrops}, '
        'checksumErrors=${totalAssemblerStats.checksumErrors}',
      );

    if (diagnosticLines.isNotEmpty) {
      buf
        ..writeln()
        ..writeln('--- Native / Probe Diagnostics (${diagnosticLines.length}) ---');
      for (final line in diagnosticLines) {
        buf.writeln('  $line');
      }
    }

    return buf.toString().trimRight();
  }

  void _writeReadSection(StringBuffer buf, MvaveBleReadProbeResult? result) {
    if (result == null) {
      buf.writeln('(not run)');
      return;
    }
    final status = result.succeeded ? 'PASS' : 'FAIL';
    final addrHex =
        '0x${result.address.toRadixString(16).toUpperCase().padLeft(8, '0')}';
    buf.writeln(
      '${result.label}: $status | type=${result.regionType} addr=$addrHex '
      'req=${result.requestedBytes} B got=${result.receivedBytes} B | '
      '${result.elapsedMs.toStringAsFixed(1)} ms'
      '${result.bytesPerSecond != null ? ' (${result.bytesPerSecond!.toStringAsFixed(0)} B/s)' : ''}',
    );
    buf.writeln(
      '  notifications=${result.notificationCount} | '
      'CRC32=${result.crc32 != null ? formatCrc32Hex(result.crc32!) : 'n/a'} | '
      'assembler(bytes=${result.assemblerStats.bytesReceived}, '
      'frames=${result.assemblerStats.framesEmitted}, '
      'resync=${result.assemblerStats.resyncDrops}, '
      'csErr=${result.assemblerStats.checksumErrors})',
    );
    if (result.detailSummary != null && result.detailSummary!.isNotEmpty) {
      buf.writeln('  detail: ${result.detailSummary}');
    }
    if (result.error != null && result.error!.isNotEmpty) {
      buf.writeln('  error : ${result.error}');
    }
  }
}

/// Runs the Milestone 7B strictly read-only BLE hardware probe against a
/// scanned M-Vave IR Box peripheral.
///
/// 1. Connects & records GATT/MTU/`ae41`/`ae42`/OTA metadata.
/// 2. Probes post-CCCD settle delay before `0x11` succeeds (`300 ms` -> `1000 ms`
///    -> `3000 ms` total since CCCD write, `2 s` per-attempt timeout).
/// 3. Immediately reads the 544-byte name table (`type 5`, `0x80000000`, `544 B`)
///    in a single raw `0x23` request.
/// 4. Reads `128 B` from slot 01 raw preset flash (`type 5`, `0x70000000`,
///    `128 B`) to measure single-chunk BLE read throughput.
/// 5. Always disconnects cleanly in a `finally` block.
Future<MvaveBleProbeReport> runMvaveBleProbe({
  required MvaveBleBridge bridge,
  required String address,
  MvaveBleScanDevice? scannedDevice,
  DiagnosticLogger? logger,
  void Function(String line)? onProgress,
  String? preferredWriteType,
  Duration queryTimeout = const Duration(seconds: 2),
  Duration readTimeout = const Duration(seconds: 5),
  List<Duration> settleDelayTargets = const <Duration>[
    Duration(milliseconds: 300),
    Duration(milliseconds: 1000),
    Duration(milliseconds: 3000),
  ],
  Future<void> Function(Duration duration)? delay,
  DateTime Function()? nowProvider,
  bool disconnectOnComplete = true,
}) async {
  final log = logger ?? DiagnosticLogger.instance;
  final clock = nowProvider ?? DateTime.now;
  final sleep = delay ?? Future<void>.delayed;
  final startedAt = clock();
  final diagLines = <String>[];

  void emitProgress(String line) {
    diagLines.add(line);
    onProgress?.call(line);
  }

  final assembler = MvaveRawFrameAssembler();
  final frameQueue = Queue<Uint8List>();
  Completer<Uint8List>? frameWaiter;
  Timer? frameTimer;
  int activeStepNotificationCount = 0;

  void failWaiter(Object error) {
    frameTimer?.cancel();
    frameTimer = null;
    final w = frameWaiter;
    frameWaiter = null;
    if (w != null && !w.isCompleted) {
      w.completeError(error);
    }
  }

  Future<Uint8List> waitForNextFrame(Duration timeout) {
    if (frameQueue.isNotEmpty) {
      return Future<Uint8List>.value(frameQueue.removeFirst());
    }
    final completer = Completer<Uint8List>();
    frameWaiter = completer;
    frameTimer?.cancel();
    frameTimer = Timer(timeout, () {
      if (frameWaiter == completer && !completer.isCompleted) {
        frameWaiter = null;
        frameTimer = null;
        completer.completeError(
          MvaveTimeoutException(
            'Timed out waiting for BLE frame reply after ${timeout.inMilliseconds} ms.',
          ),
        );
      }
    });
    return completer.future;
  }

  final rawSub = bridge.onRawBytes.listen((chunk) {
    activeStepNotificationCount += 1;
    final frames = assembler.feed(chunk);
    for (final frame in frames) {
      final w = frameWaiter;
      if (w != null && !w.isCompleted) {
        frameWaiter = null;
        frameTimer?.cancel();
        frameTimer = null;
        w.complete(frame);
      } else {
        frameQueue.addLast(frame);
      }
    }
  });

  final diagSub = bridge.onDiagnostic.listen((msg) {
    diagLines.add('[native] $msg');
  });

  final disconnectSub = bridge.onDisconnected.listen((reason) {
    emitProgress('BLE disconnected unexpectedly: $reason');
    failWaiter(
      MvaveBleException(
        code: MvaveBleErrorCode.notConnected,
        message: 'BLE disconnected: $reason',
      ),
    );
  });

  MvaveBleConnectionInfo? connectionInfo;
  double? connectElapsedMs;
  String? connectError;
  final queryAttempts = <MvaveBleQueryAttemptResult>[];
  MvaveBleReadProbeResult? nameTableRead;
  MvaveBleReadProbeResult? slotChunkRead;

  try {
    emitProgress('Connecting to $address (read-only BLE probe)...');
    final connectWatch = Stopwatch()..start();
    try {
      connectionInfo = await bridge.connect(
        address,
        preferredWriteType: preferredWriteType,
      );
      connectWatch.stop();
      connectElapsedMs = connectWatch.elapsedMicroseconds / 1000.0;
    } catch (e) {
      connectWatch.stop();
      connectElapsedMs = connectWatch.elapsedMicroseconds / 1000.0;
      connectError = e.toString();
      emitProgress('Connection failed: $connectError');
      log.warn(LogCategory.midi, 'BLE probe connect failed ($address): $connectError');
      return MvaveBleProbeReport(
        startedAt: startedAt,
        completedAt: clock(),
        targetAddress: address,
        scannedDevice: scannedDevice,
        connectElapsedMs: connectElapsedMs,
        connectError: connectError,
        queryAttempts: const <MvaveBleQueryAttemptResult>[],
        totalAssemblerStats: MvaveBleAssemblerStats(
          bytesReceived: assembler.bytesReceived,
          framesEmitted: assembler.framesEmitted,
          resyncDrops: assembler.resyncDrops,
          checksumErrors: assembler.checksumErrors,
        ),
        diagnosticLines: List<String>.unmodifiable(diagLines),
      );
    }

    final cccdReadyWatch = Stopwatch()..start();
    emitProgress(
      'Connected: MTU=${connectionInfo.mtu} (payload ${connectionInfo.payloadSize} B), '
      'ae41=${connectionInfo.writeCharPropertiesText} (${connectionInfo.selectedWriteType}), '
      'ae42=${connectionInfo.notifyCharPropertiesText}, '
      'cccd=${connectionInfo.cccdWriteTimeMs} ms, '
      'otaPresent=${connectionInfo.otaServicePresent}.',
    );
    log.info(
      LogCategory.midi,
      'BLE probe connected to $address: MTU=${connectionInfo.mtu}, '
      'payload=${connectionInfo.payloadSize}B, '
      'writeType=${connectionInfo.selectedWriteType}, '
      'otaPresent=${connectionInfo.otaServicePresent}.',
    );

    // Step 1: Probe minimum post-CCCD settle delay before `0x11` succeeds.
    final queryFrame = buildMvaveQueryFrame();
    int simulatedElapsedMs = 0;

    for (int i = 0; i < settleDelayTargets.length; i++) {
      final target = settleDelayTargets[i];
      final realElapsedMs = cccdReadyWatch.elapsedMilliseconds;
      final effectiveElapsedMs =
          realElapsedMs > simulatedElapsedMs ? realElapsedMs : simulatedElapsedMs;
      final remainingMs = target.inMilliseconds - effectiveElapsedMs;
      if (remainingMs > 0) {
        emitProgress(
          'Waiting $remainingMs ms to reach ${target.inMilliseconds} ms post-CCCD settle target...',
        );
        await sleep(Duration(milliseconds: remainingMs));
        simulatedElapsedMs += remainingMs;
      }

      final sentAtMs = cccdReadyWatch.elapsedMilliseconds > simulatedElapsedMs
          ? cccdReadyWatch.elapsedMilliseconds
          : simulatedElapsedMs;

      frameQueue.clear();
      assembler.reset();
      activeStepNotificationCount = 0;

      emitProgress(
        'Sending 0x11 query (attempt ${i + 1}/${settleDelayTargets.length}, '
        '+$sentAtMs ms post-CCCD)...',
      );

      final rttWatch = Stopwatch()..start();
      try {
        await bridge.sendRawBytes(queryFrame);
        final rawReply = await waitForNextFrame(queryTimeout);
        rttWatch.stop();
        final rttMs = rttWatch.elapsedMicroseconds / 1000.0;
        final parsed = parseMvaveFrame(rawReply);

        final deviceName = parsed is MvaveQueryReplyFrame ? parsed.deviceName : null;
        final parsedSummary = switch (parsed) {
          MvaveQueryReplyFrame q =>
            'MvaveQueryReplyFrame(name="${q.deviceName}", body=${q.body.length} B)',
          MvaveAckFrame a => 'MvaveAckFrame(status=${a.status})',
          MvaveReadResponseFrame r =>
            'MvaveReadResponseFrame(type=${r.regionType}, len=${r.length})',
          MvaveOtherFrame o =>
            'MvaveOtherFrame(cmd=0x${o.command.toRadixString(16)}, body=${o.body.length} B)',
        };

        queryAttempts.add(
          MvaveBleQueryAttemptResult(
            attemptNumber: i + 1,
            targetSettleMs: target.inMilliseconds,
            actualElapsedSinceCccdMs: sentAtMs,
            roundTripMs: rttMs,
            succeeded: true,
            rawReplyHex: _formatHex(rawReply),
            deviceName: deviceName,
            parsedSummary: parsedSummary,
          ),
        );
        emitProgress(
          '0x11 query PASS on attempt ${i + 1} (+$sentAtMs ms post-CCCD, '
          'RTT ${rttMs.toStringAsFixed(1)} ms): $parsedSummary',
        );
        log.info(
          LogCategory.midi,
          'BLE probe 0x11 succeeded on attempt ${i + 1} (+$sentAtMs ms post-CCCD, '
          'RTT ${rttMs.toStringAsFixed(1)} ms): $parsedSummary',
        );
        break;
      } catch (e) {
        rttWatch.stop();
        final rttMs = rttWatch.elapsedMicroseconds / 1000.0;
        queryAttempts.add(
          MvaveBleQueryAttemptResult(
            attemptNumber: i + 1,
            targetSettleMs: target.inMilliseconds,
            actualElapsedSinceCccdMs: sentAtMs,
            roundTripMs: rttMs,
            succeeded: false,
            error: e.toString(),
          ),
        );
        emitProgress(
          '0x11 query attempt ${i + 1} failed (${rttMs.toStringAsFixed(1)} ms): $e',
        );
      }
    }

    // Steps 2 & 3 only run after 0x11 succeeds.
    if (queryAttempts.any((a) => a.succeeded)) {
      // Step 2: Single 544-byte name table READ (matching MvaveIrBoxClient.readNameTable).
      nameTableRead = await _runSingleReadProbe(
        bridge: bridge,
        label: 'Name Table (544 B)',
        regionType: MvaveRegionType.usr,
        address: MvaveAddress.nameTable,
        length: MvaveAddress.nameTableLength,
        timeout: readTimeout,
        assembler: assembler,
        frameQueue: frameQueue,
        waitForNextFrame: waitForNextFrame,
        resetNotifCounter: () => activeStepNotificationCount = 0,
        readNotifCounter: () => activeStepNotificationCount,
        emitProgress: emitProgress,
        summarizePayload: (data) {
          if (data.length != MvaveAddress.nameTableLength) {
            return 'Unexpected length ${data.length} B (expected ${MvaveAddress.nameTableLength} B)';
          }
          final names = parseMvaveNameTable(data);
          final named = <String>[];
          for (int idx = 0; idx < names.length; idx++) {
            final n = names[idx];
            if (n != null && n.isNotEmpty) {
              named.add('${formatDisplaySlot(idx)}:"$n"');
            }
          }
          final preview = named.take(4).join(', ');
          return '${named.length}/32 named slots'
              '${preview.isNotEmpty ? ' (sample: $preview)' : ''}';
        },
      );

      // Step 3: Single 128-byte raw READ of slot 01 offset 0 (0x70000000).
      slotChunkRead = await _runSingleReadProbe(
        bridge: bridge,
        label: 'Slot 01 Flash Header (128 B)',
        regionType: MvaveRegionType.usr,
        address: MvaveAddress.rawFlashBase,
        length: mvaveBenchmarkBaselineChunkSize,
        timeout: readTimeout,
        assembler: assembler,
        frameQueue: frameQueue,
        waitForNextFrame: waitForNextFrame,
        resetNotifCounter: () => activeStepNotificationCount = 0,
        readNotifCounter: () => activeStepNotificationCount,
        emitProgress: emitProgress,
        summarizePayload: (data) {
          final hasPatchMagic = _matchesBytesAt(
            data,
            MvavePresetLayout.patchMagicOffset,
            MvavePresetLayout.patchMagic,
          );
          final hasCabMagic = _matchesBytesAt(
            data,
            MvavePresetLayout.irBlockOffset,
            MvavePresetLayout.cabMagic,
          );
          final slotName = data.length >= MvavePresetLayout.nameStride
              ? (decodeMvaveNameField(
                    Uint8List.sublistView(data, 0, MvavePresetLayout.nameStride),
                  ) ??
                  '(empty)')
              : '(short)';
          return 'name="$slotName", patchMagic=$hasPatchMagic, cabMagic=$hasCabMagic';
        },
      );
    }

    final report = MvaveBleProbeReport(
      startedAt: startedAt,
      completedAt: clock(),
      targetAddress: address,
      scannedDevice: scannedDevice,
      connectionInfo: connectionInfo,
      connectElapsedMs: connectElapsedMs,
      queryAttempts: List<MvaveBleQueryAttemptResult>.unmodifiable(queryAttempts),
      nameTableRead: nameTableRead,
      slotChunkRead: slotChunkRead,
      totalAssemblerStats: MvaveBleAssemblerStats(
        bytesReceived: assembler.bytesReceived,
        framesEmitted: assembler.framesEmitted,
        resyncDrops: assembler.resyncDrops,
        checksumErrors: assembler.checksumErrors,
      ),
      diagnosticLines: List<String>.unmodifiable(diagLines),
    );

    log.info(
      LogCategory.midi,
      'BLE probe finished ($address): query=${report.querySucceeded ? 'PASS' : 'FAIL'}, '
      'nameTable=${nameTableRead?.succeeded == true ? 'PASS' : 'FAIL'}, '
      'slot128B=${slotChunkRead?.succeeded == true ? 'PASS' : 'FAIL'}, '
      'MTU=${connectionInfo.mtu}, frames=${assembler.framesEmitted}, '
      'resyncDrops=${assembler.resyncDrops}, csErrors=${assembler.checksumErrors}.',
    );
    return report;
  } finally {
    frameTimer?.cancel();
    await rawSub.cancel();
    await diagSub.cancel();
    await disconnectSub.cancel();
    if (disconnectOnComplete) {
      try {
        emitProgress('Disconnecting BLE peripheral...');
        await bridge.disconnect();
      } catch (e) {
        log.warn(LogCategory.midi, 'BLE probe disconnect cleanup error: $e');
      }
    }
  }
}

Future<MvaveBleReadProbeResult> _runSingleReadProbe({
  required MvaveBleBridge bridge,
  required String label,
  required int regionType,
  required int address,
  required int length,
  required Duration timeout,
  required MvaveRawFrameAssembler assembler,
  required Queue<Uint8List> frameQueue,
  required Future<Uint8List> Function(Duration timeout) waitForNextFrame,
  required void Function() resetNotifCounter,
  required int Function() readNotifCounter,
  required void Function(String line) emitProgress,
  required String Function(Uint8List data) summarizePayload,
}) async {
  final startBytes = assembler.bytesReceived;
  final startFrames = assembler.framesEmitted;
  final startResync = assembler.resyncDrops;
  final startCsErr = assembler.checksumErrors;
  frameQueue.clear();
  assembler.reset();
  resetNotifCounter();

  final request = buildMvaveReadFrame(
    regionType: regionType,
    address: address,
    length: length,
  );
  emitProgress(
    'Reading $label (type=$regionType, addr=0x${address.toRadixString(16).toUpperCase()}, len=$length B)...',
  );

  final watch = Stopwatch()..start();
  try {
    await bridge.sendRawBytes(request);
    final rawReply = await waitForNextFrame(timeout);
    watch.stop();

    final elapsedMs = watch.elapsedMicroseconds / 1000.0;
    final parsed = parseMvaveFrame(rawReply);
    final stats = MvaveBleAssemblerStats(
      bytesReceived: assembler.bytesReceived - startBytes,
      framesEmitted: assembler.framesEmitted - startFrames,
      resyncDrops: assembler.resyncDrops - startResync,
      checksumErrors: assembler.checksumErrors - startCsErr,
    );

    if (parsed is! MvaveReadResponseFrame) {
      final err = 'Expected 0x23 READ reply, got cmd 0x${parsed.command.toRadixString(16)}.';
      emitProgress('$label FAIL: $err');
      return MvaveBleReadProbeResult(
        label: label,
        regionType: regionType,
        address: address,
        requestedBytes: length,
        succeeded: false,
        elapsedMs: elapsedMs,
        notificationCount: readNotifCounter(),
        receivedBytes: 0,
        assemblerStats: stats,
        error: err,
      );
    }

    if (parsed.regionType != regionType ||
        parsed.address != address ||
        parsed.data.length != length) {
      final err =
          'Echo mismatch: expected type=$regionType addr=0x${address.toRadixString(16)} '
          'len=$length, got type=${parsed.regionType} '
          'addr=0x${parsed.address.toRadixString(16)} len=${parsed.data.length}.';
      emitProgress('$label FAIL: $err');
      return MvaveBleReadProbeResult(
        label: label,
        regionType: regionType,
        address: address,
        requestedBytes: length,
        succeeded: false,
        elapsedMs: elapsedMs,
        notificationCount: readNotifCounter(),
        receivedBytes: parsed.data.length,
        assemblerStats: stats,
        error: err,
      );
    }

    final crc32 = computeMvaveCrc32(parsed.data);
    final bps = elapsedMs > 0 ? (parsed.data.length * 1000.0) / elapsedMs : 0.0;
    final detail = summarizePayload(parsed.data);

    emitProgress(
      '$label PASS: ${parsed.data.length} B in ${elapsedMs.toStringAsFixed(1)} ms '
      '(${bps.toStringAsFixed(0)} B/s, ${readNotifCounter()} notifications, '
      'CRC32 ${formatCrc32Hex(crc32)}) — $detail',
    );
    return MvaveBleReadProbeResult(
      label: label,
      regionType: regionType,
      address: address,
      requestedBytes: length,
      succeeded: true,
      elapsedMs: elapsedMs,
      notificationCount: readNotifCounter(),
      receivedBytes: parsed.data.length,
      assemblerStats: stats,
      crc32: crc32,
      bytesPerSecond: bps,
      detailSummary: detail,
    );
  } catch (e) {
    watch.stop();
    final elapsedMs = watch.elapsedMicroseconds / 1000.0;
    final stats = MvaveBleAssemblerStats(
      bytesReceived: assembler.bytesReceived - startBytes,
      framesEmitted: assembler.framesEmitted - startFrames,
      resyncDrops: assembler.resyncDrops - startResync,
      checksumErrors: assembler.checksumErrors - startCsErr,
    );
    emitProgress('$label FAIL (${elapsedMs.toStringAsFixed(1)} ms): $e');
    return MvaveBleReadProbeResult(
      label: label,
      regionType: regionType,
      address: address,
      requestedBytes: length,
      succeeded: false,
      elapsedMs: elapsedMs,
      notificationCount: readNotifCounter(),
      receivedBytes: 0,
      assemblerStats: stats,
      error: e.toString(),
    );
  }
}

bool _matchesBytesAt(Uint8List data, int offset, List<int> expected) {
  if (offset + expected.length > data.length) return false;
  for (int i = 0; i < expected.length; i++) {
    if (data[offset + i] != expected[i]) return false;
  }
  return true;
}

String _formatHex(Uint8List bytes) {
  final sb = StringBuffer();
  for (int i = 0; i < bytes.length; i++) {
    if (i > 0) sb.write(' ');
    sb.write(bytes[i].toRadixString(16).toUpperCase().padLeft(2, '0'));
  }
  return sb.toString();
}

