// Pure-Dart 32-slot local backup service for M-Vave IR Box presets.
//
// Stores full 32-slot backups locally (`slot_00.bin`..`slot_31.bin`, exact
// 8,192 bytes each, plus `manifest.json` with IEEE 802.3 CRC32 integrity
// checksums and byte lengths) and enforces completeness/integrity checks
// before persistent hardware saves are allowed.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../midi/mvave_preset_codec.dart';
import 'diagnostic_logger.dart';
import 'platform_paths.dart';

/// Computes a standard IEEE 802.3 CRC32 checksum (lowercase 8-char hex).
String computeCrc32Hex(List<int> bytes) {
  return computeCrc32(bytes).toRadixString(16).padLeft(8, '0');
}

/// Computes a standard IEEE 802.3 CRC32 unsigned 32-bit integer checksum.
int computeCrc32(List<int> bytes) {
  int crc = 0xFFFFFFFF;
  for (int i = 0; i < bytes.length; i++) {
    crc ^= bytes[i] & 0xFF;
    for (int bit = 0; bit < 8; bit++) {
      if ((crc & 1) != 0) {
        crc = (crc >>> 1) ^ 0xEDB88320;
      } else {
        crc = crc >>> 1;
      }
    }
  }
  return (~crc) & 0xFFFFFFFF;
}

/// Exception thrown when writing, reading, or verifying a 32-slot M-Vave backup
/// fails (missing slots, wrong file size, tampered data, or malformed manifest).
class MvaveBackupException implements Exception {
  const MvaveBackupException(this.message);

  final String message;

  @override
  String toString() => 'MvaveBackupException: $message';
}

/// Per-slot entry recorded in `manifest.json`.
class MvaveBackupSlotEntry {
  const MvaveBackupSlotEntry({
    required this.wireIndex,
    required this.displaySlot,
    required this.fileName,
    required this.byteLength,
    required this.crc32,
    this.name,
  });

  factory MvaveBackupSlotEntry.fromJson(Map<String, dynamic> json) {
    final wireIndex = json['index'];
    final displaySlot = json['displaySlot'];
    final fileName = json['file'];
    final byteLength = json['byteLength'];
    final crc32 = json['crc32'];
    final name = json['name'];

    if (wireIndex is! int ||
        wireIndex < 0 ||
        wireIndex >= MvavePresetLayout.slotCount) {
      throw const FormatException('Invalid slot index in manifest.json.');
    }
    if (displaySlot is! int || displaySlot != wireIndex + 1) {
      throw const FormatException('Invalid displaySlot in manifest.json.');
    }
    if (fileName is! String || fileName.isEmpty) {
      throw const FormatException('Missing slot file name in manifest.json.');
    }
    if (byteLength is! int || byteLength != MvavePresetLayout.presetLength) {
      throw const FormatException('Invalid slot byteLength in manifest.json.');
    }
    if (crc32 is! String || crc32.length != 8) {
      throw const FormatException('Invalid slot crc32 in manifest.json.');
    }
    return MvaveBackupSlotEntry(
      wireIndex: wireIndex,
      displaySlot: displaySlot,
      fileName: fileName,
      byteLength: byteLength,
      crc32: crc32.toLowerCase(),
      name: name is String && name.isNotEmpty ? name : null,
    );
  }

  final int wireIndex;
  final int displaySlot;
  final String fileName;
  final int byteLength;
  final String crc32;
  final String? name;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'index': wireIndex,
        'displaySlot': displaySlot,
        'file': fileName,
        'byteLength': byteLength,
        'crc32': crc32,
        'name': name,
      };
}

/// Parsed `manifest.json` describing a full 32-slot M-Vave IR Box backup.
class MvaveBackupManifest {
  const MvaveBackupManifest({
    required this.format,
    required this.version,
    required this.createdAt,
    required this.checksumAlgorithm,
    required this.method,
    required this.slotCount,
    required this.slotByteLength,
    required this.slots,
    this.deviceName,
    this.activeSlotIndex,
  });

  factory MvaveBackupManifest.fromJson(Map<String, dynamic> json) {
    final format = json['format'];
    final version = json['version'];
    final createdAtRaw = json['createdAt'];
    final algo = json['checksumAlgorithm'];
    final method = json['method'];
    final slotCount = json['slotCount'];
    final slotByteLength = json['slotByteLength'];
    final rawSlots = json['slots'];

    if (format != MvaveBackupService.manifestFormat) {
      throw FormatException(
        'Unexpected manifest format "$format" '
        '(expected "${MvaveBackupService.manifestFormat}").',
      );
    }
    if (version != MvaveBackupService.manifestVersion) {
      throw FormatException('Unsupported manifest version: $version.');
    }
    if (createdAtRaw is! String) {
      throw const FormatException('Missing createdAt timestamp in manifest.json.');
    }
    if (algo != MvaveBackupService.checksumAlgorithmName) {
      throw FormatException('Unsupported checksumAlgorithm: $algo.');
    }
    if (slotCount != MvavePresetLayout.slotCount) {
      throw FormatException(
        'Expected $slotCount == ${MvavePresetLayout.slotCount} slots in manifest.json.',
      );
    }
    if (slotByteLength != MvavePresetLayout.presetLength) {
      throw FormatException(
        'Expected slotByteLength ${MvavePresetLayout.presetLength}, got $slotByteLength.',
      );
    }
    if (rawSlots is! List) {
      throw const FormatException('Missing slots list in manifest.json.');
    }

    final parsedSlots = <MvaveBackupSlotEntry>[];
    for (final item in rawSlots) {
      if (item is Map<String, dynamic>) {
        parsedSlots.add(MvaveBackupSlotEntry.fromJson(item));
      } else if (item is Map) {
        parsedSlots.add(
          MvaveBackupSlotEntry.fromJson(
            item.map((k, v) => MapEntry(k.toString(), v)),
          ),
        );
      } else {
        throw const FormatException('Malformed slot entry in manifest.json.');
      }
    }

    final deviceName = json['deviceName'];
    final activeSlotIndex = json['activeSlotIndex'];
    return MvaveBackupManifest(
      format: format as String,
      version: version as int,
      createdAt: DateTime.parse(createdAtRaw),
      checksumAlgorithm: algo as String,
      method: method is String && method.isNotEmpty ? method : 'raw-flash',
      slotCount: slotCount as int,
      slotByteLength: slotByteLength as int,
      slots: List<MvaveBackupSlotEntry>.unmodifiable(parsedSlots),
      deviceName:
          deviceName is String && deviceName.isNotEmpty ? deviceName : null,
      activeSlotIndex: activeSlotIndex is int ? activeSlotIndex : null,
    );
  }

  final String format;
  final int version;
  final DateTime createdAt;
  final String checksumAlgorithm;
  final String method;
  final int slotCount;
  final int slotByteLength;
  final List<MvaveBackupSlotEntry> slots;
  final String? deviceName;
  final int? activeSlotIndex;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'format': format,
        'version': version,
        'createdAt': createdAt.toUtc().toIso8601String(),
        'checksumAlgorithm': checksumAlgorithm,
        'method': method,
        'deviceName': deviceName,
        'activeSlotIndex': activeSlotIndex,
        'activeDisplaySlot':
            activeSlotIndex != null ? activeSlotIndex! + 1 : null,
        'slotCount': slotCount,
        'slotByteLength': slotByteLength,
        'slots': slots.map((s) => s.toJson()).toList(),
      };
}

/// Verified receipt proving that a complete, integrity-checked 32-slot backup
/// exists locally. Required to unlock persistent flash Save operations.
class MvaveBackupReceipt {
  const MvaveBackupReceipt({
    required this.backupDirectoryPath,
    required this.createdAt,
    required this.verifiedAt,
    required this.slotCount,
    required this.manifestCrc32,
    required this.slotCrc32s,
    this.deviceName,
  });

  final String backupDirectoryPath;
  final DateTime createdAt;
  final DateTime verifiedAt;
  final int slotCount;
  final String manifestCrc32;
  final List<String> slotCrc32s;
  final String? deviceName;

  /// True only when all 32 slots and manifest metadata are present.
  bool get isValid =>
      backupDirectoryPath.isNotEmpty &&
      slotCount == MvavePresetLayout.slotCount &&
      slotCrc32s.length == MvavePresetLayout.slotCount &&
      manifestCrc32.length == 8 &&
      slotCrc32s.every((c) => c.length == 8);
}

/// Outcome of verifying a local 32-slot M-Vave backup directory.
class MvaveBackupVerificationResult {
  const MvaveBackupVerificationResult({
    required this.isValid,
    required this.issues,
    this.manifest,
    this.receipt,
  });

  final bool isValid;
  final List<String> issues;
  final MvaveBackupManifest? manifest;
  final MvaveBackupReceipt? receipt;
}

/// Hydrated single verified slot loaded from a 32-slot local backup.
class LoadedMvaveBackupSlot {
  const LoadedMvaveBackupSlot({
    required this.wireSlot,
    required this.backupDirectoryPath,
    required this.backupCreatedAt,
    required this.fileName,
    required this.crc32,
    required this.preset,
    required this.receipt,
    this.deviceName,
  });

  /// 0-based protocol wire slot index (`0..31`).
  final int wireSlot;

  /// Full path to the backup directory containing `manifest.json` and `slot_XX.bin`.
  final String backupDirectoryPath;

  /// UTC timestamp recorded when the backup was created.
  final DateTime backupCreatedAt;

  /// Backup filename (`slot_00.bin`..`slot_31.bin`).
  final String fileName;

  /// Verified IEEE 802.3 CRC32 hex checksum of the 8,192-byte slot block.
  final String crc32;

  /// Parsed 8,192-byte preset block.
  final MvavePresetBlock preset;

  /// Verified full 32-slot backup receipt proving directory integrity.
  final MvaveBackupReceipt receipt;

  /// Device name recorded in `manifest.json`, if present.
  final String? deviceName;

  /// 1-based pedal display number (`1..32`).
  int get displaySlot => wireSlot + 1;

  /// Two-digit zero-padded display label (`01`..`32`).
  String get displayLabel => formatDisplaySlot(wireSlot);
}

/// Hydrated 32-slot backup read from disk after passing verification.
class LoadedMvaveBackup {
  const LoadedMvaveBackup({
    required this.directoryPath,
    required this.manifest,
    required this.receipt,
    required this.slotBlocks,
  });

  final String directoryPath;
  final MvaveBackupManifest manifest;
  final MvaveBackupReceipt receipt;

  /// All 32 verified 8,192-byte preset blocks (`index 0..31`).
  final List<Uint8List> slotBlocks;
}

/// Pure-Dart local-only 32-slot backup manager for the M-Vave IR Box.
///
/// Backups are stored outside the repository under the OS user-data directory
/// (or an explicit override directory in tests) as `slot_00.bin`–`slot_31.bin`
/// plus `manifest.json` using IEEE 802.3 CRC32 integrity checksums.
class MvaveBackupService {
  MvaveBackupService({
    Directory? baseDirectoryOverride,
    DiagnosticLogger? logger,
    DateTime Function()? nowProvider,
  })  : _baseDirectoryOverride = baseDirectoryOverride,
        _logger = logger ?? DiagnosticLogger.instance,
        _nowProvider = nowProvider ?? DateTime.now;

  static const String manifestFileName = 'manifest.json';
  static const String manifestFormat = 'baffle-mvave-backup';
  static const int manifestVersion = 1;
  static const String checksumAlgorithmName = 'crc32-ieee';
  static const JsonEncoder _prettyJson = JsonEncoder.withIndent('  ');

  final Directory? _baseDirectoryOverride;
  final DiagnosticLogger _logger;
  final DateTime Function() _nowProvider;

  /// Formats the backup filename for 0-based [wireSlot] (`slot_00.bin`..`slot_31.bin`).
  static String slotFileName(int wireSlot) {
    validateWireSlotIndex(wireSlot);
    return 'slot_${wireSlot.toString().padLeft(2, '0')}.bin';
  }

  /// Resolves the local-only root directory for M-Vave backups.
  Future<Directory> resolveBaseDirectory() {
    return PlatformPaths.resolveMvaveBackupsDirectory(
      baseDirectoryOverride: _baseDirectoryOverride,
    );
  }

  /// Scans the backup base directory newest-first and returns the most recent
  /// verified 32-slot [MvaveBackupReceipt] matching [deviceName] (when given),
  /// or `null` if no valid backup exists on disk.
  Future<MvaveBackupReceipt?> findLatestVerifiedBackup({
    String? deviceName,
    bool validatePresetMagic = true,
  }) async {
    final root = await resolveBaseDirectory();
    if (!await root.exists()) {
      return null;
    }
    final dirs = <Directory>[];
    await for (final entity in root.list(followLinks: false)) {
      if (entity is Directory) {
        dirs.add(entity);
      }
    }
    dirs.sort((a, b) {
      final nameA = a.path.split(RegExp(r'[\\/]')).last;
      final nameB = b.path.split(RegExp(r'[\\/]')).last;
      return nameB.compareTo(nameA);
    });

    final expectedName = deviceName?.trim();
    for (final dir in dirs) {
      final result = await verifyBackup(
        dir,
        validatePresetMagic: validatePresetMagic,
      );
      if (!result.isValid || result.receipt == null) {
        continue;
      }
      if (expectedName != null &&
          expectedName.isNotEmpty &&
          result.receipt!.deviceName != expectedName) {
        continue;
      }
      return result.receipt;
    }
    return null;
  }

  /// Writes all 32 preset blocks (`slot_00.bin`..`slot_31.bin`) and
  /// `manifest.json`, verifies the written files on disk, and returns a
  /// [MvaveBackupReceipt].
  Future<MvaveBackupReceipt> writeBackup({
    required List<Uint8List> slotBlocks,
    String? deviceName,
    int? activeSlotIndex,
    List<String?>? slotNames,
    String method = 'raw-flash',
    Directory? targetDirectory,
    bool validatePresetMagic = true,
  }) async {
    if (slotBlocks.length != MvavePresetLayout.slotCount) {
      throw MvaveBackupException(
        'Cannot write incomplete backup: expected '
        '${MvavePresetLayout.slotCount} slots, got ${slotBlocks.length}.',
      );
    }
    if (slotNames != null && slotNames.length != MvavePresetLayout.slotCount) {
      throw MvaveBackupException(
        'slotNames length (${slotNames.length}) must equal '
        '${MvavePresetLayout.slotCount}.',
      );
    }
    if (activeSlotIndex != null) {
      validateWireSlotIndex(activeSlotIndex);
    }

    for (int i = 0; i < slotBlocks.length; i++) {
      final block = slotBlocks[i];
      if (block.length != MvavePresetLayout.presetLength) {
        throw MvaveBackupException(
          'Slot ${slotFileName(i)} has ${block.length} bytes; '
          'expected exactly ${MvavePresetLayout.presetLength} bytes.',
        );
      }
      if (validatePresetMagic) {
        MvavePresetBlock.parse(block, validateMagic: true);
      }
    }

    final now = _nowProvider().toUtc();
    final Directory backupDir;
    if (targetDirectory != null) {
      backupDir = targetDirectory;
    } else {
      final root = await resolveBaseDirectory();
      if (!await root.exists()) {
        await root.create(recursive: true);
      }
      backupDir = await _allocateUniqueBackupDirectory(root, now);
    }

    final manifestPath = PlatformPaths.joinPath(backupDir.path, manifestFileName);
    if (await File(manifestPath).exists()) {
      throw MvaveBackupException(
        'Refusing to overwrite existing backup at "${backupDir.path}".',
      );
    }
    if (!await backupDir.exists()) {
      await backupDir.create(recursive: true);
    }

    final entries = <MvaveBackupSlotEntry>[];
    for (int i = 0; i < MvavePresetLayout.slotCount; i++) {
      final block = slotBlocks[i];
      final fileName = slotFileName(i);
      final file = File(PlatformPaths.joinPath(backupDir.path, fileName));
      await file.writeAsBytes(block, flush: true);

      final parsedName = slotNames?[i] ??
          decodeMvaveNameField(
            Uint8List.sublistView(block, 0, MvavePresetLayout.nameStride),
          );
      entries.add(
        MvaveBackupSlotEntry(
          wireIndex: i,
          displaySlot: i + 1,
          fileName: fileName,
          byteLength: block.length,
          crc32: computeCrc32Hex(block),
          name: parsedName,
        ),
      );
    }

    final manifest = MvaveBackupManifest(
      format: manifestFormat,
      version: manifestVersion,
      createdAt: now,
      checksumAlgorithm: checksumAlgorithmName,
      method: method,
      slotCount: MvavePresetLayout.slotCount,
      slotByteLength: MvavePresetLayout.presetLength,
      slots: List<MvaveBackupSlotEntry>.unmodifiable(entries),
      deviceName: deviceName,
      activeSlotIndex: activeSlotIndex,
    );

    final manifestText = '${_prettyJson.convert(manifest.toJson())}\n';
    await File(manifestPath).writeAsString(manifestText, flush: true);

    final verification = await verifyBackup(
      backupDir,
      validatePresetMagic: validatePresetMagic,
    );
    if (!verification.isValid || verification.receipt == null) {
      throw MvaveBackupException(
        'Written backup failed post-write verification: '
        '${verification.issues.join('; ')}',
      );
    }

    _logger.info(
      LogCategory.midi,
      'Created and verified 32-slot M-Vave backup '
      '(${deviceName ?? 'unknown device'}, method=$method) at "${backupDir.path}".',
    );
    return verification.receipt!;
  }

  /// Verifies that [backupDirectory] contains a valid `manifest.json` and all
  /// 32 intact `slot_00.bin`..`slot_31.bin` files (exact 8,192 bytes each and
  /// matching CRC32 checksums).
  Future<MvaveBackupVerificationResult> verifyBackup(
    Directory backupDirectory, {
    bool validatePresetMagic = true,
  }) async {
    final issues = <String>[];
    if (!await backupDirectory.exists()) {
      return MvaveBackupVerificationResult(
        isValid: false,
        issues: <String>[
          'Backup directory does not exist: "${backupDirectory.path}".',
        ],
      );
    }

    final manifestFile = File(
      PlatformPaths.joinPath(backupDirectory.path, manifestFileName),
    );
    if (!await manifestFile.exists()) {
      return MvaveBackupVerificationResult(
        isValid: false,
        issues: <String>['Missing $manifestFileName in "${backupDirectory.path}".'],
      );
    }

    late final Uint8List manifestBytes;
    late final MvaveBackupManifest manifest;
    try {
      manifestBytes = await manifestFile.readAsBytes();
      final decoded = jsonDecode(utf8.decode(manifestBytes));
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('manifest.json root must be a JSON object.');
      }
      manifest = MvaveBackupManifest.fromJson(decoded);
    } catch (e) {
      return MvaveBackupVerificationResult(
        isValid: false,
        issues: <String>['Invalid $manifestFileName: $e'],
      );
    }

    if (manifest.slots.length != MvavePresetLayout.slotCount) {
      issues.add(
        'Manifest declares ${manifest.slots.length} slot entries '
        '(expected ${MvavePresetLayout.slotCount}).',
      );
    }

    final entryBySlot = <int, MvaveBackupSlotEntry>{};
    for (final entry in manifest.slots) {
      if (entryBySlot.containsKey(entry.wireIndex)) {
        issues.add('Duplicate manifest entry for slot ${entry.wireIndex}.');
      } else {
        entryBySlot[entry.wireIndex] = entry;
      }
    }

    final verifiedCrc32s = List<String>.filled(MvavePresetLayout.slotCount, '');

    for (int i = 0; i < MvavePresetLayout.slotCount; i++) {
      final expectedFileName = slotFileName(i);
      final entry = entryBySlot[i];
      if (entry == null) {
        issues.add('Manifest missing entry for $expectedFileName.');
        continue;
      }
      if (entry.fileName != expectedFileName ||
          entry.fileName.contains('/') ||
          entry.fileName.contains('\\') ||
          entry.fileName.contains('..')) {
        issues.add(
          'Unsafe or unexpected file name "${entry.fileName}" for slot $i.',
        );
        continue;
      }

      final slotFile = File(
        PlatformPaths.joinPath(backupDirectory.path, expectedFileName),
      );
      if (!await slotFile.exists()) {
        issues.add('Missing backup slot file $expectedFileName.');
        continue;
      }

      final bytes = await slotFile.readAsBytes();
      if (bytes.length != MvavePresetLayout.presetLength) {
        issues.add(
          '$expectedFileName has ${bytes.length} bytes '
          '(expected ${MvavePresetLayout.presetLength}).',
        );
        continue;
      }

      if (validatePresetMagic) {
        try {
          MvavePresetBlock.parse(bytes, validateMagic: true);
        } catch (e) {
          issues.add('$expectedFileName failed preset header validation: $e');
          continue;
        }
      }

      final actualCrc = computeCrc32Hex(bytes);
      if (actualCrc != entry.crc32) {
        issues.add(
          '$expectedFileName CRC32 mismatch '
          '(expected ${entry.crc32}, got $actualCrc).',
        );
        continue;
      }
      verifiedCrc32s[i] = actualCrc;
    }

    if (issues.isNotEmpty) {
      return MvaveBackupVerificationResult(
        isValid: false,
        issues: List<String>.unmodifiable(issues),
        manifest: manifest,
      );
    }

    final receipt = MvaveBackupReceipt(
      backupDirectoryPath: backupDirectory.path,
      createdAt: manifest.createdAt,
      verifiedAt: _nowProvider().toUtc(),
      slotCount: MvavePresetLayout.slotCount,
      manifestCrc32: computeCrc32Hex(manifestBytes),
      slotCrc32s: List<String>.unmodifiable(verifiedCrc32s),
      deviceName: manifest.deviceName,
    );

    return MvaveBackupVerificationResult(
      isValid: true,
      issues: const <String>[],
      manifest: manifest,
      receipt: receipt,
    );
  }

  /// Verifies and loads all 32 preset blocks from [backupDirectory].
  ///
  /// Throws [MvaveBackupException] if any slot is missing, wrong size, or fails
  /// CRC32 integrity checks.
  Future<LoadedMvaveBackup> readBackup(
    Directory backupDirectory, {
    bool validatePresetMagic = true,
  }) async {
    final result = await verifyBackup(
      backupDirectory,
      validatePresetMagic: validatePresetMagic,
    );
    if (!result.isValid || result.manifest == null || result.receipt == null) {
      throw MvaveBackupException(
        'Backup at "${backupDirectory.path}" is incomplete or corrupted: '
        '${result.issues.join('; ')}',
      );
    }

    final blocks = <Uint8List>[];
    for (int i = 0; i < MvavePresetLayout.slotCount; i++) {
      final slotFile = File(
        PlatformPaths.joinPath(backupDirectory.path, slotFileName(i)),
      );
      blocks.add(await slotFile.readAsBytes());
    }

    return LoadedMvaveBackup(
      directoryPath: backupDirectory.path,
      manifest: result.manifest!,
      receipt: result.receipt!,
      slotBlocks: List<Uint8List>.unmodifiable(blocks),
    );
  }

  /// Verifies the full 32-slot backup directory and loads a single verified
  /// `slot_XX.bin` block (checking exact 8,192-byte length, `patch`/`CAB\0`
  /// magic when [validatePresetMagic] is true, and CRC32 against `manifest.json`).
  Future<LoadedMvaveBackupSlot> readVerifiedSlot(
    Directory backupDirectory,
    int wireSlot, {
    bool validatePresetMagic = true,
  }) async {
    validateWireSlotIndex(wireSlot);
    final result = await verifyBackup(
      backupDirectory,
      validatePresetMagic: validatePresetMagic,
    );
    if (!result.isValid || result.manifest == null || result.receipt == null) {
      throw MvaveBackupException(
        'Backup at "${backupDirectory.path}" is incomplete or corrupted: '
        '${result.issues.join('; ')}',
      );
    }

    final expectedFileName = slotFileName(wireSlot);
    final entry = result.manifest!.slots.cast<MvaveBackupSlotEntry?>().firstWhere(
          (s) => s != null && s.wireIndex == wireSlot,
          orElse: () => null,
        );
    if (entry == null) {
      throw MvaveBackupException(
        'Backup manifest at "${backupDirectory.path}" is missing entry for '
        '$expectedFileName.',
      );
    }
    if (entry.fileName != expectedFileName) {
      throw MvaveBackupException(
        'Unexpected manifest filename "${entry.fileName}" for slot $wireSlot '
        '(expected "$expectedFileName").',
      );
    }

    final slotFile = File(
      PlatformPaths.joinPath(backupDirectory.path, expectedFileName),
    );
    if (!await slotFile.exists()) {
      throw MvaveBackupException(
        'Missing backup slot file "$expectedFileName" in '
        '"${backupDirectory.path}".',
      );
    }

    final bytes = await slotFile.readAsBytes();
    if (bytes.length != MvavePresetLayout.presetLength) {
      throw MvaveBackupException(
        '$expectedFileName has ${bytes.length} bytes '
        '(expected ${MvavePresetLayout.presetLength}).',
      );
    }

    final MvavePresetBlock preset;
    try {
      preset = MvavePresetBlock.parse(
        bytes,
        validateMagic: validatePresetMagic,
      );
    } catch (e) {
      throw MvaveBackupException(
        '$expectedFileName failed preset header validation: $e',
      );
    }

    final actualCrc = computeCrc32Hex(bytes);
    if (actualCrc != entry.crc32) {
      throw MvaveBackupException(
        '$expectedFileName CRC32 mismatch '
        '(expected ${entry.crc32}, got $actualCrc).',
      );
    }

    return LoadedMvaveBackupSlot(
      wireSlot: wireSlot,
      backupDirectoryPath: backupDirectory.path,
      backupCreatedAt: result.manifest!.createdAt,
      fileName: expectedFileName,
      crc32: actualCrc,
      preset: preset,
      receipt: result.receipt!,
      deviceName: result.manifest!.deviceName,
    );
  }

  Future<Directory> _allocateUniqueBackupDirectory(
    Directory root,
    DateTime utcTime,
  ) async {
    final stamp = '${utcTime.year.toString().padLeft(4, '0')}'
        '${utcTime.month.toString().padLeft(2, '0')}'
        '${utcTime.day.toString().padLeft(2, '0')}_'
        '${utcTime.hour.toString().padLeft(2, '0')}'
        '${utcTime.minute.toString().padLeft(2, '0')}'
        '${utcTime.second.toString().padLeft(2, '0')}';
    var candidate = Directory(PlatformPaths.joinPath(root.path, stamp));
    int suffix = 2;
    while (await candidate.exists()) {
      candidate = Directory(PlatformPaths.joinPath(root.path, '${stamp}_$suffix'));
      suffix++;
    }
    return candidate;
  }
}

