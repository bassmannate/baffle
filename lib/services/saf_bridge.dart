import 'package:flutter/services.dart';

import '../core/app_info.dart';

/// Exception thrown when an Android Storage Access Framework (SAF) operation
/// fails (e.g., revoked permission, disconnected USB OTG volume, or I/O error).
class SafException implements Exception {
  const SafException(
    this.message, {
    this.code,
    this.uri,
  });

  final String message;
  final String? code;
  final String? uri;

  @override
  String toString() {
    final codePrefix = code != null && code!.isNotEmpty ? '[$code] ' : '';
    final uriSuffix = uri != null && uri!.isNotEmpty ? ' ($uri)' : '';
    return 'SafException: $codePrefix$message$uriSuffix';
  }
}

/// Metadata describing a persisted Android SAF USB-OTG document tree volume.
class SafTreeInfo {
  const SafTreeInfo({
    required this.uri,
    required this.displayName,
    this.connected = true,
  });

  factory SafTreeInfo.fromMap(Map<Object?, Object?> map) {
    final rawUri = map['uri'];
    if (rawUri is! String || rawUri.trim().isEmpty) {
      throw const FormatException('Missing or invalid SAF tree URI.');
    }
    final rawName = map['displayName'];
    final displayName = rawName is String && rawName.trim().isNotEmpty
        ? rawName.trim()
        : 'USB Drive';
    final rawConnected = map['connected'];
    final connected = rawConnected is bool ? rawConnected : true;
    return SafTreeInfo(
      uri: rawUri.trim(),
      displayName: displayName,
      connected: connected,
    );
  }

  final String uri;
  final String displayName;
  final bool connected;

  SafTreeInfo copyWith({
    String? uri,
    String? displayName,
    bool? connected,
  }) {
    return SafTreeInfo(
      uri: uri ?? this.uri,
      displayName: displayName ?? this.displayName,
      connected: connected ?? this.connected,
    );
  }

  Map<String, Object?> toMap() => <String, Object?>{
        'uri': uri,
        'displayName': displayName,
        'connected': connected,
      };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SafTreeInfo &&
          runtimeType == other.runtimeType &&
          uri == other.uri &&
          displayName == other.displayName &&
          connected == other.connected;

  @override
  int get hashCode => Object.hash(uri, displayName, connected);

  @override
  String toString() =>
      'SafTreeInfo(uri: $uri, displayName: $displayName, connected: $connected)';
}

/// Metadata for a single child document inside an Android SAF tree directory.
class SafDocumentEntry {
  const SafDocumentEntry({
    required this.documentId,
    required this.name,
    required this.mimeType,
    required this.size,
    required this.isDirectory,
  });

  factory SafDocumentEntry.fromMap(Map<Object?, Object?> map) {
    final rawId = map['documentId'];
    final rawName = map['name'];
    if (rawId is! String || rawId.isEmpty || rawName is! String || rawName.isEmpty) {
      throw const FormatException('Invalid SAF document entry metadata.');
    }
    final rawMime = map['mimeType'];
    final rawSize = map['size'];
    final rawIsDir = map['isDirectory'];
    return SafDocumentEntry(
      documentId: rawId,
      name: rawName,
      mimeType: rawMime is String ? rawMime : '',
      size: rawSize is int
          ? rawSize
          : (rawSize is num ? rawSize.toInt() : 0),
      isDirectory: rawIsDir is bool ? rawIsDir : false,
    );
  }

  final String documentId;
  final String name;
  final String mimeType;
  final int size;
  final bool isDirectory;

  Map<String, Object?> toMap() => <String, Object?>{
        'documentId': documentId,
        'name': name,
        'mimeType': mimeType,
        'size': size,
        'isDirectory': isDirectory,
      };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SafDocumentEntry &&
          runtimeType == other.runtimeType &&
          documentId == other.documentId &&
          name == other.name &&
          mimeType == other.mimeType &&
          size == other.size &&
          isDirectory == other.isDirectory;

  @override
  int get hashCode => Object.hash(documentId, name, mimeType, size, isDirectory);

  @override
  String toString() =>
      'SafDocumentEntry(documentId: $documentId, name: $name, '
      'size: $size, isDirectory: $isDirectory)';
}

/// Abstract Storage Access Framework (SAF) and Android audio-picker bridge.
///
/// Production code uses [MethodChannelSafBridge] backed by Kotlin's
/// `SafUsbBridge`; unit and widget tests can inject an in-memory fake.
abstract class SafBridge {
  const SafBridge();

  /// Returns `true` if [path] is an Android SAF `content://` URI.
  static bool isSafUri(String path) =>
      path.trim().toLowerCase().startsWith('content://');

  /// Opens the Android system SAF directory picker (`ACTION_OPEN_DOCUMENT_TREE`),
  /// persists URI permission, and returns the selected tree metadata (or `null`
  /// if cancelled).
  Future<SafTreeInfo?> pickSafTreeDirectory();

  /// Returns the saved SAF tree metadata and live connection/reachability status,
  /// or `null` if no SAF drive is paired.
  Future<SafTreeInfo?> getSavedSafTreeDirectory();

  /// Releases persisted URI permission (if held) and forgets the saved SAF tree.
  Future<void> clearSavedSafTreeDirectory();

  /// Lists immediate child documents inside the root of [treeUri].
  Future<List<SafDocumentEntry>> listSafTreeChildren(String treeUri);

  /// Lists immediate child documents inside [parentDocumentId] within [treeUri].
  Future<List<SafDocumentEntry>> listSafDirectoryChildren(
    String treeUri,
    String parentDocumentId,
  );

  /// Reads raw bytes for [documentId] inside [treeUri].
  Future<Uint8List> readSafDocumentBytes(String treeUri, String documentId);

  /// Creates or overwrites a root-level file [fileName] inside [treeUri].
  Future<String?> writeSafDocumentBytes(
    String treeUri, {
    required String fileName,
    String mimeType = 'audio/wav',
    required Uint8List bytes,
  });

  /// Deletes [documentId] inside [treeUri].
  Future<bool> deleteSafDocument(String treeUri, String documentId);

  /// Copies [documentId] into `_baffle_backup/<backupFileName>` inside [treeUri]
  /// and deletes the original root document.
  Future<String?> archiveSafDocumentToBackup(
    String treeUri, {
    required String documentId,
    required String backupFileName,
  });

  /// Opens Android's `ACTION_OPEN_DOCUMENT` picker for WAV/audio files, copies
  /// selected streams into app cache (`imported_irs/`), and returns local paths.
  Future<List<String>> pickAudioWavFiles({bool allowMultiple = true});
}

/// Default [SafBridge] implementation backed by Flutter's [MethodChannel]
/// (`io.github.bassmannate.baffle/platform`).
class MethodChannelSafBridge extends SafBridge {
  const MethodChannelSafBridge({
    MethodChannel? channel,
  }) : _channel = channel ?? _defaultChannel;

  static const MethodChannel _defaultChannel = MethodChannel(
    AppInfo.platformChannelName,
  );

  final MethodChannel _channel;

  @override
  Future<SafTreeInfo?> pickSafTreeDirectory() async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'pickSafTreeDirectory',
      );
      if (raw == null) {
        return null;
      }
      return SafTreeInfo.fromMap(raw);
    } on MissingPluginException {
      return null;
    } on PlatformException catch (e) {
      throw SafException(
        e.message ?? 'Failed to pick SAF directory.',
        code: e.code,
      );
    }
  }

  @override
  Future<SafTreeInfo?> getSavedSafTreeDirectory() async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'getSavedSafTreeDirectory',
      );
      if (raw == null) {
        return null;
      }
      return SafTreeInfo.fromMap(raw);
    } on MissingPluginException {
      return null;
    } on PlatformException catch (e) {
      throw SafException(
        e.message ?? 'Failed to query saved SAF directory.',
        code: e.code,
      );
    }
  }

  @override
  Future<void> clearSavedSafTreeDirectory() async {
    try {
      await _channel.invokeMethod<void>('clearSavedSafTreeDirectory');
    } on MissingPluginException {
      return;
    } on PlatformException catch (e) {
      throw SafException(
        e.message ?? 'Failed to clear saved SAF directory.',
        code: e.code,
      );
    }
  }

  @override
  Future<List<SafDocumentEntry>> listSafTreeChildren(String treeUri) async {
    try {
      final rawList = await _channel.invokeMethod<List<Object?>>(
        'listSafTreeChildren',
        <String, Object?>{'treeUri': treeUri},
      );
      if (rawList == null) {
        return const <SafDocumentEntry>[];
      }
      final entries = <SafDocumentEntry>[];
      for (final item in rawList) {
        if (item is Map<Object?, Object?>) {
          entries.add(SafDocumentEntry.fromMap(item));
        }
      }
      return entries;
    } on MissingPluginException {
      throw SafException(
        'Android SAF bridge is unavailable on this platform.',
        code: 'MISSING_PLUGIN',
        uri: treeUri,
      );
    } on PlatformException catch (e) {
      throw SafException(
        e.message ?? 'Failed to list SAF tree children.',
        code: e.code,
        uri: treeUri,
      );
    }
  }

  @override
  Future<List<SafDocumentEntry>> listSafDirectoryChildren(
    String treeUri,
    String parentDocumentId,
  ) async {
    try {
      final rawList = await _channel.invokeMethod<List<Object?>>(
        'listSafDirectoryChildren',
        <String, Object?>{
          'treeUri': treeUri,
          'parentDocumentId': parentDocumentId,
        },
      );
      if (rawList == null) {
        return const <SafDocumentEntry>[];
      }
      final entries = <SafDocumentEntry>[];
      for (final item in rawList) {
        if (item is Map<Object?, Object?>) {
          entries.add(SafDocumentEntry.fromMap(item));
        }
      }
      return entries;
    } on MissingPluginException {
      throw SafException(
        'Android SAF bridge is unavailable on this platform.',
        code: 'MISSING_PLUGIN',
        uri: treeUri,
      );
    } on PlatformException catch (e) {
      throw SafException(
        e.message ?? 'Failed to list SAF directory children.',
        code: e.code,
        uri: treeUri,
      );
    }
  }

  @override
  Future<Uint8List> readSafDocumentBytes(
    String treeUri,
    String documentId,
  ) async {
    try {
      final bytes = await _channel.invokeMethod<Uint8List>(
        'readSafDocumentBytes',
        <String, Object?>{
          'treeUri': treeUri,
          'documentId': documentId,
        },
      );
      if (bytes == null) {
        throw SafException(
          'SAF read returned null bytes for document $documentId.',
          code: 'NULL_BYTES',
          uri: treeUri,
        );
      }
      return bytes;
    } on MissingPluginException {
      throw SafException(
        'Android SAF bridge is unavailable on this platform.',
        code: 'MISSING_PLUGIN',
        uri: treeUri,
      );
    } on PlatformException catch (e) {
      throw SafException(
        e.message ?? 'Failed to read SAF document bytes.',
        code: e.code,
        uri: treeUri,
      );
    }
  }

  @override
  Future<String?> writeSafDocumentBytes(
    String treeUri, {
    required String fileName,
    String mimeType = 'audio/wav',
    required Uint8List bytes,
  }) async {
    try {
      return await _channel.invokeMethod<String>(
        'writeSafDocumentBytes',
        <String, Object?>{
          'treeUri': treeUri,
          'fileName': fileName,
          'mimeType': mimeType,
          'bytes': bytes,
        },
      );
    } on MissingPluginException {
      throw SafException(
        'Android SAF bridge is unavailable on this platform.',
        code: 'MISSING_PLUGIN',
        uri: treeUri,
      );
    } on PlatformException catch (e) {
      throw SafException(
        e.message ?? 'Failed to write SAF document "$fileName".',
        code: e.code,
        uri: treeUri,
      );
    }
  }

  @override
  Future<bool> deleteSafDocument(String treeUri, String documentId) async {
    try {
      final deleted = await _channel.invokeMethod<bool>(
        'deleteSafDocument',
        <String, Object?>{
          'treeUri': treeUri,
          'documentId': documentId,
        },
      );
      return deleted ?? false;
    } on MissingPluginException {
      throw SafException(
        'Android SAF bridge is unavailable on this platform.',
        code: 'MISSING_PLUGIN',
        uri: treeUri,
      );
    } on PlatformException catch (e) {
      throw SafException(
        e.message ?? 'Failed to delete SAF document $documentId.',
        code: e.code,
        uri: treeUri,
      );
    }
  }

  @override
  Future<String?> archiveSafDocumentToBackup(
    String treeUri, {
    required String documentId,
    required String backupFileName,
  }) async {
    try {
      return await _channel.invokeMethod<String>(
        'archiveSafDocumentToBackup',
        <String, Object?>{
          'treeUri': treeUri,
          'documentId': documentId,
          'backupFileName': backupFileName,
        },
      );
    } on MissingPluginException {
      throw SafException(
        'Android SAF bridge is unavailable on this platform.',
        code: 'MISSING_PLUGIN',
        uri: treeUri,
      );
    } on PlatformException catch (e) {
      throw SafException(
        e.message ?? 'Failed to archive SAF document "$backupFileName".',
        code: e.code,
        uri: treeUri,
      );
    }
  }

  @override
  Future<List<String>> pickAudioWavFiles({bool allowMultiple = true}) async {
    try {
      final rawList = await _channel.invokeMethod<List<Object?>>(
        'pickAudioWavFiles',
        <String, Object?>{'allowMultiple': allowMultiple},
      );
      if (rawList == null) {
        return const <String>[];
      }
      return rawList
          .whereType<String>()
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
    } on MissingPluginException {
      return const <String>[];
    } on PlatformException catch (e) {
      throw SafException(
        e.message ?? 'Failed to pick audio WAV files.',
        code: e.code,
      );
    }
  }
}

