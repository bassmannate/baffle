import 'dart:io';
import 'dart:typed_data';

import '../dsp/ir_processor.dart';
import '../dsp/wav_codec.dart';
import '../models/device_profile.dart';
import '../models/ir_slot.dart';
import 'diagnostic_logger.dart';
import 'saf_bridge.dart';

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
        _isAndroidOverride = isAndroidOverride,
        _nowProvider = nowProvider ?? DateTime.now,
        _driveDetectorOverride = driveDetectorOverride,
        _folderPickerOverride = folderPickerOverride,
        _wavPickerOverride = wavPickerOverride;

  final DiagnosticLogger _logger;
  final IrProcessor _processor;
  final WavDecoder _decoder;
  final SafBridge _safBridge;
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
  /// zero-dependency `Process.run` `zenity`/`kdialog` on Linux; PowerShell
  /// `FolderBrowserDialog` on Windows). Returns `null` if cancelled.
  Future<String?> pickFolder({String? initialDirectory}) async {
    if (_folderPickerOverride != null) {
      return _folderPickerOverride(initialDirectory: initialDirectory);
    }

    if (isAndroid) {
      final tree = await pickSafDrive();
      return tree?.uri;
    }

    if (Platform.isLinux) {
      final zenityArgs = <String>[
        '--file-selection',
        '--directory',
        '--title=Select Pedal USB Drive Folder',
        if (initialDirectory != null && initialDirectory.isNotEmpty)
          '--filename=${_ensureTrailingSeparator(initialDirectory, '/')}',
      ];
      final zenityResult = await _runPickerCommand('zenity', zenityArgs);
      if (zenityResult != null) {
        final selected = zenityResult.trim();
        return selected.isEmpty ? null : selected;
      }

      final kdialogArgs = <String>[
        '--getexistingdirectory',
        initialDirectory != null && initialDirectory.isNotEmpty
            ? initialDirectory
            : (Platform.environment['HOME'] ?? '/'),
        '--title',
        'Select Pedal USB Drive Folder',
      ];
      final kdialogResult = await _runPickerCommand('kdialog', kdialogArgs);
      if (kdialogResult != null) {
        final selected = kdialogResult.trim();
        return selected.isEmpty ? null : selected;
      }
      return null;
    }

    if (Platform.isWindows) {
      final escapedInitial = (initialDirectory ?? '').replaceAll("'", "''");
      final script = '''
Add-Type -AssemblyName System.Windows.Forms
\$dialog = New-Object System.Windows.Forms.FolderBrowserDialog
\$dialog.Description = 'Select Pedal USB Drive Folder'
${escapedInitial.isNotEmpty ? "\$dialog.SelectedPath = '$escapedInitial'" : ''}
if (\$dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
  Write-Output \$dialog.SelectedPath
}
''';
      final result = await _runPickerCommand(
        'powershell',
        <String>['-NoProfile', '-Sta', '-Command', script],
      );
      if (result != null) {
        final selected = result.trim();
        return selected.isEmpty ? null : selected;
      }
      return null;
    }

    return null;
  }

  /// Opens a native WAV file picker (`ACTION_OPEN_DOCUMENT` via [SafBridge] on
  /// Android; `zenity`/`kdialog` on Linux; PowerShell `OpenFileDialog` on Windows).
  Future<List<String>> pickWavFiles({
    bool allowMultiple = true,
    String? initialDirectory,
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

    if (Platform.isLinux) {
      final zenityArgs = <String>[
        '--file-selection',
        '--title=${allowMultiple ? 'Select IR WAV Files' : 'Select IR WAV File'}',
        '--file-filter=WAV audio files (*.wav *.WAV) | *.wav *.WAV',
        if (allowMultiple) '--multiple',
        if (allowMultiple) '--separator=\n',
        if (initialDirectory != null && initialDirectory.isNotEmpty)
          '--filename=${_ensureTrailingSeparator(initialDirectory, '/')}',
      ];
      final zenityResult = await _runPickerCommand('zenity', zenityArgs);
      if (zenityResult != null) {
        return zenityResult
            .split(RegExp(r'[\r\n]+'))
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toList();
      }

      final kdialogArgs = <String>[
        '--getopenfilename',
        initialDirectory != null && initialDirectory.isNotEmpty
            ? initialDirectory
            : (Platform.environment['HOME'] ?? '/'),
        '*.wav *.WAV | WAV audio files',
        if (allowMultiple) '--multiple',
        if (allowMultiple) '--separate-output',
      ];
      final kdialogResult = await _runPickerCommand('kdialog', kdialogArgs);
      if (kdialogResult != null) {
        return kdialogResult
            .split(RegExp(r'[\r\n]+'))
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toList();
      }
      return const <String>[];
    }

    if (Platform.isWindows) {
      final escapedInitial = (initialDirectory ?? '').replaceAll("'", "''");
      final multiSelect = allowMultiple ? r'$true' : r'$false';
      final script = '''
Add-Type -AssemblyName System.Windows.Forms
\$dialog = New-Object System.Windows.Forms.OpenFileDialog
\$dialog.Title = 'Select IR WAV File(s)'
\$dialog.Filter = 'WAV audio files (*.wav)|*.wav|All files (*.*)|*.*'
\$dialog.Multiselect = $multiSelect
${escapedInitial.isNotEmpty ? "\$dialog.InitialDirectory = '$escapedInitial'" : ''}
if (\$dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
  \$dialog.FileNames | ForEach-Object { Write-Output \$_ }
}
''';
      final result = await _runPickerCommand(
        'powershell',
        <String>['-NoProfile', '-Sta', '-Command', script],
      );
      if (result != null) {
        return result
            .split(RegExp(r'[\r\n]+'))
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toList();
      }
      return const <String>[];
    }

    return const <String>[];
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
      _logger.info(
        LogCategory.sync,
        'Starting sync to "$normalizedDrivePath" (${profile.name}): '
        '$activeCount active slot(s), ${pendingSlots.length} pending DSP conversion(s).',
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
      _logger.info(
        LogCategory.sync,
        'Starting SAF sync to "$treeUri" (${profile.name}): '
        '$activeCount active slot(s), ${pendingSlots.length} pending DSP conversion(s).',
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

  Future<String?> _runPickerCommand(
    String executable,
    List<String> arguments,
  ) async {
    try {
      final result = await Process.run(executable, arguments);
      if (result.exitCode == 0) {
        return result.stdout.toString();
      }
      return null;
    } on ProcessException {
      return null;
    }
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

  static String _joinPath(String dir, String child) {
    if (dir.endsWith('/') || dir.endsWith('\\')) {
      return '$dir$child';
    }
    final sep = dir.contains('\\') && !dir.contains('/')
        ? '\\'
        : Platform.pathSeparator;
    return '$dir$sep$child';
  }

  static String _ensureTrailingSeparator(String dir, String sep) {
    return dir.endsWith(sep) ? dir : '$dir$sep';
  }
}

