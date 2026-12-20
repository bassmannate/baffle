import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../dsp/biquad_filter.dart';
import '../models/device_profile.dart';
import '../models/ir_slot.dart';
import 'diagnostic_logger.dart';
import 'platform_paths.dart';
import 'saf_bridge.dart';

/// Persisted metadata for a single dial slot inside a saved Rig Bank.
class RigBankSlotMetadata {
  const RigBankSlotMetadata({
    required this.slotNumber,
    required this.displayName,
    this.wavFileName,
    this.originalFileName,
  });

  factory RigBankSlotMetadata.fromJson(Map<String, dynamic> json) {
    final slotNumber = json['slotNumber'];
    if (slotNumber is! int || slotNumber < 1) {
      throw const FormatException('Invalid or missing slotNumber in bank.json.');
    }
    final displayName = json['displayName'];
    final wavFileName = json['wavFileName'];
    final originalFileName = json['originalFileName'];
    return RigBankSlotMetadata(
      slotNumber: slotNumber,
      displayName: displayName is String ? displayName : '',
      wavFileName:
          wavFileName is String && wavFileName.isNotEmpty ? wavFileName : null,
      originalFileName:
          originalFileName is String && originalFileName.isNotEmpty
              ? originalFileName
              : null,
    );
  }

  final int slotNumber;
  final String displayName;

  /// Filename inside the bank folder (e.g., `slot_01.wav`), or `null` if empty.
  final String? wavFileName;

  /// Optional original filename captured when saved.
  final String? originalFileName;

  bool get isOccupied => wavFileName != null && wavFileName!.isNotEmpty;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'slotNumber': slotNumber,
        'displayName': displayName,
        'wavFileName': wavFileName,
        if (originalFileName != null) 'originalFileName': originalFileName,
      };
}

/// Metadata record persisted as `bank.json` inside `<banks_dir>/<id>/`.
class RigBank {
  const RigBank({
    required this.id,
    required this.name,
    required this.notes,
    required this.deviceProfileId,
    required this.createdAt,
    required this.updatedAt,
    required this.slots,
    this.toneShaping = ToneShapingSettings.bypassed,
  });

  factory RigBank.fromJson(Map<String, dynamic> json) {
    final id = json['id'];
    final name = json['name'];
    if (id is! String || id.trim().isEmpty) {
      throw const FormatException('Invalid or missing bank id in bank.json.');
    }
    if (name is! String || name.trim().isEmpty) {
      throw const FormatException('Invalid or missing bank name in bank.json.');
    }

    final notes = json['notes'] is String ? json['notes'] as String : '';
    final deviceProfileId = json['deviceProfileId'] is String &&
            (json['deviceProfileId'] as String).isNotEmpty
        ? json['deviceProfileId'] as String
        : DeviceProfile.sonicakeSonicIr.id;

    final createdAtRaw = json['createdAt'];
    final updatedAtRaw = json['updatedAt'];
    final createdAt = createdAtRaw is String
        ? DateTime.parse(createdAtRaw)
        : DateTime.fromMillisecondsSinceEpoch(0);
    final updatedAt =
        updatedAtRaw is String ? DateTime.parse(updatedAtRaw) : createdAt;

    final rawSlots = json['slots'];
    final parsedSlots = <RigBankSlotMetadata>[];
    if (rawSlots is List) {
      for (final item in rawSlots) {
        if (item is Map<String, dynamic>) {
          parsedSlots.add(RigBankSlotMetadata.fromJson(item));
        } else if (item is Map) {
          parsedSlots.add(
            RigBankSlotMetadata.fromJson(
              item.map((k, v) => MapEntry(k.toString(), v)),
            ),
          );
        }
      }
    }
    parsedSlots.sort((a, b) => a.slotNumber.compareTo(b.slotNumber));

    final rawToneShaping = json['toneShaping'];
    final toneShaping = rawToneShaping is Map<String, dynamic>
        ? ToneShapingSettings.fromJson(rawToneShaping)
        : rawToneShaping is Map
            ? ToneShapingSettings.fromJson(
                rawToneShaping.map((k, v) => MapEntry(k.toString(), v)),
              )
            : ToneShapingSettings.bypassed;

    return RigBank(
      id: id,
      name: name,
      notes: notes,
      deviceProfileId: deviceProfileId,
      createdAt: createdAt,
      updatedAt: updatedAt,
      slots: List<RigBankSlotMetadata>.unmodifiable(parsedSlots),
      toneShaping: toneShaping,
    );
  }

  final String id;
  final String name;
  final String notes;
  final String deviceProfileId;
  final DateTime createdAt;
  final DateTime updatedAt;
  final List<RigBankSlotMetadata> slots;

  /// Optional persisted tone-shaping preset (defaults to bypassed for legacy
  /// `bank.json` files created before Milestone 4C).
  final ToneShapingSettings toneShaping;

  /// Number of occupied slots with stored WAV payloads in this bank.
  int get occupiedSlotCount => slots.where((s) => s.isOccupied).length;

  /// Total slot capacity recorded in this bank (defaults to 11 if unspecified).
  int get totalSlotCount =>
      slots.isNotEmpty ? slots.length : DeviceProfile.sonicakeSonicIr.slotCount;

  RigBank copyWith({
    String? id,
    String? name,
    String? notes,
    String? deviceProfileId,
    DateTime? createdAt,
    DateTime? updatedAt,
    List<RigBankSlotMetadata>? slots,
    ToneShapingSettings? toneShaping,
  }) {
    return RigBank(
      id: id ?? this.id,
      name: name ?? this.name,
      notes: notes ?? this.notes,
      deviceProfileId: deviceProfileId ?? this.deviceProfileId,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      slots: slots ?? this.slots,
      toneShaping: toneShaping ?? this.toneShaping,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'name': name,
        'notes': notes,
        'deviceProfileId': deviceProfileId,
        'createdAt': createdAt.toIso8601String(),
        'updatedAt': updatedAt.toIso8601String(),
        'slots': slots.map((s) => s.toJson()).toList(),
        if (!toneShaping.isBypassed) 'toneShaping': toneShaping.toJson(),
      };
}

/// Result of loading a saved Rig Bank, containing both metadata and hydrated
/// [IrSlot] instances ready to load into the slot editor or sync to hardware.
class LoadedRigBank {
  const LoadedRigBank({
    required this.bank,
    required this.slots,
    required this.bankDirectoryPath,
  });

  final RigBank bank;
  final List<IrSlot> slots;
  final String bankDirectoryPath;
}

/// Pure-Dart local Rig Bank / Preset storage manager.
///
/// Stores each saved 11-slot Rig Bank in its own self-contained folder
/// (`<banks_dir>/<sanitized_bank_id>/`) containing `bank.json` and copied WAV
/// payloads (`slot_01.wav`..`slot_11.wav`) so banks stay portable even if
/// original source WAV files are moved or deleted.
class RigBankService {
  RigBankService({
    Directory? baseDirectoryOverride,
    DiagnosticLogger? logger,
    SafBridge? safBridge,
    DateTime Function()? nowProvider,
  })  : _baseDirectoryOverride = baseDirectoryOverride,
        _logger = logger ?? DiagnosticLogger.instance,
        _safBridge = safBridge ?? const MethodChannelSafBridge(),
        _nowProvider = nowProvider ?? DateTime.now;

  static const String _manifestFileName = 'bank.json';
  static const JsonEncoder _prettyJson = JsonEncoder.withIndent('  ');
  static final RegExp _invalidIdChars = RegExp(r'[^a-z0-9_-]+');
  static final RegExp _multiUnderscore = RegExp(r'_+');

  final Directory? _baseDirectoryOverride;
  final DiagnosticLogger _logger;
  final SafBridge _safBridge;
  final DateTime Function() _nowProvider;

  /// Resolves the root banks storage directory for the active OS (or returns
  /// [baseDirectoryOverride] when supplied for deterministic testing).
  Future<Directory> resolveBaseDirectory() {
    return PlatformPaths.resolveRigBanksDirectory(
      baseDirectoryOverride: _baseDirectoryOverride,
    );
  }

  /// Sanitizes a human-readable bank name into a safe, portable folder ID.
  static String sanitizeBankId(String rawName) {
    final normalized = rawName
        .trim()
        .toLowerCase()
        .replaceAll(_invalidIdChars, '_')
        .replaceAll(_multiUnderscore, '_')
        .replaceAll(RegExp(r'^[_-]+|[_-]+$'), '');
    if (normalized.isEmpty) {
      return 'rig_bank';
    }
    return normalized.length > 64 ? normalized.substring(0, 64) : normalized;
  }

  /// Formats the per-slot WAV filename inside a bank directory (`slot_01.wav`).
  static String slotWavFileName(int slotNumber) {
    return 'slot_${slotNumber.toString().padLeft(2, '0')}.wav';
  }

  /// Lists all valid saved Rig Banks sorted by most recently updated first.
  Future<List<RigBank>> listBanks() async {
    final baseDir = await resolveBaseDirectory();
    if (!await baseDir.exists()) {
      return const <RigBank>[];
    }

    final banks = <RigBank>[];
    await for (final entity
        in baseDir.list(recursive: false, followLinks: false)) {
      if (entity is! Directory) {
        continue;
      }
      final manifestFile = File(
        PlatformPaths.joinPath(entity.path, _manifestFileName),
      );
      if (!await manifestFile.exists()) {
        continue;
      }
      try {
        final rawJson = await manifestFile.readAsString();
        final decoded = jsonDecode(rawJson);
        if (decoded is! Map<String, dynamic>) {
          throw const FormatException('bank.json root must be a JSON object.');
        }
        banks.add(RigBank.fromJson(decoded));
      } catch (e) {
        _logger.warn(
          LogCategory.bank,
          'Skipping unreadable Rig Bank manifest at "${manifestFile.path}": $e',
        );
      }
    }

    banks.sort((a, b) {
      final timeCmp = b.updatedAt.compareTo(a.updatedAt);
      if (timeCmp != 0) {
        return timeCmp;
      }
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return banks;
  }

  /// Saves a slot arrangement as a self-contained portable Rig Bank folder
  /// with `bank.json` and copied `slot_XX.wav` files for occupied slots.
  Future<RigBank> saveBank({
    required String name,
    String notes = '',
    required List<IrSlot> slots,
    DeviceProfile profile = DeviceProfile.sonicakeSonicIr,
    ToneShapingSettings toneShaping = ToneShapingSettings.bypassed,
    String? activeDrivePath,
    String? id,
  }) async {
    final trimmedName = name.trim();
    if (trimmedName.isEmpty) {
      throw ArgumentError.value(name, 'name', 'Rig Bank name cannot be empty.');
    }
    if (slots.length != profile.slotCount) {
      throw ArgumentError.value(
        slots.length,
        'slots.length',
        'Expected ${profile.slotCount} slots for ${profile.name}.',
      );
    }

    try {
      final baseDir = await resolveBaseDirectory();
      if (!await baseDir.exists()) {
        await baseDir.create(recursive: true);
      }

      final String bankId;
      DateTime? preservedCreatedAt;

      if (id != null && id.trim().isNotEmpty) {
        bankId = _validateBankId(id.trim());
        final existingManifest = File(
          PlatformPaths.joinPath(
            PlatformPaths.joinPath(baseDir.path, bankId),
            _manifestFileName,
          ),
        );
        if (await existingManifest.exists()) {
          try {
            final existing = RigBank.fromJson(
              jsonDecode(await existingManifest.readAsString())
                  as Map<String, dynamic>,
            );
            preservedCreatedAt = existing.createdAt;
          } catch (_) {
            // Overwrite malformed manifest cleanly.
          }
        }
      } else {
        bankId = await _allocateUniqueBankId(baseDir, trimmedName);
      }

      final bankDir = Directory(PlatformPaths.joinPath(baseDir.path, bankId));
      if (!await bankDir.exists()) {
        await bankDir.create(recursive: true);
      }

      // First resolve and validate all occupied slot source WAV files (or SAF
      // documents when activeDrivePath is an Android content:// URI) before
      // mutating the bank folder.
      final slotSources = <int, File>{};
      final safSlotPayloads = <int, Uint8List>{};
      final safOriginalNames = <int, String>{};
      final isSafDrive =
          activeDrivePath != null && SafBridge.isSafUri(activeDrivePath);
      Map<String, SafDocumentEntry>? safChildrenByLowerName;

      if (isSafDrive) {
        final needsSafRead = slots.any(
          (s) =>
              s.isActive &&
              (s.sourceFilePath == null || s.sourceFilePath!.isEmpty) &&
              s.existingDriveFileName != null &&
              s.existingDriveFileName!.isNotEmpty,
        );
        if (needsSafRead) {
          final children = await _safBridge.listSafTreeChildren(activeDrivePath);
          safChildrenByLowerName = <String, SafDocumentEntry>{
            for (final c in children)
              if (!c.isDirectory) c.name.toLowerCase(): c,
          };
        }
      }

      for (int i = 0; i < slots.length; i++) {
        final slot = slots[i];
        final slotNum = i + 1;
        if (!slot.isActive) {
          continue;
        }
        final localPath = slot.sourceFilePath;
        if (localPath != null && localPath.isNotEmpty) {
          final localFile = File(localPath);
          if (!await localFile.exists()) {
            throw FileSystemException(
              'WAV file missing for slot ${slotNum.toString().padLeft(2, '0')} '
              '("${slot.displayName}").',
              localPath,
            );
          }
          slotSources[slotNum] = localFile;
          continue;
        }

        if (isSafDrive &&
            slot.existingDriveFileName != null &&
            slot.existingDriveFileName!.isNotEmpty) {
          final entry =
              safChildrenByLowerName?[slot.existingDriveFileName!.toLowerCase()];
          if (entry == null) {
            throw FileSystemException(
              'SAF WAV file missing for slot ${slotNum.toString().padLeft(2, '0')} '
              '("${slot.displayName}").',
              slot.existingDriveFileName,
            );
          }
          safSlotPayloads[slotNum] = await _safBridge.readSafDocumentBytes(
            activeDrivePath,
            entry.documentId,
          );
          safOriginalNames[slotNum] = entry.name;
          continue;
        }

        final sourceFile = _resolveSlotSourceFile(slot, activeDrivePath);
        if (sourceFile == null || !await sourceFile.exists()) {
          throw FileSystemException(
            'WAV file missing for slot ${slotNum.toString().padLeft(2, '0')} '
            '("${slot.displayName}").',
            sourceFile?.path ?? slot.sourceFilePath ?? slot.existingDriveFileName,
          );
        }
        slotSources[slotNum] = sourceFile;
      }

      final metadataList = <RigBankSlotMetadata>[];
      for (int i = 0; i < slots.length; i++) {
        final slot = slots[i];
        final slotNum = i + 1;
        final wavName = slotWavFileName(slotNum);
        final destFile = File(PlatformPaths.joinPath(bankDir.path, wavName));

        final sourceFile = slotSources[slotNum];
        final safBytes = safSlotPayloads[slotNum];
        if (sourceFile != null) {
          final sameFile = await _isSameFile(sourceFile, destFile);
          if (!sameFile) {
            final bytes = await sourceFile.readAsBytes();
            await destFile.writeAsBytes(bytes, flush: true);
          }
          final cleanName = IrSlot.sanitizeDisplayName(
            slot.displayName,
            stripLeadingPrefix: false,
            fallback: 'IR_${slotNum.toString().padLeft(2, '0')}',
          );
          metadataList.add(
            RigBankSlotMetadata(
              slotNumber: slotNum,
              displayName: cleanName,
              wavFileName: wavName,
              originalFileName: IrSlot.extractBaseName(sourceFile.path),
            ),
          );
        } else if (safBytes != null) {
          await destFile.writeAsBytes(safBytes, flush: true);
          final cleanName = IrSlot.sanitizeDisplayName(
            slot.displayName,
            stripLeadingPrefix: false,
            fallback: 'IR_${slotNum.toString().padLeft(2, '0')}',
          );
          metadataList.add(
            RigBankSlotMetadata(
              slotNumber: slotNum,
              displayName: cleanName,
              wavFileName: wavName,
              originalFileName: safOriginalNames[slotNum],
            ),
          );
        } else {
          // Remove stale WAV file if overwriting an existing bank where this
          // slot is now empty.
          if (await destFile.exists()) {
            await destFile.delete();
          }
          metadataList.add(
            RigBankSlotMetadata(
              slotNumber: slotNum,
              displayName: '',
              wavFileName: null,
            ),
          );
        }
      }

      final now = _nowProvider();
      final bank = RigBank(
        id: bankId,
        name: trimmedName,
        notes: notes.trim(),
        deviceProfileId: profile.id,
        createdAt: preservedCreatedAt ?? now,
        updatedAt: now,
        slots: List<RigBankSlotMetadata>.unmodifiable(metadataList),
        toneShaping: toneShaping,
      );

      final manifestFile = File(
        PlatformPaths.joinPath(bankDir.path, _manifestFileName),
      );
      await manifestFile.writeAsString(
        '${_prettyJson.convert(bank.toJson())}\n',
        flush: true,
      );

      _logger.info(
        LogCategory.bank,
        'Saved Rig Bank "${bank.name}" (id=${bank.id}, '
        '${bank.occupiedSlotCount}/${profile.slotCount} slots) to "${bankDir.path}".',
      );
      return bank;
    } catch (e) {
      _logger.error(
        LogCategory.bank,
        'Failed to save Rig Bank "$trimmedName": $e',
      );
      rethrow;
    }
  }

  /// Loads a saved Rig Bank by [bankId] and returns hydrated [IrSlot] entries
  /// pointing to the bank's self-contained WAV files.
  Future<LoadedRigBank> loadBank(String bankId) async {
    final safeId = _validateBankId(bankId);
    try {
      final baseDir = await resolveBaseDirectory();
      final bankDir = Directory(PlatformPaths.joinPath(baseDir.path, safeId));
      final manifestFile = File(
        PlatformPaths.joinPath(bankDir.path, _manifestFileName),
      );
      if (!await manifestFile.exists()) {
        throw FileSystemException(
          'Rig Bank "$safeId" not found.',
          manifestFile.path,
        );
      }

      final decoded = jsonDecode(await manifestFile.readAsString());
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('bank.json root must be a JSON object.');
      }
      final bank = RigBank.fromJson(decoded);
      final profile = DeviceProfile.allProfiles.firstWhere(
        (p) => p.id == bank.deviceProfileId,
        orElse: () => DeviceProfile.sonicakeSonicIr,
      );

      final metaBySlot = <int, RigBankSlotMetadata>{
        for (final meta in bank.slots) meta.slotNumber: meta,
      };

      final loadedSlots = <IrSlot>[];
      for (int slotNum = 1; slotNum <= profile.slotCount; slotNum++) {
        final meta = metaBySlot[slotNum];
        if (meta == null || !meta.isOccupied) {
          loadedSlots.add(IrSlot.empty(slotNum));
          continue;
        }

        final wavFileName = meta.wavFileName!;
        if (wavFileName.contains('/') ||
            wavFileName.contains('\\') ||
            wavFileName.contains('..')) {
          throw FormatException(
            'Unsafe WAV filename "$wavFileName" in Rig Bank "$safeId".',
          );
        }

        final wavFile = File(PlatformPaths.joinPath(bankDir.path, wavFileName));
        if (!await wavFile.exists()) {
          throw FileSystemException(
            'Missing WAV payload "$wavFileName" for slot '
            '${slotNum.toString().padLeft(2, '0')} in Rig Bank "${bank.name}".',
            wavFile.path,
          );
        }

        final cleanName = IrSlot.sanitizeDisplayName(
          meta.displayName,
          stripLeadingPrefix: false,
          fallback: 'IR_${slotNum.toString().padLeft(2, '0')}',
        );
        loadedSlots.add(
          IrSlot(
            slotNumber: slotNum,
            displayName: cleanName,
            sourceFilePath: wavFile.path,
            status: SlotStatus.pendingConvert,
          ),
        );
      }

      _logger.info(
        LogCategory.bank,
        'Loaded Rig Bank "${bank.name}" (id=${bank.id}, '
        '${bank.occupiedSlotCount}/${profile.slotCount} occupied slots).',
      );
      return LoadedRigBank(
        bank: bank,
        slots: loadedSlots,
        bankDirectoryPath: bankDir.path,
      );
    } catch (e) {
      _logger.error(
        LogCategory.bank,
        'Failed to load Rig Bank "$safeId": $e',
      );
      rethrow;
    }
  }

  /// Renames an existing Rig Bank (and optionally updates its [notes]) while
  /// preserving its stored WAV payloads and folder ID.
  Future<RigBank> renameBank(
    String bankId,
    String newName, {
    String? notes,
  }) async {
    final safeId = _validateBankId(bankId);
    final trimmedName = newName.trim();
    if (trimmedName.isEmpty) {
      throw ArgumentError.value(
        newName,
        'newName',
        'New Rig Bank name cannot be empty.',
      );
    }

    try {
      final baseDir = await resolveBaseDirectory();
      final bankDir = Directory(PlatformPaths.joinPath(baseDir.path, safeId));
      final manifestFile = File(
        PlatformPaths.joinPath(bankDir.path, _manifestFileName),
      );
      if (!await manifestFile.exists()) {
        throw FileSystemException(
          'Rig Bank "$safeId" not found.',
          manifestFile.path,
        );
      }

      final decoded = jsonDecode(await manifestFile.readAsString());
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('bank.json root must be a JSON object.');
      }
      final existing = RigBank.fromJson(decoded);
      final updated = existing.copyWith(
        name: trimmedName,
        notes: notes != null ? notes.trim() : existing.notes,
        updatedAt: _nowProvider(),
      );

      await manifestFile.writeAsString(
        '${_prettyJson.convert(updated.toJson())}\n',
        flush: true,
      );

      _logger.info(
        LogCategory.bank,
        'Renamed Rig Bank id=${updated.id}: "${existing.name}" -> "${updated.name}".',
      );
      return updated;
    } catch (e) {
      _logger.error(
        LogCategory.bank,
        'Failed to rename Rig Bank "$safeId": $e',
      );
      rethrow;
    }
  }

  /// Permanently deletes a saved Rig Bank directory and its WAV payloads.
  Future<void> deleteBank(String bankId) async {
    final safeId = _validateBankId(bankId);
    try {
      final baseDir = await resolveBaseDirectory();
      final bankDir = Directory(PlatformPaths.joinPath(baseDir.path, safeId));
      if (!await bankDir.exists()) {
        throw FileSystemException(
          'Rig Bank "$safeId" does not exist.',
          bankDir.path,
        );
      }
      await bankDir.delete(recursive: true);
      _logger.info(
        LogCategory.bank,
        'Deleted Rig Bank id=$safeId ("${bankDir.path}").',
      );
    } catch (e) {
      _logger.error(
        LogCategory.bank,
        'Failed to delete Rig Bank "$safeId": $e',
      );
      rethrow;
    }
  }

  Future<String> _allocateUniqueBankId(Directory baseDir, String name) async {
    final baseId = sanitizeBankId(name);
    var candidate = baseId;
    int suffix = 2;
    while (await Directory(PlatformPaths.joinPath(baseDir.path, candidate))
        .exists()) {
      candidate = '${baseId}_$suffix';
      suffix++;
    }
    return candidate;
  }

  String _validateBankId(String bankId) {
    if (bankId.isEmpty ||
        bankId.contains('/') ||
        bankId.contains('\\') ||
        bankId.contains('..')) {
      throw ArgumentError.value(bankId, 'bankId', 'Invalid Rig Bank ID.');
    }
    return bankId;
  }

  File? _resolveSlotSourceFile(IrSlot slot, String? activeDrivePath) {
    final localPath = slot.sourceFilePath;
    if (localPath != null && localPath.isNotEmpty) {
      return File(localPath);
    }
    final driveFile = slot.existingDriveFileName;
    if (driveFile != null &&
        driveFile.isNotEmpty &&
        activeDrivePath != null &&
        activeDrivePath.isNotEmpty) {
      return File(PlatformPaths.joinPath(activeDrivePath, driveFile));
    }
    return null;
  }

  Future<bool> _isSameFile(File a, File b) async {
    try {
      if (!await a.exists() || !await b.exists()) {
        return false;
      }
      return (await a.resolveSymbolicLinks()) ==
          (await b.resolveSymbolicLinks());
    } on FileSystemException {
      return a.absolute.path == b.absolute.path;
    }
  }
}

