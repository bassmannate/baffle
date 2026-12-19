import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import 'diagnostic_logger.dart';

/// Target platform enum for [FileDropService] enabling deterministic unit and
/// widget tests across Linux, Windows, and Android.
enum FileDropPlatform {
  linux,
  windows,
  macos,
  android,
  other,
}

/// Zero-dependency desktop drag-and-drop service backed by the native
/// `baffle/file_drop` [MethodChannel] on Linux (GTK3) and Windows (Win32
/// `WM_DROPFILES`).
///
/// On unsupported platforms (such as Android, which continues using Storage
/// Access Framework), [FileDropService] acts as a graceful no-op without
/// registering channel handlers or throwing exceptions.
class FileDropService {
  FileDropService({
    MethodChannel? channel,
    FileDropPlatform? platformOverride,
    DiagnosticLogger? logger,
  })  : _channel = channel ?? const MethodChannel(channelName),
        _platformOverride = platformOverride,
        _logger = logger ?? DiagnosticLogger.instance {
    _controller = StreamController<List<String>>.broadcast(
      onListen: _ensureAttached,
      onCancel: _handleLastSubscriberCancelled,
    );
  }

  /// Native platform channel name shared by Linux and Windows runners.
  static const String channelName = 'baffle/file_drop';

  /// Method invoked by native desktop runners when local files/folders are dropped.
  static const String dropMethodName = 'onFilesDropped';

  final MethodChannel _channel;
  final FileDropPlatform? _platformOverride;
  final DiagnosticLogger _logger;
  late final StreamController<List<String>> _controller;

  bool _isAttached = false;
  bool _isDisposed = false;

  /// Active platform resolved from [platformOverride] or `dart:io` [Platform].
  FileDropPlatform get platform {
    if (_platformOverride != null) {
      return _platformOverride;
    }
    if (Platform.isLinux) return FileDropPlatform.linux;
    if (Platform.isWindows) return FileDropPlatform.windows;
    if (Platform.isMacOS) return FileDropPlatform.macos;
    if (Platform.isAndroid) return FileDropPlatform.android;
    return FileDropPlatform.other;
  }

  /// Whether native desktop file drag-and-drop is supported on [platform].
  bool get isSupported =>
      platform == FileDropPlatform.linux ||
      platform == FileDropPlatform.windows;

  /// Whether [dispose] has been called on this service instance.
  bool get isDisposed => _isDisposed;

  /// Whether the [MethodChannel] handler is currently attached.
  bool get isAttached => _isAttached;

  /// Broadcast stream emitting validated, deduplicated lists of dropped local
  /// filesystem paths (files and/or directories).
  Stream<List<String>> get stream => _controller.stream;

  /// Subscribes [onDrop] to incoming desktop file/folder drop batches.
  ///
  /// On unsupported platforms (e.g., Android), returns an inert subscription
  /// without attaching a [MethodChannel] handler.
  StreamSubscription<List<String>> listen(
    void Function(List<String> paths) onDrop, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return _controller.stream.listen(
      onDrop,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  void _ensureAttached() {
    if (_isDisposed || _isAttached || !isSupported) {
      return;
    }
    _channel.setMethodCallHandler(_handleMethodCall);
    _isAttached = true;
  }

  void _handleLastSubscriberCancelled() {
    if (!_controller.hasListener) {
      _detachChannel();
    }
  }

  void _detachChannel() {
    if (!_isAttached) {
      return;
    }
    _isAttached = false;
    try {
      _channel.setMethodCallHandler(null);
    } catch (_) {
      // Ignore teardown errors if the Flutter binding is already shutting down.
    }
  }

  Future<Object?> _handleMethodCall(MethodCall call) async {
    if (_isDisposed || !isSupported) {
      return null;
    }

    if (call.method != dropMethodName) {
      _logger.warn(
        LogCategory.app,
        'Ignored unexpected method "${call.method}" on $channelName.',
      );
      return null;
    }

    final Object? args = call.arguments;
    if (args is! List) {
      _logger.warn(
        LogCategory.app,
        'Ignored malformed file drop payload on $channelName: '
        'expected List, got ${args.runtimeType}.',
      );
      return null;
    }

    if (args.isEmpty) {
      _logger.debug(
        LogCategory.app,
        'Ignored empty file drop list on $channelName.',
      );
      return null;
    }

    final seen = <String>{};
    final validPaths = <String>[];
    int ignoredInvalidEntries = 0;

    for (final Object? entry in args) {
      if (entry is! String) {
        ignoredInvalidEntries++;
        continue;
      }
      final trimmed = entry.trim();
      if (trimmed.isEmpty) {
        ignoredInvalidEntries++;
        continue;
      }
      if (seen.add(trimmed)) {
        validPaths.add(trimmed);
      }
    }

    if (ignoredInvalidEntries > 0) {
      _logger.warn(
        LogCategory.app,
        'Ignored $ignoredInvalidEntries invalid/blank entry(ies) in file drop payload.',
      );
    }

    if (validPaths.isEmpty) {
      _logger.debug(
        LogCategory.app,
        'File drop payload on $channelName contained no valid paths.',
      );
      return null;
    }

    _logger.info(
      LogCategory.app,
      'Received ${validPaths.length} dropped path(s) from desktop shell.',
    );
    if (!_controller.isClosed) {
      _controller.add(List<String>.unmodifiable(validPaths));
    }
    return null;
  }

  /// Detaches the [MethodChannel] handler and closes active drop subscriptions.
  void dispose() {
    if (_isDisposed) {
      return;
    }
    _isDisposed = true;
    _detachChannel();
    _controller.close();
  }
}

