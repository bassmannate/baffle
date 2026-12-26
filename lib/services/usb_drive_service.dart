import 'dart:io';
import 'dart:typed_data';

import '../dsp/biquad_filter.dart';
import '../dsp/ir_processor.dart';
import '../dsp/wav_codec.dart';
import '../models/device_profile.dart';
import '../models/ir_slot.dart';
import 'desktop_picker_service.dart';
import 'diagnostic_logger.dart';
import 'saf_bridge.dart';

/// Represents a single WAV file stored inside `_baffle_backup/`.
class SonicIrBackupFile {
  const SonicIrBackupFile({
    required this.originalFileName,
    required this.storedName,
    required this.byteSize,
    this.slotNumber,
    this.sourcePath,
    this.safDocumentId,
  });

  /// Original root filename (with any SAF timestamp prefix stripped).
  final String originalFileName;

  /// Filename as stored inside `_baffle_backup/`.
  final String storedName;

  /// Raw file length in bytes.
  final int byteSize;

  /// Parsed 1-based slot number (`1..11`) if the filename carries a valid slot
  /// prefix, otherwise `null`.
  final int? slotNumber;

  /// Local filesystem path for desktop backups (`dart:io`).
  final String? sourcePath;

  /// Android SAF document ID for SAF backups.
  final String? safDocumentId;

  /// Two-digit zero-padded slot label (`01`..`11`), or `null` if unprefixed.
  String? get formattedSlotNumber =>
      slotNumber != null ? slotNumber!.toString().padLeft(2, '0') : null;
}

/// Logical backup set discovered inside `_baffle_backup/` (either a desktop
/// timestamped subdirectory, a group of SAF timestamp-prefixed flat files, or
/// ungrouped legacy flat WAV files).
class SonicIrBackupSet {
  const SonicIrBackupSet({
    required this.id,
    required this.displayLabel,
    required this.locationLabel,
    required this.files,
    this.timestamp,
    this.isFlat = false,
  });

  /// Stable backup identifier (e.g., `20261213_143045`, `20261213_143045_1`, or `ungrouped`).
  final String id;

  /// Parsed timestamp when available (used for newest-first sorting).
  final DateTime? timestamp;

  /// Readable timestamp or label shown in the picker UI.
  final String displayLabel;

  /// Relative directory location (e.g., `_baffle_backup/20261213_143045/`).
  final String locationLabel;

  /// WAV files belonging to this backup set, ordered by slot number then name.
  final List<SonicIrBackupFile> files;

  /// Whether files reside directly inside `_baffle_backup/` (SAF/legacy flat layout).
  final bool isFlat;

  /// Subset of [files] with identifiable slot numbers (`1..slotCount`).
  List<SonicIrBackupFile> get slotFiles =>
      files.where((f) => f.slotNumber != null).toList(growable: false);

  /// Concise summary (e.g., `3 files · Slots 01, 02, 04`).
  String get slotSummary {
    final fileWord = files.length == 1 ? '1 file' : '${files.length} files';
    final slots = slotFiles
        .map((f) => f.formattedSlotNumber!)
        .toSet()
        .toList()
      ..sort();
    if (slots.isEmpty) {
      return '$fileWord · unprefixed';
    }
    return '$fileWord · Slots ${slots.join(', ')}';
  }
}

/// Dry-run preview produced before restoring files from `_baffle_backup/`.
class SonicIrRestorePreview {
  const SonicIrRestorePreview({
    required this.drivePath,
    required this.profile,
    required this.backupSet,
    required this.filesToRestore,
    required this.overwrittenOrRemovedRootFiles,
    required this.indexFilesToDelete,
    this.singleSlotNumber,
    this.driveDisplayLabel,
  });

  final String drivePath;
  final String? driveDisplayLabel;
  final DeviceProfile profile;
  final SonicIrBackupSet backupSet;
  final List<SonicIrBackupFile> filesToRestore;
  final int? singleSlotNumber;
  final List<String> overwrittenOrRemovedRootFiles;
  final List<String> indexFilesToDelete;

  bool get isSingleSlot => singleSlotNumber != null;

  bool get willDeleteIndexFiles => indexFilesToDelete.isNotEmpty;
}

/// Outcome returned after a verbatim byte-for-byte restore from `_baffle_backup/`.
class SonicIrRestoreResult {
  const SonicIrRestoreResult({
    required this.drivePath,
    required this.backupLabel,
    required this.restoredFiles,
    required this.removedRootFiles,
    required this.deletedIndexFiles,
    required this.indexFileDeleted,
    required this.restoredByteSizes,
  });

  final String drivePath;
  final String backupLabel;
  final List<String> restoredFiles;
  final List<String> removedRootFiles;
  final List<String> deletedIndexFiles;
  final bool indexFileDeleted;
  final Map<String, int> restoredByteSizes;
}

/// Represents a detected mounted USB volume or removable drive path.
class DetectedDrive {
  const DetectedDrive({
    required this.path,
    required this.label,
    this.looksLikeSonicIr = false,
    this.isSaf = false,
  });

  final String path;
  final String label;
  final bool looksLikeSonicIr;
  final bool isSaf;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DetectedDrive &&
          runtimeType == other.runtimeType &&
          path == other.path;

  @override
  int get hashCode => path.hashCode;
}

/// Result of inspecting a pedal USB drive root directory.
class DriveScanResult {
  const DriveScanResult({
    required this.drivePath,
    required this.profile,
    required this.slots,
    required this.displacedRootWavs,
    required this.corruptFiles,
    required this.foundIndexFiles,
    this.ignoredEntries = const <String>[],
  });

  final String drivePath;
  final DeviceProfile profile;
  final List<IrSlot> slots;

  /// Root `.wav`/`.WAV` files without a valid `01 `..`11 ` slot prefix,
  /// out-of-range prefixes (e.g., `00 `, `12 `), or duplicate slot prefixes.
  final List<String> displacedRootWavs;

  /// Root slot `.wav` filenames that are 0 bytes or fail WAV validation.
  final List<String> corruptFiles;

  /// Root index/cache filenames matching `profile.indexFilesToDelete`.
  final List<String> foundIndexFiles;

  /// System/OS directories or metadata entries skipped during scanning.
  final List<String> ignoredEntries;

  bool get hasWarnings =>
      displacedRootWavs.isNotEmpty || corruptFiles.isNotEmpty;
}

/// Per-slot verification record produced after syncing to the pedal drive.
class SyncedSlotVerification {
  const SyncedSlotVerification({
    required this.slotNumber,
    required this.fileName,
    required this.byteSize,
    required this.wasConverted,
    required this.wasRenamed,
    required this.sizeMatchesSpec,
  });

  final int slotNumber;
  final String fileName;
  final int byteSize;
  final bool wasConverted;
  final bool wasRenamed;
  final bool sizeMatchesSpec;
}

/// Structured summary returned by [UsbDriveService.syncToDrive].
class SyncResult {
  const SyncResult({
    required this.drivePath,
    required this.syncedSlotCount,
    required this.convertedCount,
    required this.renamedCount,
    required this.unchangedCount,
    required this.backedUpFileCount,
    required this.backedUpFiles,
    required this.backupDirectoryPath,
    required this.indexFileDeleted,
    required this.deletedIndexFiles,
    required this.verifiedSlots,
    this.warnings = const <String>[],
  });

  final String drivePath;
  final int syncedSlotCount;
  final int convertedCount;
  final int renamedCount;
  final int unchangedCount;
  final int backedUpFileCount;
  final List<String> backedUpFiles;
  final String? backupDirectoryPath;
  final bool indexFileDeleted;
  final List<String> deletedIndexFiles;
  final List<SyncedSlotVerification> verifiedSlots;
  final List<String> warnings;

  bool get allVerified => verifiedSlots.every((v) => v.sizeMatchesSpec);
}

/// Action kind for a slot that will be written or renamed during a sync.
enum SyncWriteKind {
  /// New or replacement local WAV that will be DSP-converted and written.
  convertAndWrite,

  /// Existing pedal WAV that will be renamed and/or moved to a new dial slot.
  renameOrReorder,
}

/// Preview entry describing a single slot write or rename/reorder operation.
class SyncPreviewSlotWrite {
  const SyncPreviewSlotWrite({
    required this.slotNumber,
    required this.targetFileName,
    required this.targetByteSize,
    required this.sampleLength,
    required this.kind,
    this.sourceFileName,
    this.previousFileName,
  });

  final int slotNumber;
  final String targetFileName;
  final int targetByteSize;
  final int sampleLength;
  final SyncWriteKind kind;
  final String? sourceFileName;
  final String? previousFileName;

  String get formattedSlotNumber => slotNumber.toString().padLeft(2, '0');
}

/// Preview entry describing a slot that currently holds a file on the drive
/// and will be cleared/removed during sync.
class SyncPreviewSlotClear {
  const SyncPreviewSlotClear({
    required this.slotNumber,
    required this.existingFileName,
    this.isCorrupt = false,
    this.willArchiveToBackup = true,
  });

  final int slotNumber;
  final String existingFileName;
  final bool isCorrupt;
  final bool willArchiveToBackup;

  String get formattedSlotNumber => slotNumber.toString().padLeft(2, '0');
}

/// Structured dry-run summary displayed in the Pre-Sync Preview dialog before
/// executing a destructive/write sync to a desktop drive or Android SAF volume.
class SyncPreviewPlan {
  const SyncPreviewPlan({
    required this.drivePath,
    required this.profile,
    required this.slotsToWrite,
    required this.slotsToClear,
    required this.filesToBackup,
    required this.indexFilesToDelete,
    this.unchangedSlotCount = 0,
    this.driveDisplayLabel,
    this.toneShaping = ToneShapingSettings.bypassed,
  });

  final String drivePath;
  final DeviceProfile profile;
  final List<SyncPreviewSlotWrite> slotsToWrite;
  final List<SyncPreviewSlotClear> slotsToClear;
  final List<String> filesToBackup;
  final List<String> indexFilesToDelete;
  final int unchangedSlotCount;
  final String? driveDisplayLabel;
  final ToneShapingSettings toneShaping;

  /// Whether executing sync will actually write, rename, clear, or archive
  /// any WAV files on the target drive.
  bool get hasChanges =>
      slotsToWrite.isNotEmpty ||
      slotsToClear.isNotEmpty ||
      filesToBackup.isNotEmpty;

  /// Number of slots queued for DSP conversion and write.
  int get convertCount => slotsToWrite
      .where((item) => item.kind == SyncWriteKind.convertAndWrite)
      .length;

  /// Number of existing pedal slots queued for rename or dial reorder.
  int get renameCount => slotsToWrite
      .where((item) => item.kind == SyncWriteKind.renameOrReorder)
      .length;

  /// Whether at least one pedal index/cache file (e.g. `FILELIST`) will be deleted.
  bool get willDeleteIndexFiles => indexFilesToDelete.isNotEmpty;
}

class _PreparedConversion {
  const _PreparedConversion({
    required this.slot,
    required this.targetFileName,
    required this.wavBytes,
  });

  final IrSlot slot;
  final String targetFileName;
  final Uint8List wavBytes;
}

class _StagedRename {
  const _StagedRename({
    required this.slotNumber,
    required this.stagedFilePath,
    required this.targetFileName,
  });

  final int slotNumber;
  final String stagedFilePath;
  final String targetFileName;
}

class _StagedSafRename {
  const _StagedSafRename({
    required this.slotNumber,
    required this.sourceDocumentId,
    required this.sourceFileName,
    required this.targetFileName,
    required this.bytes,
  });

  final int slotNumber;
  final String sourceDocumentId;
  final String sourceFileName;
  final String targetFileName;
  final Uint8List bytes;
}

/// Pure-Dart USB mass-storage volume detector, native desktop/SAF file/folder
/// picker wrapper, drive scanner, and safe SonicIR sync orchestrator.
class UsbDriveService {
  UsbDriveService({
    IrProcessor? processor,
    WavDecoder? decoder,
    DiagnosticLogger? logger,
    SafBridge? safBridge,
    DesktopPickerService? desktopPicker,
    bool? isAndroidOverride,
    DateTime Function()? nowProvider,
    Future<List<DetectedDrive>> Function()? driveDetectorOverride,
    Future<String?> Function({String? initialDirectory})? folderPickerOverride,
    Future<List<String>> Function({
      bool allowMultiple,
      String? initialDirectory,
    })? wavPickerOverride,
  })  : _logger = logger ?? DiagnosticLogger.instance,
        _processor = processor ??
            IrProcessor(logger: logger ?? DiagnosticLogger.instance),
        _decoder = decoder ?? const WavDecoder(),
        _safBridge = safBridge ?? const MethodChannelSafBridge(),
        _desktopPicker = desktopPicker ??
            DesktopPickerService(logger: logger ?? DiagnosticLogger.instance),
        _isAndroidOverride = isAndroidOverride,
        _nowProvider = nowProvider ?? DateTime.now,
        _driveDetectorOverride = driveDetectorOverride,
        _folderPickerOverride = folderPickerOverride,
        _wavPickerOverride = wavPickerOverride;

  final DiagnosticLogger _logger;
  final IrProcessor _processor;
  final WavDecoder _decoder;
  final SafBridge _safBridge;
  final DesktopPickerService _desktopPicker;
  final bool? _isAndroidOverride;
  final DateTime Function() _nowProvider;
  final Future<List<DetectedDrive>> Function()? _driveDetectorOverride;
  final Future<String?> Function({String? initialDirectory})?
      _folderPickerOverride;
  final Future<List<String>> Function({
    bool allowMultiple,
    String? initialDirectory,
  })? _wavPickerOverride;

  String? _lastLoggedSafUri;
  bool? _lastLoggedSafConnected;

  /// Active SAF bridge (MethodChannel on Android, or injected fake in tests).
  SafBridge get safBridge => _safBridge;

  /// Active desktop native file/folder picker service (Linux/Windows).
  DesktopPickerService get desktopPicker => _desktopPicker;

  /// Whether Android SAF transport and pickers should be used.
  bool get isAndroid => _isAndroidOverride ?? Platform.isAndroid;

  static final RegExp _slotPrefixWavPattern = RegExp(
    r'^(\d{2})[ _](.+)\.wav$',
    caseSensitive: false,
  );

  /// Returns `true` if [entryName] matches one of [profile.indexFilesToDelete]
  /// (exact match or `<TARGET>.*` cache variant, case-insensitive, excluding `.wav`).
  static bool isIndexCacheFile(String entryName, DeviceProfile profile) {
    final lower = entryName.toLowerCase();
    if (lower.endsWith('.wav')) {
      return false;
    }
    for (final target in profile.indexFilesToDelete) {
      final targetLower = target.toLowerCase();
      if (lower == targetLower || lower.startsWith('$targetLower.')) {
        return true;
      }
    }
    return false;
  }

  /// Returns `true` if [entryName] is an OS metadata directory/file or Baffle's
  /// own backup folder that must be ignored when scanning a USB drive root.
  static bool isIgnoredSystemEntry(String entryName) {
    final lower = entryName.toLowerCase();
    if (lower == '.trash' || lower.startsWith('.trash-')) {
      return true;
    }
    if (lower == 'system volume information' ||
        lower == r'$recycle.bin' ||
        lower == '.spotlight-v100' ||
        lower == '.fseventsd' ||
        lower == '_baffle_backup') {
      return true;
    }
    if (lower.startsWith('._')) {
      return true;
    }
    return false;
  }

  static const Set<String> _linuxRemovableFsTypes = <String>{
    'vfat',
    'exfat',
    'msdos',
    'ntfs',
    'fuseblk',
  };

  static final RegExp _octalEscapePattern = RegExp(r'\\([0-7]{3})');

  /// Parses Linux `/proc/mounts` contents and returns mount points backed by
  /// common removable USB filesystems (`vfat`, `exfat`, `msdos`, `ntfs`,
  /// `fuseblk`) located under `/media`, `/run/media`, or `/mnt`.
  static List<String> parseLinuxProcMounts(String procMountsContents) {
    final mountPoints = <String>[];
    for (final rawLine in procMountsContents.split('\n')) {
      final line = rawLine.trim();
      if (line.isEmpty || line.startsWith('#')) {
        continue;
      }
      final fields = line.split(RegExp(r'\s+'));
      if (fields.length < 3) {
        continue;
      }
      final mountPoint = _unescapeProcMountsField(fields[1]);
      final fsType = fields[2].toLowerCase();
      if (!_linuxRemovableFsTypes.contains(fsType)) {
        continue;
      }
      if (mountPoint.startsWith('/media/') ||
          mountPoint.startsWith('/run/media/') ||
          mountPoint.startsWith('/mnt/')) {
        mountPoints.add(mountPoint);
      }
    }
    return mountPoints;
  }

  static String _unescapeProcMountsField(String value) {
    return value.replaceAllMapped(_octalEscapePattern, (match) {
      final codeUnit = int.parse(match.group(1)!, radix: 8);
      return String.fromCharCode(codeUnit);
    });
  }

  /// Deduplicates and sorts [drives] so user-selected Android SAF volumes and
  /// volumes that look like a SonicIR pedal appear first, then alphabetically.
  static List<DetectedDrive> sortDetectedDrives(
    Iterable<DetectedDrive> drives,
  ) {
    final seen = <String>{};
    final sorted = <DetectedDrive>[];
    for (final drive in drives) {
      final normalized = _normalizeDirectoryPath(drive.path);
      if (seen.add(normalized)) {
        sorted.add(
          normalized == drive.path
              ? drive
              : DetectedDrive(
                  path: normalized,
                  label: drive.label,
                  looksLikeSonicIr: drive.looksLikeSonicIr,
                  isSaf: drive.isSaf,
                ),
        );
      }
    }
    int rank(DetectedDrive d) {
      if (d.isSaf && d.looksLikeSonicIr) return 0;
      if (d.isSaf) return 1;
      if (d.looksLikeSonicIr) return 2;
      return 3;
    }

    sorted.sort((a, b) {
      final rankCmp = rank(a).compareTo(rank(b));
      if (rankCmp != 0) {
        return rankCmp;
      }
      return a.path.toLowerCase().compareTo(b.path.toLowerCase());
    });
    return sorted;
  }

  /// Queries the persisted Android SAF USB-OTG tree and logs mount/disconnect
  /// state transitions without flooding routine polling ticks.
  Future<SafTreeInfo?> getSavedSafTree() async {
    try {
      final info = await _safBridge.getSavedSafTreeDirectory();
      if (info == null) {
        if (_lastLoggedSafUri != null) {
          _logger.info(
            LogCategory.usb,
            'Cleared persisted SAF USB volume ($_lastLoggedSafUri).',
          );
        }
        _lastLoggedSafUri = null;
        _lastLoggedSafConnected = null;
        return null;
      }

      final uriChanged = _lastLoggedSafUri != info.uri;
      final statusChanged = _lastLoggedSafConnected != info.connected;
      if (uriChanged || statusChanged) {
        if (info.connected) {
          _logger.info(
            LogCategory.usb,
            'SAF USB volume connected: "${info.displayName}" (${info.uri}).',
          );
        } else {
          _logger.warn(
            LogCategory.usb,
            'SAF USB volume "${info.displayName}" (${info.uri}) is '
            'disconnected or permission was revoked.',
          );
        }
        _lastLoggedSafUri = info.uri;
        _lastLoggedSafConnected = info.connected;
      }
      return info;
    } catch (e) {
      _logger.error(
        LogCategory.usb,
        'Failed to inspect persisted SAF USB volume: $e',
      );
      return null;
    }
  }

  /// Opens the Android SAF directory picker to pair a SonicIR USB-OTG drive.
  Future<SafTreeInfo?> pickSafDrive() async {
    try {
      final selected = await _safBridge.pickSafTreeDirectory();
      if (selected == null) {
        _logger.info(
          LogCategory.usb,
          'SAF USB drive selection cancelled by user.',
        );
        return null;
      }
      _lastLoggedSafUri = selected.uri;
      _lastLoggedSafConnected = selected.connected;
      _logger.info(
        LogCategory.usb,
        'Selected SAF USB drive: "${selected.displayName}" (${selected.uri}).',
      );
      return selected;
    } catch (e) {
      _logger.error(LogCategory.usb, 'SAF USB drive selection failed: $e');
      rethrow;
    }
  }

  /// Releases persisted SAF URI permissions and disconnects the paired drive.
  Future<void> clearSavedSafDrive() async {
    try {
      final previousUri = _lastLoggedSafUri;
      await _safBridge.clearSavedSafTreeDirectory();
      _lastLoggedSafUri = null;
      _lastLoggedSafConnected = null;
      _logger.info(
        LogCategory.usb,
        'Disconnected SAF USB drive'
        '${previousUri != null ? ' ($previousUri)' : ''}.',
      );
    } catch (e) {
      _logger.error(LogCategory.usb, 'Failed to disconnect SAF USB drive: $e');
      rethrow;
    }
  }

  /// Auto-detects likely mounted removable USB volumes on Linux, Windows, and
  /// Android, prioritizing user-paired SAF drives and Sonicake SonicIR volumes.
  Future<List<DetectedDrive>> detectUsbDrives() async {
    if (_driveDetectorOverride != null) {
      return sortDetectedDrives(await _driveDetectorOverride());
    }

    final safDrives = <DetectedDrive>[];
    final candidates = <String>[];

    if (isAndroid) {
      final savedSaf = await getSavedSafTree();
      if (savedSaf != null && savedSaf.connected) {
        final looksLikeSonicIr = await _probeSafLooksLikeSonicIr(savedSaf.uri);
        safDrives.add(
          DetectedDrive(
            path: savedSaf.uri,
            label: '${savedSaf.displayName} (SAF)',
            looksLikeSonicIr: looksLikeSonicIr,
            isSaf: true,
          ),
        );
      }

      for (final parentPath in const <String>['/storage', '/mnt/media_rw']) {
        final subdirs = await _listImmediateSubdirectories(parentPath);
        for (final dirPath in subdirs) {
          final base = IrSlot.extractBaseName(dirPath).toLowerCase();
          if (base == 'emulated' || base == 'self') {
            continue;
          }
          candidates.add(dirPath);
        }
      }
    } else if (Platform.isLinux) {
      // 1. Check /proc/mounts for mounted removable filesystems under
      //    /media, /run/media, and /mnt.
      try {
        final procMounts = File('/proc/mounts');
        if (await procMounts.exists()) {
          final contents = await procMounts.readAsString();
          candidates.addAll(parseLinuxProcMounts(contents));
        }
      } on FileSystemException {
        // Ignore unreadable /proc/mounts gracefully.
      }

      // 2. Scan /media/$USER/*, /run/media/$USER/*, /media/*/*,
      //    /run/media/*/*, and /mnt/*.
      final user =
          Platform.environment['USER'] ?? Platform.environment['LOGNAME'] ?? '';
      final singleLevelParents = <String>[
        if (user.isNotEmpty) '/media/$user',
        if (user.isNotEmpty) '/run/media/$user',
        '/mnt',
      ];
      for (final parentPath in singleLevelParents) {
        candidates.addAll(await _listImmediateSubdirectories(parentPath));
      }

      for (final twoLevelRoot in const <String>['/media', '/run/media']) {
        final userDirs = await _listImmediateSubdirectories(twoLevelRoot);
        for (final userDir in userDirs) {
          candidates.addAll(await _listImmediateSubdirectories(userDir));
        }
      }
    } else if (Platform.isWindows) {
      for (int code = 'D'.codeUnitAt(0); code <= 'Z'.codeUnitAt(0); code++) {
        final driveRoot = '${String.fromCharCode(code)}:\\';
        try {
          if (await Directory(driveRoot).exists()) {
            candidates.add(driveRoot);
          }
        } on FileSystemException {
          // Skip inaccessible drive letters.
        }
      }
    }

    final fsDrives = await inspectDriveCandidates(candidates);
    return sortDetectedDrives(<DetectedDrive>[...safDrives, ...fsDrives]);
  }

  /// Inspects candidate mount directories, checks whether each looks like a
  /// SonicIR pedal volume, and returns them sorted with SonicIR drives first.
  Future<List<DetectedDrive>> inspectDriveCandidates(
    Iterable<String> candidatePaths,
  ) async {
    final seenPaths = <String>{};
    final detected = <DetectedDrive>[];

    for (final rawPath in candidatePaths) {
      final normalized = _normalizeDirectoryPath(rawPath);
      if (normalized.isEmpty || !seenPaths.add(normalized)) {
        continue;
      }
      try {
        if (!await Directory(normalized).exists()) {
          continue;
        }
      } on FileSystemException {
        continue;
      }
      final looksLikeSonicIr = await _probeLooksLikeSonicIr(normalized);
      final label = _formatDriveLabel(normalized);
      detected.add(
        DetectedDrive(
          path: normalized,
          label: label,
          looksLikeSonicIr: looksLikeSonicIr,
        ),
      );
    }

    return sortDetectedDrives(detected);
  }

  Future<List<String>> _listImmediateSubdirectories(String parentPath) async {
    final dirs = <String>[];
    try {
      final parentDir = Directory(parentPath);
      if (!await parentDir.exists()) {
        return dirs;
      }
      await for (final entity
          in parentDir.list(recursive: false, followLinks: false)) {
        if (entity is Directory) {
          dirs.add(entity.path);
        }
      }
    } on FileSystemException {
      // Skip unreadable mount parents gracefully.
    }
    return dirs;
  }

  /// Opens a native folder picker (`ACTION_OPEN_DOCUMENT_TREE` on Android;
  /// zero-dependency [DesktopPickerService] `zenity`/`kdialog` on Linux or
  /// PowerShell `FolderBrowserDialog` on Windows). Returns `null` if cancelled.
  Future<String?> pickFolder({
    String? initialDirectory,
    String? title,
  }) async {
    if (_folderPickerOverride != null) {
      return _folderPickerOverride(initialDirectory: initialDirectory);
    }

    if (isAndroid) {
      final tree = await pickSafDrive();
      return tree?.uri;
    }

    return _desktopPicker.pickDirectory(
      initialDirectory: initialDirectory,
      title: title ?? 'Select Pedal USB Drive Folder',
    );
  }

  /// Opens a native WAV file picker (`ACTION_OPEN_DOCUMENT` via [SafBridge] on
  /// Android; [DesktopPickerService] on Linux/Windows).
  Future<List<String>> pickWavFiles({
    bool allowMultiple = true,
    String? initialDirectory,
    String? title,
    bool? useAndroidSaf,
  }) async {
    if (_wavPickerOverride != null) {
      return _wavPickerOverride(
        allowMultiple: allowMultiple,
        initialDirectory: initialDirectory,
      );
    }

    if (useAndroidSaf ?? isAndroid) {
      try {
        final picked = await _safBridge.pickAudioWavFiles(
          allowMultiple: allowMultiple,
        );
        if (picked.isNotEmpty) {
          _logger.info(
            LogCategory.usb,
            'Imported ${picked.length} WAV file(s) via Android SAF document picker.',
          );
        }
        return picked;
      } catch (e) {
        _logger.error(
          LogCategory.usb,
          'Android SAF audio picker failed: $e',
        );
        rethrow;
      }
    }

    return _desktopPicker.pickWavFiles(
      allowMultiple: allowMultiple,
      initialDirectory: initialDirectory,
      title: title,
    );
  }

  /// Computes a dry-run [SyncPreviewPlan] describing every slot write/rename,
  /// slot clear, `_baffle_backup/` archive, and index-file deletion (`FILELIST`)
  /// that [syncToDrive] will perform for [slots] against [drivePath].
  ///
  /// Works identically for desktop `dart:io` directories and Android SAF URIs.
  Future<SyncPreviewPlan> previewSync({
    required String drivePath,
    required List<IrSlot> slots,
    DeviceProfile profile = DeviceProfile.sonicakeSonicIr,
    String? driveDisplayLabel,
    ToneShapingSettings toneShaping = ToneShapingSettings.bypassed,
  }) async {
    final normalizedPath = _normalizeDirectoryPath(drivePath);
    if (slots.length != profile.slotCount) {
      throw ArgumentError.value(
        slots.length,
        'slots.length',
        'Expected ${profile.slotCount} slots for ${profile.name}.',
      );
    }

    final currentRootWavNames = <String>[];
    final indexFilesOnDrive = <String>[];

    if (SafBridge.isSafUri(normalizedPath)) {
      final List<SafDocumentEntry> entries;
      try {
        entries = await _safBridge.listSafTreeChildren(normalizedPath);
      } catch (e) {
        throw FileSystemException(
          'SAF USB drive is disconnected or permission was revoked ($e).',
          normalizedPath,
        );
      }
      for (final entry in entries) {
        final name = entry.name;
        if (name.isEmpty || isIgnoredSystemEntry(name) || entry.isDirectory) {
          continue;
        }
        if (isIndexCacheFile(name, profile)) {
          indexFilesOnDrive.add(name);
          continue;
        }
        if (name.toLowerCase().endsWith('.wav')) {
          currentRootWavNames.add(name);
        }
      }
    } else {
      final driveDir = Directory(normalizedPath);
      if (!await driveDir.exists()) {
        throw FileSystemException(
          'Target drive directory does not exist.',
          normalizedPath,
        );
      }
      await for (final entity
          in driveDir.list(recursive: false, followLinks: false)) {
        final name = IrSlot.extractBaseName(entity.path);
        if (name.isEmpty || isIgnoredSystemEntry(name) || entity is! File) {
          continue;
        }
        if (isIndexCacheFile(name, profile)) {
          indexFilesOnDrive.add(name);
          continue;
        }
        if (name.toLowerCase().endsWith('.wav')) {
          currentRootWavNames.add(name);
        }
      }
    }

    currentRootWavNames.sort((a, b) {
      final ci = a.toLowerCase().compareTo(b.toLowerCase());
      return ci != 0 ? ci : a.compareTo(b);
    });
    indexFilesOnDrive.sort((a, b) {
      final ci = a.toLowerCase().compareTo(b.toLowerCase());
      return ci != 0 ? ci : a.compareTo(b);
    });

    final rootWavNamesLower = currentRootWavNames
        .map((name) => name.toLowerCase())
        .toSet();

    // Map primary root WAVs currently occupying dial slots 1..slotCount.
    final rootSlotFilesBySlot = <int, String>{};
    for (final fileName in currentRootWavNames) {
      final match = _slotPrefixWavPattern.firstMatch(fileName);
      if (match == null) continue;
      final slotNum = int.tryParse(match.group(1)!);
      final rawDisplayName = match.group(2)!.trim();
      if (slotNum == null ||
          slotNum < 1 ||
          slotNum > profile.slotCount ||
          rawDisplayName.isEmpty) {
        continue;
      }
      rootSlotFilesBySlot.putIfAbsent(slotNum, () => fileName);
    }

    final preservedExistingNamesLower = <String>{};
    for (final slot in slots) {
      if ((slot.status == SlotStatus.onPedal ||
              slot.status == SlotStatus.renamed) &&
          slot.existingDriveFileName != null) {
        final lowerName = slot.existingDriveFileName!.toLowerCase();
        if (rootWavNamesLower.contains(lowerName)) {
          preservedExistingNamesLower.add(lowerName);
        }
      }
    }

    final filesToBackup = <String>[];
    for (final wavName in currentRootWavNames) {
      if (!preservedExistingNamesLower.contains(wavName.toLowerCase())) {
        filesToBackup.add(wavName);
      }
    }

    final slotsToWrite = <SyncPreviewSlotWrite>[];
    final slotsToClear = <SyncPreviewSlotClear>[];
    int unchangedSlotCount = 0;

    for (final slot in slots) {
      if (slot.status == SlotStatus.pendingConvert) {
        final targetName = slot.targetFileName(profile)!;
        slotsToWrite.add(
          SyncPreviewSlotWrite(
            slotNumber: slot.slotNumber,
            targetFileName: targetName,
            targetByteSize: profile.expectedWavByteSize,
            sampleLength: profile.sampleLength,
            kind: SyncWriteKind.convertAndWrite,
            sourceFileName: slot.sourceFilePath != null
                ? IrSlot.extractBaseName(slot.sourceFilePath!)
                : null,
          ),
        );
      } else if (slot.status == SlotStatus.onPedal ||
          slot.status == SlotStatus.renamed) {
        final targetName = slot.targetFileName(profile)!;
        final existingName = slot.existingDriveFileName;
        if (existingName != null && existingName == targetName) {
          unchangedSlotCount++;
        } else {
          slotsToWrite.add(
            SyncPreviewSlotWrite(
              slotNumber: slot.slotNumber,
              targetFileName: targetName,
              targetByteSize:
                  slot.existingFileSizeBytes ?? profile.expectedWavByteSize,
              sampleLength: profile.sampleLength,
              kind: SyncWriteKind.renameOrReorder,
              previousFileName: existingName,
            ),
          );
        }
      } else {
        final existingAtSlot = rootSlotFilesBySlot[slot.slotNumber];
        if (existingAtSlot != null) {
          final willArchive = !preservedExistingNamesLower
              .contains(existingAtSlot.toLowerCase());
          slotsToClear.add(
            SyncPreviewSlotClear(
              slotNumber: slot.slotNumber,
              existingFileName: existingAtSlot,
              isCorrupt: slot.status == SlotStatus.corrupt,
              willArchiveToBackup: willArchive,
            ),
          );
        }
      }
    }

    return SyncPreviewPlan(
      drivePath: normalizedPath,
      driveDisplayLabel: driveDisplayLabel,
      profile: profile,
      slotsToWrite: slotsToWrite,
      slotsToClear: slotsToClear,
      filesToBackup: filesToBackup,
      indexFilesToDelete: indexFilesOnDrive,
      unchangedSlotCount: unchangedSlotCount,
      toneShaping: toneShaping,
    );
  }

  /// Scans top-level entries on [drivePath], mapping `"01 "`..`"11 "` WAVs to
  /// dial slots, flagging 0-byte or corrupt WAVs, and reporting any unprefixed
  /// or out-of-range root `.wav` files as [DriveScanResult.displacedRootWavs].
  Future<DriveScanResult> scanDrive(
    String drivePath, {
    DeviceProfile profile = DeviceProfile.sonicakeSonicIr,
  }) async {
    final normalizedPath = _normalizeDirectoryPath(drivePath);
    if (SafBridge.isSafUri(normalizedPath)) {
      return _scanSafDrive(normalizedPath, profile: profile);
    }

    final dir = Directory(normalizedPath);
    if (!await dir.exists()) {
      _logger.error(
        LogCategory.usb,
        'Scan failed: drive directory does not exist ($normalizedPath).',
      );
      throw FileSystemException(
        'Drive directory does not exist.',
        normalizedPath,
      );
    }

    final slots = List<IrSlot>.generate(
      profile.slotCount,
      (index) => IrSlot.empty(index + 1),
    );
    final displacedRootWavs = <String>[];
    final corruptFiles = <String>[];
    final foundIndexFiles = <String>[];
    final ignoredEntries = <String>[];

    final wavFiles = <File>[];

    await for (final entity
        in dir.list(recursive: false, followLinks: false)) {
      final entryName = IrSlot.extractBaseName(entity.path);
      if (entryName.isEmpty) {
        continue;
      }
      if (isIgnoredSystemEntry(entryName)) {
        ignoredEntries.add(entryName);
        continue;
      }
      if (entity is! File) {
        continue;
      }

      if (isIndexCacheFile(entryName, profile)) {
        foundIndexFiles.add(entryName);
        continue;
      }

      if (entryName.toLowerCase().endsWith('.wav')) {
        wavFiles.add(entity);
      }
    }

    wavFiles.sort((a, b) {
      final aName = IrSlot.extractBaseName(a.path);
      final bName = IrSlot.extractBaseName(b.path);
      final ci = aName.toLowerCase().compareTo(bName.toLowerCase());
      return ci != 0 ? ci : aName.compareTo(bName);
    });

    for (final file in wavFiles) {
      final fileName = IrSlot.extractBaseName(file.path);
      final match = _slotPrefixWavPattern.firstMatch(fileName);
      if (match == null) {
        displacedRootWavs.add(fileName);
        continue;
      }

      final slotNum = int.tryParse(match.group(1)!);
      final rawDisplayName = match.group(2)!.trim();
      if (slotNum == null ||
          slotNum < 1 ||
          slotNum > profile.slotCount ||
          rawDisplayName.isEmpty) {
        displacedRootWavs.add(fileName);
        continue;
      }

      final slotIndex = slotNum - 1;
      if (!slots[slotIndex].isEmpty) {
        // Duplicate file targeting the same dial slot.
        displacedRootWavs.add(fileName);
        continue;
      }

      final cleanName = IrSlot.sanitizeDisplayName(
        rawDisplayName,
        stripLeadingPrefix: false,
        fallback: 'IR_${slotNum.toString().padLeft(2, '0')}',
      );

      try {
        final fileLength = await file.length();
        if (fileLength == 0) {
          corruptFiles.add(fileName);
          slots[slotIndex] = IrSlot(
            slotNumber: slotNum,
            displayName: cleanName,
            existingDriveFileName: fileName,
            status: SlotStatus.corrupt,
            errorMessage: '0-byte file',
            existingFileSizeBytes: 0,
          );
          continue;
        }

        final bytes = await file.readAsBytes();
        _decoder.decode(bytes);
        slots[slotIndex] = IrSlot(
          slotNumber: slotNum,
          displayName: cleanName,
          existingDriveFileName: fileName,
          status: SlotStatus.onPedal,
          existingFileSizeBytes: bytes.length,
        );
      } on FormatException catch (e) {
        corruptFiles.add(fileName);
        slots[slotIndex] = IrSlot(
          slotNumber: slotNum,
          displayName: cleanName,
          existingDriveFileName: fileName,
          status: SlotStatus.corrupt,
          errorMessage: 'Invalid WAV: ${e.message}',
          existingFileSizeBytes: await _safeFileLength(file),
        );
      } on FileSystemException catch (e) {
        corruptFiles.add(fileName);
        slots[slotIndex] = IrSlot(
          slotNumber: slotNum,
          displayName: cleanName,
          existingDriveFileName: fileName,
          status: SlotStatus.corrupt,
          errorMessage: 'Unreadable file: ${e.message}',
        );
      }
    }

    final occupiedCount =
        slots.where((s) => s.status == SlotStatus.onPedal).length;
    _logger.info(
      LogCategory.usb,
      'Scanned "$normalizedPath" (${profile.name}): '
      '$occupiedCount/${profile.slotCount} valid slot(s), '
      '${corruptFiles.length} corrupt, '
      '${displacedRootWavs.length} displaced root WAV(s), '
      '${foundIndexFiles.length} index file(s) '
      '${foundIndexFiles.isNotEmpty ? '(${foundIndexFiles.join(', ')})' : ''}'
      '${ignoredEntries.isNotEmpty ? ', ${ignoredEntries.length} ignored OS entry(ies)' : ''}.',
    );
    if (corruptFiles.isNotEmpty) {
      _logger.warn(
        LogCategory.usb,
        'Corrupt/unreadable WAV(s) on "$normalizedPath": ${corruptFiles.join(', ')}',
      );
    }
    if (displacedRootWavs.isNotEmpty) {
      _logger.warn(
        LogCategory.usb,
        'Displaced/unprefixed root WAV(s) on "$normalizedPath": ${displacedRootWavs.join(', ')}',
      );
    }

    return DriveScanResult(
      drivePath: normalizedPath,
      profile: profile,
      slots: slots,
      displacedRootWavs: displacedRootWavs,
      corruptFiles: corruptFiles,
      foundIndexFiles: foundIndexFiles,
      ignoredEntries: ignoredEntries,
    );
  }

  Future<DriveScanResult> _scanSafDrive(
    String treeUri, {
    required DeviceProfile profile,
  }) async {
    final List<SafDocumentEntry> children;
    try {
      children = await _safBridge.listSafTreeChildren(treeUri);
    } catch (e) {
      _logger.error(
        LogCategory.usb,
        'SAF scan failed on "$treeUri": $e',
      );
      throw FileSystemException(
        'SAF USB drive is disconnected or permission was revoked ($e).',
        treeUri,
      );
    }

    final slots = List<IrSlot>.generate(
      profile.slotCount,
      (index) => IrSlot.empty(index + 1),
    );
    final displacedRootWavs = <String>[];
    final corruptFiles = <String>[];
    final foundIndexFiles = <String>[];
    final ignoredEntries = <String>[];
    final wavEntries = <SafDocumentEntry>[];

    for (final entry in children) {
      final entryName = entry.name;
      if (entryName.isEmpty) {
        continue;
      }
      if (isIgnoredSystemEntry(entryName)) {
        ignoredEntries.add(entryName);
        continue;
      }
      if (entry.isDirectory) {
        continue;
      }
      if (isIndexCacheFile(entryName, profile)) {
        foundIndexFiles.add(entryName);
        continue;
      }
      if (entryName.toLowerCase().endsWith('.wav')) {
        wavEntries.add(entry);
      }
    }

    wavEntries.sort((a, b) {
      final ci = a.name.toLowerCase().compareTo(b.name.toLowerCase());
      return ci != 0 ? ci : a.name.compareTo(b.name);
    });

    for (final entry in wavEntries) {
      final fileName = entry.name;
      final match = _slotPrefixWavPattern.firstMatch(fileName);
      if (match == null) {
        displacedRootWavs.add(fileName);
        continue;
      }

      final slotNum = int.tryParse(match.group(1)!);
      final rawDisplayName = match.group(2)!.trim();
      if (slotNum == null ||
          slotNum < 1 ||
          slotNum > profile.slotCount ||
          rawDisplayName.isEmpty) {
        displacedRootWavs.add(fileName);
        continue;
      }

      final slotIndex = slotNum - 1;
      if (!slots[slotIndex].isEmpty) {
        displacedRootWavs.add(fileName);
        continue;
      }

      final cleanName = IrSlot.sanitizeDisplayName(
        rawDisplayName,
        stripLeadingPrefix: false,
        fallback: 'IR_${slotNum.toString().padLeft(2, '0')}',
      );

      int? readLength;
      try {
        final bytes = await _safBridge.readSafDocumentBytes(
          treeUri,
          entry.documentId,
        );
        readLength = bytes.length;
        if (bytes.isEmpty) {
          corruptFiles.add(fileName);
          slots[slotIndex] = IrSlot(
            slotNumber: slotNum,
            displayName: cleanName,
            existingDriveFileName: fileName,
            status: SlotStatus.corrupt,
            errorMessage: '0-byte file',
            existingFileSizeBytes: 0,
          );
          continue;
        }

        _decoder.decode(bytes);
        slots[slotIndex] = IrSlot(
          slotNumber: slotNum,
          displayName: cleanName,
          existingDriveFileName: fileName,
          status: SlotStatus.onPedal,
          existingFileSizeBytes: bytes.length,
        );
      } on FormatException catch (e) {
        corruptFiles.add(fileName);
        slots[slotIndex] = IrSlot(
          slotNumber: slotNum,
          displayName: cleanName,
          existingDriveFileName: fileName,
          status: SlotStatus.corrupt,
          errorMessage: 'Invalid WAV: ${e.message}',
          existingFileSizeBytes: readLength ?? entry.size,
        );
      } catch (e) {
        corruptFiles.add(fileName);
        slots[slotIndex] = IrSlot(
          slotNumber: slotNum,
          displayName: cleanName,
          existingDriveFileName: fileName,
          status: SlotStatus.corrupt,
          errorMessage: 'Unreadable SAF file: $e',
        );
      }
    }

    final occupiedCount =
        slots.where((s) => s.status == SlotStatus.onPedal).length;
    _logger.info(
      LogCategory.usb,
      'Scanned SAF "$treeUri" (${profile.name}): '
      '$occupiedCount/${profile.slotCount} valid slot(s), '
      '${corruptFiles.length} corrupt, '
      '${displacedRootWavs.length} displaced root WAV(s), '
      '${foundIndexFiles.length} index file(s) '
      '${foundIndexFiles.isNotEmpty ? '(${foundIndexFiles.join(', ')})' : ''}'
      '${ignoredEntries.isNotEmpty ? ', ${ignoredEntries.length} ignored OS entry(ies)' : ''}.',
    );
    if (corruptFiles.isNotEmpty) {
      _logger.warn(
        LogCategory.usb,
        'Corrupt/unreadable SAF WAV(s) on "$treeUri": ${corruptFiles.join(', ')}',
      );
    }
    if (displacedRootWavs.isNotEmpty) {
      _logger.warn(
        LogCategory.usb,
        'Displaced/unprefixed SAF root WAV(s) on "$treeUri": ${displacedRootWavs.join(', ')}',
      );
    }

    return DriveScanResult(
      drivePath: treeUri,
      profile: profile,
      slots: slots,
      displacedRootWavs: displacedRootWavs,
      corruptFiles: corruptFiles,
      foundIndexFiles: foundIndexFiles,
      ignoredEntries: ignoredEntries,
    );
  }

  /// Synchronizes [slots] to [drivePath]:
  /// 1. Pre-converts all `pendingConvert` slots in memory via [IrProcessor].
  /// 2. Moves displaced/replaced/cleared/corrupt root `.wav` files into
  ///    `_baffle_backup/<YYYYMMDD_HHMMSS>/`.
  /// 3. Safely renames reordered/renamed pedal files using 2-phase temp staging.
  /// 4. Writes converted 24-bit 44.1 kHz mono WAVs (`3,116` bytes on SonicIR).
  /// 5. Deletes `FILELIST` (case-insensitive) and verifies every active slot file.
  Future<SyncResult> syncToDrive({
    required String drivePath,
    required List<IrSlot> slots,
    DeviceProfile profile = DeviceProfile.sonicakeSonicIr,
    IrProcessingOptions dspOptions = const IrProcessingOptions(),
    void Function(String message, double progress)? onProgress,
  }) async {
    final normalizedDrivePath = _normalizeDirectoryPath(drivePath);
    if (SafBridge.isSafUri(normalizedDrivePath)) {
      return _syncToSafDrive(
        treeUri: normalizedDrivePath,
        slots: slots,
        profile: profile,
        dspOptions: dspOptions,
        onProgress: onProgress,
      );
    }

    try {
      final driveDir = Directory(normalizedDrivePath);
      if (!await driveDir.exists()) {
        throw FileSystemException(
          'Target drive directory does not exist.',
          normalizedDrivePath,
        );
      }
      if (slots.length != profile.slotCount) {
        throw ArgumentError.value(
          slots.length,
          'slots.length',
          'Expected ${profile.slotCount} slots for ${profile.name}.',
        );
      }

      final effectiveOptions = dspOptions.copyWith(
        targetSampleRate: profile.sampleRate,
        targetLengthSamples: profile.sampleLength,
      );

      final pendingSlots = slots
          .where((s) => s.status == SlotStatus.pendingConvert)
          .toList();
      final activeCount = slots.where((s) => s.isActive).length;
      final toneSummary = !effectiveOptions.toneShaping.isBypassed
          ? ' [tone: ${effectiveOptions.toneShaping.describeActiveSummary()}]'
          : '';
      _logger.info(
        LogCategory.sync,
        'Starting sync to "$normalizedDrivePath" (${profile.name}): '
        '$activeCount active slot(s), ${pendingSlots.length} pending DSP conversion(s)$toneSummary.',
      );

      // Phase 1: Pre-convert all pending source WAVs in memory before touching
      // any files on the pedal USB drive.
      final conversions = await _prepareConversions(
        pendingSlots: pendingSlots,
        profile: profile,
        effectiveOptions: effectiveOptions,
        onProgress: onProgress,
      );

      // Phase 2: Inspect current drive root to identify files to archive vs keep.
      onProgress?.call('Inspecting pedal drive root...', 0.55);

      final currentRootWavs = <File>[];
      final currentRootWavNamesLower = <String>{};
      final indexFilesOnDrive = <File>[];

      await for (final entity
          in driveDir.list(recursive: false, followLinks: false)) {
        final name = IrSlot.extractBaseName(entity.path);
        if (name.isEmpty || isIgnoredSystemEntry(name) || entity is! File) {
          continue;
        }
        if (isIndexCacheFile(name, profile)) {
          indexFilesOnDrive.add(entity);
          continue;
        }
        if (name.toLowerCase().endsWith('.wav')) {
          currentRootWavs.add(entity);
          currentRootWavNamesLower.add(name.toLowerCase());
        }
      }

      final preservedExistingNamesLower = <String>{};
      for (final slot in slots) {
        if ((slot.status == SlotStatus.onPedal ||
                slot.status == SlotStatus.renamed) &&
            slot.existingDriveFileName != null) {
          final lowerName = slot.existingDriveFileName!.toLowerCase();
          if (currentRootWavNamesLower.contains(lowerName)) {
            preservedExistingNamesLower.add(lowerName);
          }
        }
      }

      final filesToBackup = <File>[];
      for (final wavFile in currentRootWavs) {
        final name = IrSlot.extractBaseName(wavFile.path);
        if (!preservedExistingNamesLower.contains(name.toLowerCase())) {
          filesToBackup.add(wavFile);
        }
      }

      // Phase 3: Move displaced/replaced/cleared/corrupt WAVs to _baffle_backup.
      String? backupDirPath;
      final backedUpFiles = <String>[];

      if (filesToBackup.isNotEmpty) {
        onProgress?.call(
          'Archiving ${filesToBackup.length} file(s) to _baffle_backup/...',
          0.65,
        );
        final backupDir =
            await _createUniqueBackupDirectory(normalizedDrivePath);
        backupDirPath = backupDir.path;

        for (final file in filesToBackup) {
          final baseName = IrSlot.extractBaseName(file.path);
          final destPath = _uniqueDestPath(backupDir.path, baseName);
          await _moveFile(file, destPath);
          backedUpFiles.add(baseName);
        }
        _logger.info(
          LogCategory.sync,
          'Archived ${backedUpFiles.length} file(s) to "$backupDirPath": '
          '${backedUpFiles.join(', ')}',
        );
      }

      // Phase 4: Safely rename/reorder preserved pedal files via 2-phase staging.
      onProgress?.call(
          'Arranging dial slots 01..${profile.slotCount}...', 0.75);

      final stagedRenames = <_StagedRename>[];
      final stageTag = _nowProvider().microsecondsSinceEpoch;
      int unchangedCount = 0;
      int renamedCount = 0;

      for (final slot in slots) {
        if (slot.status != SlotStatus.onPedal &&
            slot.status != SlotStatus.renamed) {
          continue;
        }

        final existingName = slot.existingDriveFileName;
        final targetName = slot.targetFileName(profile)!;
        if (existingName == null ||
            !File(_joinPath(normalizedDrivePath, existingName)).existsSync()) {
          throw FileSystemException(
            'Expected pedal file "$existingName" missing during sync.',
            normalizedDrivePath,
          );
        }

        if (existingName == targetName) {
          unchangedCount++;
          continue;
        }

        final srcFile = File(_joinPath(normalizedDrivePath, existingName));
        final stagedPath = _joinPath(
          normalizedDrivePath,
          '_baffle_stage_${slot.formattedSlotNumber}_$stageTag.tmp',
        );
        await _moveFile(srcFile, stagedPath);
        stagedRenames.add(
          _StagedRename(
            slotNumber: slot.slotNumber,
            stagedFilePath: stagedPath,
            targetFileName: targetName,
          ),
        );
      }

      for (final staged in stagedRenames) {
        final finalPath = _joinPath(normalizedDrivePath, staged.targetFileName);
        await _moveFile(File(staged.stagedFilePath), finalPath);
        renamedCount++;
      }
      if (renamedCount > 0) {
        _logger.info(
          LogCategory.sync,
          'Renamed/reordered $renamedCount pedal slot file(s) via 2-phase staging.',
        );
      }

      // Phase 5: Write converted WAV files for pendingConvert slots.
      onProgress?.call('Writing converted IR files to pedal...', 0.85);
      int convertedCount = 0;
      for (final slot in slots) {
        final prepared = conversions[slot.slotNumber];
        if (prepared == null) {
          continue;
        }
        final outPath = _joinPath(normalizedDrivePath, prepared.targetFileName);
        final outFile = File(outPath);
        await outFile.writeAsBytes(prepared.wavBytes, flush: true);
        convertedCount++;
      }

      // Phase 6: Delete FILELIST (or profile index files) so SonicIR re-indexes.
      onProgress?.call('Clearing pedal index cache...', 0.92);
      final deletedIndexFiles = <String>[];
      for (final indexFile in indexFilesOnDrive) {
        if (await indexFile.exists()) {
          final name = IrSlot.extractBaseName(indexFile.path);
          await indexFile.delete();
          deletedIndexFiles.add(name);
        }
      }
      if (deletedIndexFiles.isNotEmpty) {
        _logger.info(
          LogCategory.sync,
          'Deleted pedal index file(s) for re-indexing: ${deletedIndexFiles.join(', ')}',
        );
      }

      // Phase 7: Verify all active slot files exist and check exact byte size.
      onProgress?.call('Verifying written WAV files...', 0.97);
      final verifiedSlots = <SyncedSlotVerification>[];
      final warnings = <String>[];

      for (final slot in slots) {
        if (!slot.isActive) {
          continue;
        }
        final targetName = slot.targetFileName(profile)!;
        final targetFile = File(_joinPath(normalizedDrivePath, targetName));
        if (!await targetFile.exists()) {
          throw StateError(
            'Verification failed: expected slot file "$targetName" does not exist after sync.',
          );
        }

        final byteSize = await targetFile.length();
        final wasConverted = conversions.containsKey(slot.slotNumber);
        final wasRenamed =
            !wasConverted && slot.existingDriveFileName != targetName;
        final matchesSpec = byteSize == profile.expectedWavByteSize;

        if (wasConverted && !matchesSpec) {
          throw StateError(
            'Verification failed: converted file "$targetName" is $byteSize bytes '
            '(expected ${profile.expectedWavByteSize} bytes).',
          );
        }

        if (!matchesSpec) {
          final warning = 'Existing pedal file "$targetName" is $byteSize bytes '
              '(expected ${profile.expectedWavByteSize} bytes).';
          warnings.add(warning);
          _logger.warn(LogCategory.sync, warning);
        }

        verifiedSlots.add(
          SyncedSlotVerification(
            slotNumber: slot.slotNumber,
            fileName: targetName,
            byteSize: byteSize,
            wasConverted: wasConverted,
            wasRenamed: wasRenamed,
            sizeMatchesSpec: matchesSpec,
          ),
        );
      }

      onProgress?.call('Sync complete.', 1.0);
      _logger.info(
        LogCategory.sync,
        'Sync complete on "$normalizedDrivePath": '
        '${verifiedSlots.length} slot(s) verified '
        '($convertedCount converted, $renamedCount renamed, $unchangedCount unchanged), '
        '${backedUpFiles.length} backed up, '
        '${deletedIndexFiles.isNotEmpty ? 'deleted ${deletedIndexFiles.join(', ')}' : 'no FILELIST present'}.',
      );

      return SyncResult(
        drivePath: normalizedDrivePath,
        syncedSlotCount: verifiedSlots.length,
        convertedCount: convertedCount,
        renamedCount: renamedCount,
        unchangedCount: unchangedCount,
        backedUpFileCount: backedUpFiles.length,
        backedUpFiles: backedUpFiles,
        backupDirectoryPath: backupDirPath,
        indexFileDeleted: deletedIndexFiles.isNotEmpty,
        deletedIndexFiles: deletedIndexFiles,
        verifiedSlots: verifiedSlots,
        warnings: warnings,
      );
    } catch (e) {
      _logger.error(
        LogCategory.sync,
        'Sync failed on "$normalizedDrivePath": $e',
      );
      rethrow;
    }
  }

  Future<Map<int, _PreparedConversion>> _prepareConversions({
    required List<IrSlot> pendingSlots,
    required DeviceProfile profile,
    required IrProcessingOptions effectiveOptions,
    void Function(String message, double progress)? onProgress,
  }) async {
    final conversions = <int, _PreparedConversion>{};

    for (int i = 0; i < pendingSlots.length; i++) {
      final slot = pendingSlots[i];
      final sourcePath = slot.sourceFilePath;
      if (sourcePath == null || sourcePath.isEmpty) {
        throw StateError(
          'Slot ${slot.formattedSlotNumber} is pending conversion but has no source path.',
        );
      }

      onProgress?.call(
        'Converting slot ${slot.formattedSlotNumber}: ${slot.displayName}...',
        pendingSlots.isEmpty ? 0.2 : 0.05 + 0.45 * (i / pendingSlots.length),
      );

      final sourceFile = File(sourcePath);
      if (!await sourceFile.exists()) {
        throw FileSystemException(
          'Source WAV file not found for slot ${slot.formattedSlotNumber}.',
          sourcePath,
        );
      }

      final rawBytes = await sourceFile.readAsBytes();
      final result = _processor.process(
        rawBytes,
        options: effectiveOptions,
        sourceLabel:
            'Slot ${slot.formattedSlotNumber} (${IrSlot.extractBaseName(sourcePath)})',
      );
      if (result.wavBytes.length != profile.expectedWavByteSize) {
        throw StateError(
          'Converted WAV for slot ${slot.formattedSlotNumber} produced '
          '${result.wavBytes.length} bytes (expected ${profile.expectedWavByteSize}).',
        );
      }

      final targetName = slot.targetFileName(profile)!;
      conversions[slot.slotNumber] = _PreparedConversion(
        slot: slot,
        targetFileName: targetName,
        wavBytes: result.wavBytes,
      );
    }

    return conversions;
  }

  Future<SyncResult> _syncToSafDrive({
    required String treeUri,
    required List<IrSlot> slots,
    required DeviceProfile profile,
    required IrProcessingOptions dspOptions,
    void Function(String message, double progress)? onProgress,
  }) async {
    try {
      if (slots.length != profile.slotCount) {
        throw ArgumentError.value(
          slots.length,
          'slots.length',
          'Expected ${profile.slotCount} slots for ${profile.name}.',
        );
      }

      // Verify SAF tree is reachable before doing any conversion/sync work.
      final List<SafDocumentEntry> rootEntries;
      try {
        rootEntries = await _safBridge.listSafTreeChildren(treeUri);
      } catch (e) {
        throw FileSystemException(
          'SAF USB drive is disconnected or permission was revoked ($e).',
          treeUri,
        );
      }

      final effectiveOptions = dspOptions.copyWith(
        targetSampleRate: profile.sampleRate,
        targetLengthSamples: profile.sampleLength,
      );

      final pendingSlots = slots
          .where((s) => s.status == SlotStatus.pendingConvert)
          .toList();
      final activeCount = slots.where((s) => s.isActive).length;
      final toneSummary = !effectiveOptions.toneShaping.isBypassed
          ? ' [tone: ${effectiveOptions.toneShaping.describeActiveSummary()}]'
          : '';
      _logger.info(
        LogCategory.sync,
        'Starting SAF sync to "$treeUri" (${profile.name}): '
        '$activeCount active slot(s), ${pendingSlots.length} pending DSP conversion(s)$toneSummary.',
      );

      // Phase 1: Pre-convert all pending source WAVs in memory before touching
      // any documents on the SAF USB volume.
      final conversions = await _prepareConversions(
        pendingSlots: pendingSlots,
        profile: profile,
        effectiveOptions: effectiveOptions,
        onProgress: onProgress,
      );

      // Phase 2: Inspect current SAF drive root to identify files to archive vs keep.
      onProgress?.call('Inspecting SAF pedal drive root...', 0.55);

      final currentRootWavs = <SafDocumentEntry>[];
      final rootWavByLowerName = <String, SafDocumentEntry>{};
      final indexFilesOnDrive = <SafDocumentEntry>[];

      for (final entry in rootEntries) {
        final name = entry.name;
        if (name.isEmpty || isIgnoredSystemEntry(name) || entry.isDirectory) {
          continue;
        }
        if (isIndexCacheFile(name, profile)) {
          indexFilesOnDrive.add(entry);
          continue;
        }
        if (name.toLowerCase().endsWith('.wav')) {
          currentRootWavs.add(entry);
          rootWavByLowerName.putIfAbsent(name.toLowerCase(), () => entry);
        }
      }

      final preservedExistingNamesLower = <String>{};
      for (final slot in slots) {
        if ((slot.status == SlotStatus.onPedal ||
                slot.status == SlotStatus.renamed) &&
            slot.existingDriveFileName != null) {
          final lowerName = slot.existingDriveFileName!.toLowerCase();
          if (rootWavByLowerName.containsKey(lowerName)) {
            preservedExistingNamesLower.add(lowerName);
          }
        }
      }

      final filesToBackup = <SafDocumentEntry>[];
      for (final wavEntry in currentRootWavs) {
        if (!preservedExistingNamesLower.contains(wavEntry.name.toLowerCase())) {
          filesToBackup.add(wavEntry);
        }
      }

      // Phase 3: Archive displaced/replaced/cleared/corrupt WAVs to `_baffle_backup/`.
      String? backupDirPath;
      final backedUpFiles = <String>[];

      if (filesToBackup.isNotEmpty) {
        onProgress?.call(
          'Archiving ${filesToBackup.length} file(s) to _baffle_backup/...',
          0.65,
        );
        final timestamp = _formatBackupTimestamp(_nowProvider());
        backupDirPath = '_baffle_backup/';

        for (final entry in filesToBackup) {
          final backupName = '${timestamp}_${entry.name}';
          await _safBridge.archiveSafDocumentToBackup(
            treeUri,
            documentId: entry.documentId,
            backupFileName: backupName,
          );
          backedUpFiles.add(entry.name);
        }
        _logger.info(
          LogCategory.sync,
          'Archived ${backedUpFiles.length} SAF file(s) to "_baffle_backup/": '
          '${backedUpFiles.join(', ')}',
        );
      }

      // Phase 4: Safely rename/reorder preserved pedal files without collisions
      // by reading payloads into memory, removing old source docs, and writing
      // them under their new slot filenames.
      onProgress?.call(
        'Arranging dial slots 01..${profile.slotCount}...',
        0.75,
      );

      final stagedRenames = <_StagedSafRename>[];
      int unchangedCount = 0;
      int renamedCount = 0;

      for (final slot in slots) {
        if (slot.status != SlotStatus.onPedal &&
            slot.status != SlotStatus.renamed) {
          continue;
        }

        final existingName = slot.existingDriveFileName;
        final targetName = slot.targetFileName(profile)!;
        final existingEntry = existingName == null
            ? null
            : rootWavByLowerName[existingName.toLowerCase()];
        if (existingName == null || existingEntry == null) {
          throw FileSystemException(
            'Expected pedal SAF file "$existingName" missing during sync.',
            treeUri,
          );
        }

        if (existingEntry.name == targetName) {
          unchangedCount++;
          continue;
        }

        final existingBytes = await _safBridge.readSafDocumentBytes(
          treeUri,
          existingEntry.documentId,
        );
        stagedRenames.add(
          _StagedSafRename(
            slotNumber: slot.slotNumber,
            sourceDocumentId: existingEntry.documentId,
            sourceFileName: existingEntry.name,
            targetFileName: targetName,
            bytes: existingBytes,
          ),
        );
      }

      for (final staged in stagedRenames) {
        await _safBridge.deleteSafDocument(treeUri, staged.sourceDocumentId);
      }
      for (final staged in stagedRenames) {
        await _safBridge.writeSafDocumentBytes(
          treeUri,
          fileName: staged.targetFileName,
          mimeType: 'audio/wav',
          bytes: staged.bytes,
        );
        renamedCount++;
      }
      if (renamedCount > 0) {
        _logger.info(
          LogCategory.sync,
          'Renamed/reordered $renamedCount SAF pedal slot file(s).',
        );
      }

      // Phase 5: Write converted WAV files for pendingConvert slots.
      onProgress?.call('Writing converted IR files to SAF pedal...', 0.85);
      int convertedCount = 0;
      for (final slot in slots) {
        final prepared = conversions[slot.slotNumber];
        if (prepared == null) {
          continue;
        }
        await _safBridge.writeSafDocumentBytes(
          treeUri,
          fileName: prepared.targetFileName,
          mimeType: 'audio/wav',
          bytes: prepared.wavBytes,
        );
        convertedCount++;
      }

      // Phase 6: Delete FILELIST / FILELIST.* index cache files over SAF.
      onProgress?.call('Clearing pedal index cache...', 0.92);
      final deletedIndexFiles = <String>[];
      for (final indexEntry in indexFilesOnDrive) {
        final deleted = await _safBridge.deleteSafDocument(
          treeUri,
          indexEntry.documentId,
        );
        if (deleted) {
          deletedIndexFiles.add(indexEntry.name);
        } else {
          _logger.warn(
            LogCategory.sync,
            'SAF delete returned false for index file "${indexEntry.name}".',
          );
        }
      }
      if (deletedIndexFiles.isNotEmpty) {
        _logger.info(
          LogCategory.sync,
          'Deleted SAF pedal index file(s) for re-indexing: '
          '${deletedIndexFiles.join(', ')}',
        );
      }

      // Phase 7: Verify all active slot files exist and check exact byte size.
      onProgress?.call('Verifying written SAF WAV files...', 0.97);
      final updatedChildren = await _safBridge.listSafTreeChildren(treeUri);
      final childByExactName = <String, SafDocumentEntry>{};
      final childByLowerName = <String, SafDocumentEntry>{};
      for (final entry in updatedChildren) {
        if (!entry.isDirectory) {
          childByExactName[entry.name] = entry;
          childByLowerName.putIfAbsent(entry.name.toLowerCase(), () => entry);
        }
      }

      final verifiedSlots = <SyncedSlotVerification>[];
      final warnings = <String>[];

      for (final slot in slots) {
        if (!slot.isActive) {
          continue;
        }
        final targetName = slot.targetFileName(profile)!;
        final matchedEntry = childByExactName[targetName] ??
            childByLowerName[targetName.toLowerCase()];
        if (matchedEntry == null) {
          throw StateError(
            'Verification failed: expected SAF slot file "$targetName" does not exist after sync.',
          );
        }

        int byteSize = matchedEntry.size;
        if (byteSize <= 0) {
          final verifyBytes = await _safBridge.readSafDocumentBytes(
            treeUri,
            matchedEntry.documentId,
          );
          byteSize = verifyBytes.length;
        }

        final wasConverted = conversions.containsKey(slot.slotNumber);
        final wasRenamed =
            !wasConverted && slot.existingDriveFileName != targetName;
        final matchesSpec = byteSize == profile.expectedWavByteSize;

        if (wasConverted && !matchesSpec) {
          throw StateError(
            'Verification failed: converted SAF file "$targetName" is $byteSize bytes '
            '(expected ${profile.expectedWavByteSize} bytes).',
          );
        }

        if (!matchesSpec) {
          final warning =
              'Existing SAF pedal file "$targetName" is $byteSize bytes '
              '(expected ${profile.expectedWavByteSize} bytes).';
          warnings.add(warning);
          _logger.warn(LogCategory.sync, warning);
        }

        verifiedSlots.add(
          SyncedSlotVerification(
            slotNumber: slot.slotNumber,
            fileName: targetName,
            byteSize: byteSize,
            wasConverted: wasConverted,
            wasRenamed: wasRenamed,
            sizeMatchesSpec: matchesSpec,
          ),
        );
      }

      onProgress?.call('Sync complete.', 1.0);
      _logger.info(
        LogCategory.sync,
        'SAF sync complete on "$treeUri": '
        '${verifiedSlots.length} slot(s) verified '
        '($convertedCount converted, $renamedCount renamed, $unchangedCount unchanged), '
        '${backedUpFiles.length} backed up, '
        '${deletedIndexFiles.isNotEmpty ? 'deleted ${deletedIndexFiles.join(', ')}' : 'no FILELIST present'}.',
      );

      return SyncResult(
        drivePath: treeUri,
        syncedSlotCount: verifiedSlots.length,
        convertedCount: convertedCount,
        renamedCount: renamedCount,
        unchangedCount: unchangedCount,
        backedUpFileCount: backedUpFiles.length,
        backedUpFiles: backedUpFiles,
        backupDirectoryPath: backupDirPath,
        indexFileDeleted: deletedIndexFiles.isNotEmpty,
        deletedIndexFiles: deletedIndexFiles,
        verifiedSlots: verifiedSlots,
        warnings: warnings,
      );
    } catch (e) {
      _logger.error(
        LogCategory.sync,
        'SAF sync failed on "$treeUri": $e',
      );
      rethrow;
    }
  }

  Future<bool> _probeSafLooksLikeSonicIr(String treeUri) async {
    try {
      final children = await _safBridge.listSafTreeChildren(treeUri);
      for (final entry in children) {
        if (entry.isDirectory) {
          continue;
        }
        if (isIndexCacheFile(entry.name, DeviceProfile.sonicakeSonicIr)) {
          return true;
        }
        final match = _slotPrefixWavPattern.firstMatch(entry.name);
        if (match != null) {
          final slotNum = int.tryParse(match.group(1)!);
          final display = match.group(2)!.trim();
          if (slotNum != null &&
              slotNum >= 1 &&
              slotNum <= DeviceProfile.sonicakeSonicIr.slotCount &&
              display.isNotEmpty) {
            return true;
          }
        }
      }
    } catch (e) {
      _logger.warn(
        LogCategory.usb,
        'Failed to probe SAF volume "$treeUri": $e',
      );
      return false;
    }
    return false;
  }

  Future<bool> _probeLooksLikeSonicIr(String dirPath) async {
    try {
      final dir = Directory(dirPath);
      await for (final entity
          in dir.list(recursive: false, followLinks: false)) {
        final name = IrSlot.extractBaseName(entity.path);
        if (entity is File) {
          if (isIndexCacheFile(name, DeviceProfile.sonicakeSonicIr)) {
            return true;
          }
          final match = _slotPrefixWavPattern.firstMatch(name);
          if (match != null) {
            final slotNum = int.tryParse(match.group(1)!);
            final display = match.group(2)!.trim();
            if (slotNum != null &&
                slotNum >= 1 &&
                slotNum <= DeviceProfile.sonicakeSonicIr.slotCount &&
                display.isNotEmpty) {
              return true;
            }
          }
        }
      }
    } on FileSystemException {
      return false;
    }
    return false;
  }

  static String _formatBackupTimestamp(DateTime now) {
    return '${now.year.toString().padLeft(4, '0')}'
        '${now.month.toString().padLeft(2, '0')}'
        '${now.day.toString().padLeft(2, '0')}_'
        '${now.hour.toString().padLeft(2, '0')}'
        '${now.minute.toString().padLeft(2, '0')}'
        '${now.second.toString().padLeft(2, '0')}';
  }

  Future<Directory> _createUniqueBackupDirectory(String drivePath) async {
    final backupRoot = Directory(_joinPath(drivePath, '_baffle_backup'));
    if (!await backupRoot.exists()) {
      await backupRoot.create(recursive: true);
    }

    final timestamp = _formatBackupTimestamp(_nowProvider());

    var candidate = Directory(_joinPath(backupRoot.path, timestamp));
    int suffix = 1;
    while (await candidate.exists()) {
      candidate = Directory(_joinPath(backupRoot.path, '${timestamp}_$suffix'));
      suffix++;
    }
    await candidate.create(recursive: true);
    return candidate;
  }

  String _uniqueDestPath(String dirPath, String fileName) {
    var candidate = _joinPath(dirPath, fileName);
    if (!File(candidate).existsSync()) {
      return candidate;
    }
    final dotIdx = fileName.lastIndexOf('.');
    final stem = dotIdx > 0 ? fileName.substring(0, dotIdx) : fileName;
    final ext = dotIdx > 0 ? fileName.substring(dotIdx) : '';
    int counter = 1;
    while (File(candidate).existsSync()) {
      candidate = _joinPath(dirPath, '${stem}_$counter$ext');
      counter++;
    }
    return candidate;
  }

  Future<void> _moveFile(File source, String destinationPath) async {
    try {
      await source.rename(destinationPath);
    } on FileSystemException {
      await source.copy(destinationPath);
      await source.delete();
    }
  }

  Future<int?> _safeFileLength(File file) async {
    try {
      return await file.length();
    } on FileSystemException {
      return null;
    }
  }

  static String _formatDriveLabel(String path) {
    if (Platform.isWindows &&
        path.length <= 3 &&
        path.endsWith(':\\')) {
      return 'Drive ${path.substring(0, 2)}';
    }
    final base = IrSlot.extractBaseName(path);
    return base.isNotEmpty ? '$base ($path)' : path;
  }

  static String _normalizeDirectoryPath(String path) {
    var trimmed = path.trim();
    if (SafBridge.isSafUri(trimmed)) {
      return trimmed;
    }
    if (trimmed.length > 1 &&
        (trimmed.endsWith('/') || trimmed.endsWith('\\'))) {
      // Preserve Windows drive root like "D:\".
      if (!(trimmed.length == 3 &&
          trimmed[1] == ':' &&
          (trimmed[2] == '\\' || trimmed[2] == '/'))) {
        trimmed = trimmed.substring(0, trimmed.length - 1);
      }
    }
    return trimmed;
  }

  /// Discovers backup sets stored inside `_baffle_backup/` on [drivePath],
  /// supporting both desktop timestamped subdirectories
  /// (`_baffle_backup/<YYYYMMDD_HHMMSS>/`) and Android SAF / legacy flat files
  /// (`_baffle_backup/<YYYYMMDD_HHMMSS>_<filename>.wav`).
  ///
  /// Returns an empty list gracefully if `_baffle_backup/` does not exist or
  /// contains no WAV files. Results are ordered newest first.
  Future<List<SonicIrBackupSet>> listBackups({
    required String drivePath,
    DeviceProfile profile = DeviceProfile.sonicakeSonicIr,
  }) async {
    final normalizedPath = _normalizeDirectoryPath(drivePath);
    if (SafBridge.isSafUri(normalizedPath)) {
      return _listSafBackups(normalizedPath, profile: profile);
    }

    final driveDir = Directory(normalizedPath);
    if (!await driveDir.exists()) {
      throw FileSystemException(
        'Drive directory does not exist.',
        normalizedPath,
      );
    }

    final backupRoot = Directory(_joinPath(normalizedPath, '_baffle_backup'));
    if (!await backupRoot.exists()) {
      return const <SonicIrBackupSet>[];
    }

    final sets = <SonicIrBackupSet>[];
    final flatGrouped = <String, List<SonicIrBackupFile>>{};

    await for (final entity
        in backupRoot.list(recursive: false, followLinks: false)) {
      final entryName = IrSlot.extractBaseName(entity.path);
      if (entryName.isEmpty || entryName.startsWith('.')) {
        continue;
      }

      if (entity is Directory) {
        final files = <SonicIrBackupFile>[];
        await for (final child
            in entity.list(recursive: false, followLinks: false)) {
          if (child is! File) continue;
          final childName = IrSlot.extractBaseName(child.path);
          if (childName.isEmpty ||
              childName.startsWith('.') ||
              !childName.toLowerCase().endsWith('.wav')) {
            continue;
          }
          final length = await _safeFileLength(child) ?? 0;
          files.add(
            SonicIrBackupFile(
              originalFileName: childName,
              storedName: childName,
              byteSize: length,
              slotNumber: _parseSlotNumberFromFileName(childName, profile),
              sourcePath: child.path,
            ),
          );
        }
        if (files.isEmpty) {
          continue;
        }
        _sortBackupFiles(files);
        final parsed = _parseBackupDirId(entryName);
        sets.add(
          SonicIrBackupSet(
            id: entryName,
            timestamp: parsed.timestamp,
            displayLabel: parsed.label,
            locationLabel: '_baffle_backup/$entryName/',
            files: List<SonicIrBackupFile>.unmodifiable(files),
            isFlat: false,
          ),
        );
      } else if (entity is File && entryName.toLowerCase().endsWith('.wav')) {
        final length = await _safeFileLength(entity) ?? 0;
        final flatMatch = _flatBackupFilePattern.firstMatch(entryName);
        final groupId = flatMatch != null ? flatMatch.group(1)! : 'ungrouped';
        final originalName = flatMatch != null ? flatMatch.group(2)! : entryName;
        flatGrouped.putIfAbsent(groupId, () => <SonicIrBackupFile>[]).add(
              SonicIrBackupFile(
                originalFileName: originalName,
                storedName: entryName,
                byteSize: length,
                slotNumber: _parseSlotNumberFromFileName(originalName, profile),
                sourcePath: entity.path,
              ),
            );
      }
    }

    for (final entry in flatGrouped.entries) {
      final files = entry.value;
      _sortBackupFiles(files);
      if (entry.key == 'ungrouped') {
        sets.add(
          SonicIrBackupSet(
            id: 'ungrouped',
            timestamp: null,
            displayLabel: 'Legacy / Ungrouped',
            locationLabel: '_baffle_backup/',
            files: List<SonicIrBackupFile>.unmodifiable(files),
            isFlat: true,
          ),
        );
      } else {
        final parsed = _parseBackupDirId(entry.key);
        sets.add(
          SonicIrBackupSet(
            id: entry.key,
            timestamp: parsed.timestamp,
            displayLabel: parsed.label,
            locationLabel: '_baffle_backup/',
            files: List<SonicIrBackupFile>.unmodifiable(files),
            isFlat: true,
          ),
        );
      }
    }

    _sortBackupSetsNewestFirst(sets);
    return List<SonicIrBackupSet>.unmodifiable(sets);
  }

  Future<List<SonicIrBackupSet>> _listSafBackups(
    String treeUri, {
    required DeviceProfile profile,
  }) async {
    final List<SafDocumentEntry> rootEntries;
    try {
      rootEntries = await _safBridge.listSafTreeChildren(treeUri);
    } catch (e) {
      throw FileSystemException(
        'SAF USB drive is disconnected or permission was revoked ($e).',
        treeUri,
      );
    }

    SafDocumentEntry? backupDir;
    for (final entry in rootEntries) {
      if (entry.isDirectory && entry.name.toLowerCase() == '_baffle_backup') {
        backupDir = entry;
        break;
      }
    }
    if (backupDir == null) {
      return const <SonicIrBackupSet>[];
    }

    final backupChildren = await _safBridge.listSafDirectoryChildren(
      treeUri,
      backupDir.documentId,
    );

    final sets = <SonicIrBackupSet>[];
    final flatGrouped = <String, List<SonicIrBackupFile>>{};

    for (final entry in backupChildren) {
      if (entry.name.isEmpty || entry.name.startsWith('.')) {
        continue;
      }
      if (entry.isDirectory) {
        final subEntries = await _safBridge.listSafDirectoryChildren(
          treeUri,
          entry.documentId,
        );
        final files = <SonicIrBackupFile>[];
        for (final sub in subEntries) {
          if (sub.isDirectory ||
              sub.name.isEmpty ||
              sub.name.startsWith('.') ||
              !sub.name.toLowerCase().endsWith('.wav')) {
            continue;
          }
          files.add(
            SonicIrBackupFile(
              originalFileName: sub.name,
              storedName: sub.name,
              byteSize: sub.size,
              slotNumber: _parseSlotNumberFromFileName(sub.name, profile),
              safDocumentId: sub.documentId,
            ),
          );
        }
        if (files.isEmpty) continue;
        _sortBackupFiles(files);
        final parsed = _parseBackupDirId(entry.name);
        sets.add(
          SonicIrBackupSet(
            id: entry.name,
            timestamp: parsed.timestamp,
            displayLabel: parsed.label,
            locationLabel: '_baffle_backup/${entry.name}/',
            files: List<SonicIrBackupFile>.unmodifiable(files),
            isFlat: false,
          ),
        );
      } else if (entry.name.toLowerCase().endsWith('.wav')) {
        final flatMatch = _flatBackupFilePattern.firstMatch(entry.name);
        final groupId = flatMatch != null ? flatMatch.group(1)! : 'ungrouped';
        final originalName = flatMatch != null ? flatMatch.group(2)! : entry.name;
        flatGrouped.putIfAbsent(groupId, () => <SonicIrBackupFile>[]).add(
              SonicIrBackupFile(
                originalFileName: originalName,
                storedName: entry.name,
                byteSize: entry.size,
                slotNumber: _parseSlotNumberFromFileName(originalName, profile),
                safDocumentId: entry.documentId,
              ),
            );
      }
    }

    for (final entry in flatGrouped.entries) {
      final files = entry.value;
      _sortBackupFiles(files);
      if (entry.key == 'ungrouped') {
        sets.add(
          SonicIrBackupSet(
            id: 'ungrouped',
            timestamp: null,
            displayLabel: 'Legacy / Ungrouped',
            locationLabel: '_baffle_backup/',
            files: List<SonicIrBackupFile>.unmodifiable(files),
            isFlat: true,
          ),
        );
      } else {
        final parsed = _parseBackupDirId(entry.key);
        sets.add(
          SonicIrBackupSet(
            id: entry.key,
            timestamp: parsed.timestamp,
            displayLabel: parsed.label,
            locationLabel: '_baffle_backup/',
            files: List<SonicIrBackupFile>.unmodifiable(files),
            isFlat: true,
          ),
        );
      }
    }

    _sortBackupSetsNewestFirst(sets);
    return List<SonicIrBackupSet>.unmodifiable(sets);
  }

  /// Builds a dry-run [SonicIrRestorePreview] without modifying any files on
  /// the drive or inside `_baffle_backup/`.
  Future<SonicIrRestorePreview> previewRestore({
    required String drivePath,
    required SonicIrBackupSet backupSet,
    int? singleSlotNumber,
    DeviceProfile profile = DeviceProfile.sonicakeSonicIr,
    String? driveDisplayLabel,
  }) async {
    final normalizedPath = _normalizeDirectoryPath(drivePath);
    final filesToRestore = singleSlotNumber == null
        ? List<SonicIrBackupFile>.from(backupSet.files)
        : backupSet.files
            .where((f) => f.slotNumber == singleSlotNumber)
            .toList();

    if (filesToRestore.isEmpty) {
      throw ArgumentError(
        singleSlotNumber != null
            ? 'Backup "${backupSet.displayLabel}" contains no file for slot '
                '${singleSlotNumber.toString().padLeft(2, '0')}.'
            : 'Backup "${backupSet.displayLabel}" contains no WAV files to restore.',
      );
    }

    final rootWavNames = <String>[];
    final indexFiles = <String>[];
    if (SafBridge.isSafUri(normalizedPath)) {
      final List<SafDocumentEntry> entries;
      try {
        entries = await _safBridge.listSafTreeChildren(normalizedPath);
      } catch (e) {
        throw FileSystemException(
          'SAF USB drive is disconnected or permission was revoked ($e).',
          normalizedPath,
        );
      }
      for (final entry in entries) {
        if (entry.isDirectory ||
            entry.name.isEmpty ||
            isIgnoredSystemEntry(entry.name)) {
          continue;
        }
        if (isIndexCacheFile(entry.name, profile)) {
          indexFiles.add(entry.name);
        } else if (entry.name.toLowerCase().endsWith('.wav')) {
          rootWavNames.add(entry.name);
        }
      }
    } else {
      final dir = Directory(normalizedPath);
      if (!await dir.exists()) {
        throw FileSystemException(
          'Drive directory does not exist.',
          normalizedPath,
        );
      }
      await for (final entity
          in dir.list(recursive: false, followLinks: false)) {
        if (entity is! File) continue;
        final name = IrSlot.extractBaseName(entity.path);
        if (name.isEmpty || isIgnoredSystemEntry(name)) continue;
        if (isIndexCacheFile(name, profile)) {
          indexFiles.add(name);
        } else if (name.toLowerCase().endsWith('.wav')) {
          rootWavNames.add(name);
        }
      }
    }

    final targetSlots = filesToRestore
        .map((f) => f.slotNumber)
        .whereType<int>()
        .toSet();
    final targetNamesLower = filesToRestore
        .map((f) => f.originalFileName.toLowerCase())
        .toSet();

    final conflicting = <String>[];
    for (final wavName in rootWavNames) {
      final slotNum = _parseSlotNumberFromFileName(wavName, profile);
      final nameMatches = targetNamesLower.contains(wavName.toLowerCase());
      final slotMatches = slotNum != null && targetSlots.contains(slotNum);
      if (nameMatches || slotMatches) {
        conflicting.add(wavName);
      }
    }

    conflicting.sort((a, b) {
      final ci = a.toLowerCase().compareTo(b.toLowerCase());
      return ci != 0 ? ci : a.compareTo(b);
    });
    indexFiles.sort((a, b) {
      final ci = a.toLowerCase().compareTo(b.toLowerCase());
      return ci != 0 ? ci : a.compareTo(b);
    });

    return SonicIrRestorePreview(
      drivePath: normalizedPath,
      driveDisplayLabel: driveDisplayLabel,
      profile: profile,
      backupSet: backupSet,
      filesToRestore: List<SonicIrBackupFile>.unmodifiable(filesToRestore),
      singleSlotNumber: singleSlotNumber,
      overwrittenOrRemovedRootFiles: List<String>.unmodifiable(conflicting),
      indexFilesToDelete: List<String>.unmodifiable(indexFiles),
    );
  }

  /// Restores WAV files from `_baffle_backup/` verbatim (byte-for-byte — NO DSP,
  /// resampling, or normalization) without modifying, deleting, or recursively
  /// copying into `_baffle_backup/`, then deletes `FILELIST` cache files so the
  /// SonicIR rebuilds its index on reboot.
  Future<SonicIrRestoreResult> restoreFromBackup({
    required String drivePath,
    required SonicIrBackupSet backupSet,
    int? singleSlotNumber,
    DeviceProfile profile = DeviceProfile.sonicakeSonicIr,
    void Function(String message, double progress)? onProgress,
  }) async {
    final preview = await previewRestore(
      drivePath: drivePath,
      backupSet: backupSet,
      singleSlotNumber: singleSlotNumber,
      profile: profile,
    );
    final normalizedPath = preview.drivePath;
    final isSaf = SafBridge.isSafUri(normalizedPath);

    try {
      // Phase 1: Read all backup WAV bytes verbatim into memory BEFORE touching
      // any root files on the drive.
      onProgress?.call('Reading backup WAV files...', 0.15);
      final payloads = <String, Uint8List>{};
      final restoredByteSizes = <String, int>{};
      for (final file in preview.filesToRestore) {
        final Uint8List rawBytes;
        if (isSaf) {
          final docId = file.safDocumentId;
          if (docId == null || docId.isEmpty) {
            throw StateError(
              'Missing SAF document ID for backup file "${file.storedName}".',
            );
          }
          rawBytes = await _safBridge.readSafDocumentBytes(normalizedPath, docId);
        } else {
          final srcPath = file.sourcePath;
          if (srcPath == null || srcPath.isEmpty) {
            throw StateError(
              'Missing file path for backup file "${file.storedName}".',
            );
          }
          final srcFile = File(srcPath);
          if (!await srcFile.exists()) {
            throw FileSystemException(
              'Backup file missing during restore.',
              srcPath,
            );
          }
          rawBytes = await srcFile.readAsBytes();
        }
        payloads[file.originalFileName] = rawBytes;
        restoredByteSizes[file.originalFileName] = rawBytes.length;
      }

      // Phase 2: Remove conflicting root WAV files (never touches _baffle_backup/).
      onProgress?.call('Removing conflicting slot files...', 0.45);
      final removedRootFiles = <String>[];
      if (isSaf) {
        final rootEntries = await _safBridge.listSafTreeChildren(normalizedPath);
        final docByExactName = <String, SafDocumentEntry>{};
        for (final entry in rootEntries) {
          if (!entry.isDirectory) {
            docByExactName[entry.name] = entry;
          }
        }
        for (final fileName in preview.overwrittenOrRemovedRootFiles) {
          final entry = docByExactName[fileName];
          if (entry != null) {
            final deleted = await _safBridge.deleteSafDocument(
              normalizedPath,
              entry.documentId,
            );
            if (deleted) {
              removedRootFiles.add(fileName);
            }
          }
        }
      } else {
        for (final fileName in preview.overwrittenOrRemovedRootFiles) {
          final targetFile = File(_joinPath(normalizedPath, fileName));
          if (await targetFile.exists()) {
            await targetFile.delete();
            removedRootFiles.add(fileName);
          }
        }
      }

      // Phase 3: Write backup WAV bytes verbatim to drive root.
      onProgress?.call('Restoring WAV files byte-for-byte...', 0.7);
      final restoredFiles = <String>[];
      for (final file in preview.filesToRestore) {
        final bytes = payloads[file.originalFileName]!;
        if (isSaf) {
          await _safBridge.writeSafDocumentBytes(
            normalizedPath,
            fileName: file.originalFileName,
            mimeType: 'audio/wav',
            bytes: bytes,
          );
        } else {
          final destFile = File(_joinPath(normalizedPath, file.originalFileName));
          await destFile.writeAsBytes(bytes, flush: true);
        }
        restoredFiles.add(file.originalFileName);
      }

      // Phase 4: Delete FILELIST / index cache files so pedal re-indexes.
      onProgress?.call('Clearing pedal index cache...', 0.9);
      final deletedIndexFiles = <String>[];
      if (isSaf) {
        final rootEntries = await _safBridge.listSafTreeChildren(normalizedPath);
        final docByExactName = <String, SafDocumentEntry>{};
        for (final entry in rootEntries) {
          if (!entry.isDirectory) {
            docByExactName[entry.name] = entry;
          }
        }
        for (final indexName in preview.indexFilesToDelete) {
          final entry = docByExactName[indexName];
          if (entry != null) {
            final deleted = await _safBridge.deleteSafDocument(
              normalizedPath,
              entry.documentId,
            );
            if (deleted) {
              deletedIndexFiles.add(indexName);
            }
          }
        }
      } else {
        for (final indexName in preview.indexFilesToDelete) {
          final indexFile = File(_joinPath(normalizedPath, indexName));
          if (await indexFile.exists()) {
            await indexFile.delete();
            deletedIndexFiles.add(indexName);
          }
        }
      }

      onProgress?.call('Restore complete.', 1.0);
      _logger.info(
        LogCategory.sync,
        'Restored ${restoredFiles.length} file(s) verbatim from backup '
        '"${backupSet.displayLabel}" (${backupSet.locationLabel}) on "$normalizedPath"'
        '${singleSlotNumber != null ? ' [slot ${singleSlotNumber.toString().padLeft(2, '0')}]' : ''}'
        '${removedRootFiles.isNotEmpty ? '; replaced/removed: ${removedRootFiles.join(', ')}' : ''}'
        '${deletedIndexFiles.isNotEmpty ? '; deleted ${deletedIndexFiles.join(', ')}' : '; no FILELIST present'}.',
      );

      return SonicIrRestoreResult(
        drivePath: normalizedPath,
        backupLabel: backupSet.displayLabel,
        restoredFiles: List<String>.unmodifiable(restoredFiles),
        removedRootFiles: List<String>.unmodifiable(removedRootFiles),
        deletedIndexFiles: List<String>.unmodifiable(deletedIndexFiles),
        indexFileDeleted: deletedIndexFiles.isNotEmpty,
        restoredByteSizes: Map<String, int>.unmodifiable(restoredByteSizes),
      );
    } catch (e) {
      _logger.error(
        LogCategory.sync,
        'Restore from backup "${backupSet.displayLabel}" failed on "$normalizedPath": $e',
      );
      rethrow;
    }
  }

  static final RegExp _backupTimestampDirPattern = RegExp(
    r'^(\d{4})(\d{2})(\d{2})_(\d{2})(\d{2})(\d{2})(?:_(\d+))?$',
  );

  static final RegExp _flatBackupFilePattern = RegExp(
    r'^(\d{8}_\d{6})_(.+\.wav)$',
    caseSensitive: false,
  );

  static int? _parseSlotNumberFromFileName(
    String fileName,
    DeviceProfile profile,
  ) {
    final match = _slotPrefixWavPattern.firstMatch(fileName);
    if (match == null) return null;
    final slotNum = int.tryParse(match.group(1)!);
    final display = match.group(2)!.trim();
    if (slotNum == null ||
        slotNum < 1 ||
        slotNum > profile.slotCount ||
        display.isEmpty) {
      return null;
    }
    return slotNum;
  }

  static ({DateTime? timestamp, String label}) _parseBackupDirId(String rawId) {
    final match = _backupTimestampDirPattern.firstMatch(rawId);
    if (match == null) {
      return (timestamp: null, label: rawId);
    }
    final year = int.parse(match.group(1)!);
    final month = int.parse(match.group(2)!);
    final day = int.parse(match.group(3)!);
    final hour = int.parse(match.group(4)!);
    final minute = int.parse(match.group(5)!);
    final second = int.parse(match.group(6)!);
    final suffix = match.group(7);
    final dt = DateTime(year, month, day, hour, minute, second);
    final formatted =
        '${match.group(1)}-${match.group(2)}-${match.group(3)} '
        '${match.group(4)}:${match.group(5)}:${match.group(6)}'
        '${suffix != null ? ' (#$suffix)' : ''}';
    return (timestamp: dt, label: formatted);
  }

  static void _sortBackupFiles(List<SonicIrBackupFile> files) {
    files.sort((a, b) {
      final slotA = a.slotNumber ?? 999;
      final slotB = b.slotNumber ?? 999;
      final slotCmp = slotA.compareTo(slotB);
      if (slotCmp != 0) return slotCmp;
      final ci = a.originalFileName
          .toLowerCase()
          .compareTo(b.originalFileName.toLowerCase());
      return ci != 0 ? ci : a.originalFileName.compareTo(b.originalFileName);
    });
  }

  static void _sortBackupSetsNewestFirst(List<SonicIrBackupSet> sets) {
    sets.sort((a, b) {
      if (a.timestamp != null && b.timestamp != null) {
        final tsCmp = b.timestamp!.compareTo(a.timestamp!);
        if (tsCmp != 0) return tsCmp;
      } else if (a.timestamp != null) {
        return -1;
      } else if (b.timestamp != null) {
        return 1;
      }
      return b.id.compareTo(a.id);
    });
  }

  /// Reads raw bytes for a root file [fileName] on [drivePath] (supporting both
  /// desktop `dart:io` folders and Android SAF tree URIs), returning `null` if
  /// the file cannot be located or read.
  Future<Uint8List?> readDriveFileBytes(
    String drivePath,
    String fileName,
  ) async {
    final normalizedPath = _normalizeDirectoryPath(drivePath);
    if (normalizedPath.isEmpty || fileName.isEmpty) {
      return null;
    }
    try {
      if (SafBridge.isSafUri(normalizedPath)) {
        final entries = await _safBridge.listSafTreeChildren(normalizedPath);
        final lowerTarget = fileName.toLowerCase();
        for (final entry in entries) {
          if (!entry.isDirectory && entry.name.toLowerCase() == lowerTarget) {
            return await _safBridge.readSafDocumentBytes(
              normalizedPath,
              entry.documentId,
            );
          }
        }
        return null;
      }

      final file = File(_joinPath(normalizedPath, fileName));
      if (!await file.exists()) {
        return null;
      }
      return await file.readAsBytes();
    } catch (_) {
      return null;
    }
  }

  static String _joinPath(String dir, String child) {
    if (dir.endsWith('/') || dir.endsWith('\\')) {
      return '$dir$child';
    }
    final sep = dir.contains('\\') && !dir.contains('/')
        ? '\\'
        : Platform.pathSeparator;
    return '$dir$sep$child';
  }
}

