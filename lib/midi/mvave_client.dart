// High-level pure-Dart M-Vave IR Box USB-MIDI protocol client.
//
// Enforces:
// - Strict single-in-flight request/response serialization (no unsolicited MIDI)
// - Non-bypassable [MvaveSafetyGuard] validation on every outgoing SysEx
// - Single-request 544-byte name table reads (never chunked/offset)
// - Safe chunked reads (<= 1,000 B) including read-only 0x70000000 raw flash
// - Safe 173-byte chunked RAM working-copy writes -> Refresh -> Save lifecycle
// - Explicit, testable 32-slot local backup gate refusing persistent Save
//   unless a verified backup receipt exists and passes integrity checks.
//
// Protocol specification reference derived from MIT-licensed mvave-irbox-tools
// (Copyright (c) 2026 Marco Jardim, https://github.com/marco-jardim/mvave-irbox-tools).

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import '../services/diagnostic_logger.dart';
import '../services/mvave_backup_service.dart';
import 'midi_transport.dart';
import 'mvave_preset_codec.dart';
import 'mvave_protocol.dart';

/// Device identification returned by the `0x11` query command.
class MvaveDeviceInfo {
  const MvaveDeviceInfo({
    required this.name,
    required this.restBytes,
  });

  /// Decoded NUL-terminated firmware/device name (e.g., `IR-BOX_010`).
  final String name;

  /// Trailing bytes after the 16-byte name field (11 zero bytes on IR-BOX_010).
  final Uint8List restBytes;
}

/// Active slot pairing 0-based protocol wire index (`0..31`) with 1-based pedal
/// display number (`1..32`).
class MvaveSlotSelection {
  const MvaveSlotSelection({required this.wireIndex})
      : assert(wireIndex >= 0 && wireIndex < MvavePresetLayout.slotCount);

  /// 0-based wire index (`0..31`).
  final int wireIndex;

  /// 1-based pedal display number (`1..32`).
  int get displaySlot => wireIndex + 1;

  /// Two-digit zero-padded display label (`01`..`32`).
  String get displayLabel => displaySlot.toString().padLeft(2, '0');
}

/// Ordered stages of a backup-gated M-Vave slot write or restore lifecycle.
enum MvaveWriteStage {
  selectingSlot,
  readingBaseline,
  writingRam,
  refreshing,
  savingToFlash,
  verifyingFlash,
}

/// Progress snapshot emitted during [MvaveIrBoxClient.uploadIrAndSave] and
/// [MvaveIrBoxClient.restoreSlotFromBackup].
class MvaveWriteProgress {
  const MvaveWriteProgress({
    required this.stage,
    required this.completedChunks,
    required this.totalChunks,
    required this.message,
  });

  final MvaveWriteStage stage;
  final int completedChunks;
  final int totalChunks;
  final String message;
}

/// Progress listener for single-slot write/restore operations.
typedef MvaveWriteProgressCallback = void Function(MvaveWriteProgress progress);

/// Single region mismatch discovered during post-save raw-flash verification.
class MvaveVerificationMismatch {
  const MvaveVerificationMismatch({
    required this.region,
    required this.detail,
  });

  /// Logical preset region name (e.g., `name`, `cab_on`, `ir_payload`, `eq_block`).
  final String region;

  /// Human-readable description of what differed (never dumps raw IR bytes).
  final String detail;

  @override
  String toString() => '$region: $detail';
}

/// Structured result of reading back a saved slot from raw flash
/// (`type 5`, `0x70000000 + wireSlot * 8192`) and comparing against the expected
/// 8,192-byte preset block and 544-byte name table.
class MvaveVerificationResult {
  const MvaveVerificationResult({
    required this.wireSlot,
    required this.passedRegions,
    required this.mismatches,
    this.readbackRawBytes,
    this.readbackPreset,
  });

  final int wireSlot;
  final List<String> passedRegions;
  final List<MvaveVerificationMismatch> mismatches;
  final Uint8List? readbackRawBytes;
  final MvavePresetBlock? readbackPreset;

  /// True only when zero mismatches were detected across all checked regions.
  bool get isVerified => mismatches.isEmpty;

  /// Concise summary suitable for banners and diagnostic logs.
  String describeSummary() {
    if (isVerified) {
      return 'Slot ${formatDisplaySlot(wireSlot)} verified on flash '
          '(${passedRegions.length} regions matched).';
    }
    final detail = mismatches.map((m) => '${m.region}: ${m.detail}').join('; ');
    return 'Slot ${formatDisplaySlot(wireSlot)} flash verification failed '
        '(${mismatches.length} mismatch(es)): $detail';
  }
}

/// Structured outcome of a backup-gated single-slot IR upload or restore.
class MvaveWriteResult {
  const MvaveWriteResult({
    required this.wireSlot,
    required this.writtenPreset,
    required this.verification,
    required this.ramChunksWritten,
    required this.appliedRefreshModes,
    required this.elapsed,
  });

  final int wireSlot;
  final MvavePresetBlock writtenPreset;
  final MvaveVerificationResult verification;
  final int ramChunksWritten;
  final List<int> appliedRefreshModes;
  final Duration elapsed;

  /// True when raw-flash read-back matched every checked region verbatim.
  bool get isVerified => verification.isVerified;

  /// Verified preset block read back from flash when available; falls back to
  /// [writtenPreset] if raw read-back could not be parsed.
  MvavePresetBlock get verifiedPreset =>
      verification.readbackPreset ?? writtenPreset;
}

/// Pure-Dart M-Vave IR Box protocol client operating over [MvaveMidiTransport].
class MvaveIrBoxClient {
  MvaveIrBoxClient({
    required MvaveMidiTransport transport,
    MvaveBackupService? backupService,
    DiagnosticLogger? logger,
    this.commandTimeout = const Duration(seconds: 2),
    this.readChunkSize = MvaveAddress.maxReadChunk,
    this.selectSettleDelay = Duration.zero,
    this.saveSettleDelay = Duration.zero,
    this.maxIgnoredNoiseMessages = 16,
  })  : _transport = transport,
        _backupService = backupService,
        _logger = logger ?? DiagnosticLogger.instance {
    if (readChunkSize < 1 || readChunkSize > MvaveAddress.maxReadChunk) {
      throw ArgumentError.value(
        readChunkSize,
        'readChunkSize',
        'Read chunk size must be 1..${MvaveAddress.maxReadChunk} bytes.',
      );
    }
  }

  final MvaveMidiTransport _transport;
  final MvaveBackupService? _backupService;
  final DiagnosticLogger _logger;

  /// Per-request reply timeout.
  final Duration commandTimeout;

  /// Chunk size for multi-frame READ (`0x23`) transfers (1..1000 B).
  final int readChunkSize;

  /// Optional settle pause after `select` before readback verification.
  final Duration selectSettleDelay;

  /// Optional settle pause after persistent flash `save` (~77 ms on hardware).
  final Duration saveSettleDelay;

  /// Maximum unrelated MIDI/SysEx messages skipped per transaction before failing.
  final int maxIgnoredNoiseMessages;

  Future<void> _serialQueue = Future<void>.value();
  MvaveBackupReceipt? _sessionBackupReceipt;
  String? _lastQueriedDeviceName;

  /// Most recently verified 32-slot backup receipt for this client session.
  MvaveBackupReceipt? get sessionBackupReceipt => _sessionBackupReceipt;

  /// True when a valid verified backup receipt is currently registered.
  bool get hasVerifiedBackup =>
      _sessionBackupReceipt != null && _sessionBackupReceipt!.isValid;

  /// Last firmware/device name returned by [queryDevice], if queried.
  String? get lastDeviceName => _lastQueriedDeviceName;

  /// Clears any cached session backup receipt (e.g., on device disconnect).
  void clearSessionBackupReceipt() {
    _sessionBackupReceipt = null;
  }

  /// Sends a `0x11` device query and returns the decoded firmware/device info.
  Future<MvaveDeviceInfo> queryDevice() {
    return _serialized(() async {
      final info = await _queryDeviceUnlocked();
      _logger.info(LogCategory.midi, 'Queried M-Vave device: ${info.name}.');
      return info;
    });
  }

  /// Reads the currently active slot via `0x23` (`type 4`, `0x20000000`, `len 1`).
  Future<MvaveSlotSelection> readActiveSlot() {
    return _serialized(() async {
      final selection = await _readActiveSlotUnlocked();
      _logger.info(
        LogCategory.midi,
        'Active M-Vave slot: display ${selection.displayLabel} '
        '(wire ${selection.wireIndex}).',
      );
      return selection;
    });
  }

  /// Reads the raw 544-byte name table in a **single** `0x23` request
  /// (`type 5`, `0x80000000`, `len 544`). Never splits or offsets this read.
  Future<Uint8List> readNameTableRaw() {
    return _serialized(() => _readNameTableRawUnlocked());
  }

  /// Reads and decodes all 32 stored preset names (`index 0..31`) in a single
  /// 544-byte `0x23` request.
  Future<List<String?>> readNameTable() {
    return _serialized(() async {
      final raw = await _readNameTableRawUnlocked();
      final names = parseMvaveNameTable(raw);
      final namedCount = names.where((n) => n != null && n.isNotEmpty).length;
      _logger.info(
        LogCategory.midi,
        'Read 544-byte M-Vave name table ($namedCount/32 named slots).',
      );
      return names;
    });
  }

  /// Reads [length] bytes from the RAM working copy (`type 5`, `0x0000..0x1FFF`)
  /// using safe chunks up to [chunkSize] (default [readChunkSize], max 1,000 B).
  Future<Uint8List> readWorkingCopyRange(
    int address,
    int length, {
    int? chunkSize,
  }) {
    return _serialized(
      () => _readWorkingCopyRangeUnlocked(
        address,
        length,
        chunkSize: chunkSize ?? readChunkSize,
      ),
    );
  }

  /// Reads the full 8,192-byte RAM working copy of the active slot.
  Future<MvavePresetBlock> readWorkingCopyPreset({
    int? chunkSize,
    bool validateMagic = true,
  }) {
    return _serialized(() async {
      final raw = await _readWorkingCopyRangeUnlocked(
        0,
        MvavePresetLayout.presetLength,
        chunkSize: chunkSize ?? readChunkSize,
      );
      return MvavePresetBlock.parse(raw, validateMagic: validateMagic);
    });
  }

  /// Reads a single 8,192-byte slot strictly read-only from the raw preset
  /// flash window (`type 5`, `0x70000000 + wireSlot * 8192`).
  Future<Uint8List> readRawFlashSlot(int wireSlot, {int? chunkSize}) {
    validateWireSlotIndex(wireSlot);
    return _serialized(
      () => _readRawFlashSlotUnlocked(
        wireSlot,
        chunkSize: chunkSize ?? readChunkSize,
      ),
    );
  }

  /// Reads all 32 stored preset blocks (`32 × 8,192` bytes) strictly read-only
  /// from raw preset flash (`0x70000000–0x7003FFFF`) without changing the
  /// active slot or RAM working copy.
  Future<List<Uint8List>> readAllRawFlashSlots({int? chunkSize}) {
    return _serialized(() async {
      final effectiveChunk = chunkSize ?? readChunkSize;
      final slots = <Uint8List>[];
      for (int i = 0; i < MvavePresetLayout.slotCount; i++) {
        slots.add(
          await _readRawFlashSlotUnlocked(i, chunkSize: effectiveChunk),
        );
      }
      _logger.info(
        LogCategory.midi,
        'Read all 32 M-Vave preset blocks from read-only flash window '
        '(0x70000000-0x7003FFFF).',
      );
      return List<Uint8List>.unmodifiable(slots);
    });
  }

  /// Selects active slot [wireSlot] (`0..31`) via `type 4`, `0xE0000000 + i`,
  /// data `[i]`, and optionally verifies via active-slot readback.
  Future<void> selectSlot(int wireSlot, {bool verifyReadback = true}) {
    validateWireSlotIndex(wireSlot);
    return _serialized(() async {
      await _selectSlotUnlocked(wireSlot, verifyReadback: verifyReadback);
      _logger.info(
        LogCategory.midi,
        'Selected M-Vave slot ${formatDisplaySlot(wireSlot)} (wire $wireSlot).',
      );
    });
  }

  /// Sends a Refresh/Apply write (`type 5`, `0xA0000000`, `[mode]`).
  Future<void> refresh(int mode) {
    if (!MvaveRefreshMode.validModes.contains(mode)) {
      throw MvaveSafetyException(
        'Refusing unsupported refresh mode $mode (allowed: 1=IR, 2=EQ, 3=Vol).',
      );
    }
    return _serialized(() async {
      await _writeChunkedUnlocked(
        regionType: MvaveRegionType.usr,
        baseAddress: MvaveAddress.refresh,
        data: Uint8List.fromList(<int>[mode]),
      );
      _logger.info(LogCategory.midi, 'Applied M-Vave working copy refresh(mode=$mode).');
    });
  }

  /// Writes [data] into the RAM working copy (`type 5`, `0x0000..0x1FFF`) in
  /// 173-byte chunks, awaiting an ACK `0x00` for every chunk.
  Future<int> writeWorkingCopyRange(int address, Uint8List data) {
    if (data.isEmpty) {
      throw const MvaveSafetyException('Refusing empty working-copy write.');
    }
    if (address < 0 || address + data.length > MvavePresetLayout.presetLength) {
      throw MvaveSafetyException(
        'Refusing working-copy write outside 0x0000..0x1FFF '
        '(addr=0x${address.toRadixString(16)}, len=${data.length}).',
      );
    }
    return _serialized(() async {
      final chunkCount = await _writeChunkedUnlocked(
        regionType: MvaveRegionType.usr,
        baseAddress: address,
        data: data,
      );
      _logger.info(
        LogCategory.midi,
        'Wrote ${data.length} B to M-Vave RAM working copy at '
        '0x${address.toRadixString(16).padLeft(4, '0')} ($chunkCount chunks).',
      );
      return chunkCount;
    });
  }

  /// Captures a full 32-slot local backup from the connected device, verifies
  /// all 32 `slot_XX.bin` files + `manifest.json` on disk, and registers the
  /// resulting [MvaveBackupReceipt] to unlock persistent Save operations.
  Future<MvaveBackupReceipt> createVerifiedBackup({
    MvaveBackupService? backupService,
    Directory? targetDirectory,
    bool useRawFlash = true,
    void Function(int completedSlots, int totalSlots)? onProgress,
    bool Function()? isCancelled,
  }) {
    final service = backupService ?? _backupService;
    if (service == null) {
      throw const MvaveBackupRequiredException(
        'No MvaveBackupService configured to create a verified 32-slot backup.',
      );
    }

    return _serialized(() async {
      final stopwatch = Stopwatch()..start();
      final info = await _queryDeviceUnlocked();
      final active = await _readActiveSlotUnlocked();
      final names = parseMvaveNameTable(await _readNameTableRawUnlocked());
      final slotBlocks = <Uint8List>[];

      void checkCancelled() {
        if (isCancelled?.call() == true) {
          _logger.info(
            LogCategory.midi,
            '32-slot M-Vave backup cancelled at '
            '${slotBlocks.length}/${MvavePresetLayout.slotCount} slots '
            '(${stopwatch.elapsedMilliseconds} ms, chunk=${readChunkSize}B).',
          );
          throw const MvaveBackupCancelledException();
        }
      }

      if (useRawFlash) {
        for (int i = 0; i < MvavePresetLayout.slotCount; i++) {
          checkCancelled();
          slotBlocks.add(
            await _readRawFlashSlotUnlocked(i, chunkSize: readChunkSize),
          );
          onProgress?.call(i + 1, MvavePresetLayout.slotCount);
        }
      } else {
        final originalWorking = await _readWorkingCopyRangeUnlocked(
          0,
          MvavePresetLayout.presetLength,
          chunkSize: readChunkSize,
        );
        try {
          for (int i = 0; i < MvavePresetLayout.slotCount; i++) {
            checkCancelled();
            await _selectSlotUnlocked(i, verifyReadback: true);
            slotBlocks.add(
              await _readWorkingCopyRangeUnlocked(
                0,
                MvavePresetLayout.presetLength,
                chunkSize: readChunkSize,
              ),
            );
            onProgress?.call(i + 1, MvavePresetLayout.slotCount);
          }
        } finally {
          await _selectSlotUnlocked(active.wireIndex, verifyReadback: true);
          await _writeChunkedUnlocked(
            regionType: MvaveRegionType.usr,
            baseAddress: 0,
            data: originalWorking,
          );
        }
      }

      checkCancelled();

      final receipt = await service.writeBackup(
        slotBlocks: slotBlocks,
        deviceName: info.name,
        activeSlotIndex: active.wireIndex,
        slotNames: names,
        method: useRawFlash ? 'raw-flash' : 'select',
        targetDirectory: targetDirectory,
      );
      stopwatch.stop();
      _logger.info(
        LogCategory.midi,
        'Completed verified 32-slot backup in ${stopwatch.elapsedMilliseconds} ms '
        '(chunk=${readChunkSize}B, method=${useRawFlash ? 'raw-flash' : 'select'}) '
        '-> "${receipt.backupDirectoryPath}".',
      );
      _sessionBackupReceipt = receipt;
      return receipt;
    });
  }

  /// Verifies an existing local 32-slot backup directory on disk and registers
  /// its [MvaveBackupReceipt] for this client session.
  Future<MvaveBackupReceipt> registerVerifiedBackup(
    Directory backupDirectory, {
    MvaveBackupService? backupService,
  }) async {
    final service = backupService ?? _backupService;
    if (service == null) {
      throw const MvaveBackupRequiredException(
        'No MvaveBackupService configured to verify backup directory.',
      );
    }
    final result = await service.verifyBackup(backupDirectory);
    if (!result.isValid || result.receipt == null) {
      throw MvaveBackupRequiredException(
        'Backup at "${backupDirectory.path}" failed verification: '
        '${result.issues.join('; ')}',
      );
    }
    _sessionBackupReceipt = result.receipt!;
    _logger.info(
      LogCategory.midi,
      'Registered verified 32-slot M-Vave backup at "${backupDirectory.path}".',
    );
    return result.receipt!;
  }

  /// Stages a 2,048-sample normalized IR into the active RAM working copy in
  /// 173-byte chunks and applies `Refresh(1)` without persisting to flash.
  ///
  /// Preserves ALL untouched bytes from the current 8,192-byte working copy
  /// (`0xFF` padding, 40-byte EQ block, `volume` at `0x2B`, `eq_on`, and
  /// `cab_on` including `0xFF` unless [cabOnRawOverride] is explicitly set).
  Future<MvavePresetBlock> stageIrInWorkingCopy({
    required List<double> normalizedSamples,
    String? name,
    int? cabOnRawOverride,
    bool verifyReadback = true,
  }) {
    if (normalizedSamples.length != MvavePresetLayout.irSampleCount) {
      throw ArgumentError.value(
        normalizedSamples.length,
        'normalizedSamples.length',
        'M-Vave IR must contain exactly ${MvavePresetLayout.irSampleCount} samples.',
      );
    }
    if (name != null) {
      encodeMvaveNameField(name);
    }

    return _serialized(() async {
      final updated = await _stageIrInWorkingCopyUnlocked(
        normalizedSamples: normalizedSamples,
        name: name,
        cabOnRawOverride: cabOnRawOverride,
        verifyReadback: verifyReadback,
      );
      _logger.info(
        LogCategory.midi,
        'Staged 2,048-sample IR in M-Vave RAM working copy and applied '
        'refresh(mode=1) [not saved to flash].',
      );
      return updated;
    });
  }

  /// Persists the active RAM working copy to flash slot [wireSlot] (`0..31`)
  /// via `0xF0000000 + wireSlot`.
  ///
  /// Refuses to execute unless the backup gate passes (a verified 32-slot
  /// backup receipt exists and, when a [MvaveBackupService] is configured,
  /// passes on-disk re-verification).
  Future<MvavePresetBlock> saveActiveSlot(
    int wireSlot, {
    String? name,
    MvaveBackupReceipt? backupReceipt,
    MvaveBackupService? backupService,
    bool verifyReadback = true,
  }) {
    validateWireSlotIndex(wireSlot);
    if (name != null) {
      encodeMvaveNameField(name);
    }

    return _serialized(() async {
      await _assertBackupGateUnlocked(
        backupReceipt: backupReceipt,
        backupService: backupService,
      );

      final active = await _readActiveSlotUnlocked();
      if (active.wireIndex != wireSlot) {
        throw MvaveDeviceException(
          'Refusing to save slot ${formatDisplaySlot(wireSlot)}: '
          'active slot is ${active.displayLabel}. Select the target slot first.',
        );
      }

      final saved = await _saveCurrentlyActiveSlotUnlocked(
        wireSlot: wireSlot,
        name: name,
        verifyReadback: verifyReadback,
      );
      _logger.info(
        LogCategory.midi,
        'Saved M-Vave slot ${formatDisplaySlot(wireSlot)} (wire $wireSlot) '
        'to flash (verified=$verifyReadback).',
      );
      return saved;
    });
  }

  /// Full safe single-slot IR upload lifecycle for target slot [wireSlot] (`0..31`):
  /// 1. Enforces verified 32-slot backup gate BEFORE sending any MIDI frames.
  /// 2. Selects [wireSlot] if it is not already the active slot.
  /// 3. Rebuilds the 8,192-byte block from [baselinePreset] (or live working
  ///    copy), preserving ALL untouched bytes verbatim (`volume`, `cab_on` raw
  ///    byte including `0xFF`, `eq_on`, 40-byte EQ block, and `0xFF` padding).
  /// 4. Writes the 24-byte header (`0x0000`) and 6,164-byte CAB+IR block
  ///    (`0x0018`) to RAM working copy in 173-byte chunks.
  /// 5. Applies `Refresh(1)` (`0xA0000000`, `[1]`).
  /// 6. Persists to flash via `Save` (`0xF0000000 + wireSlot`, `[0x00]`).
  /// 7. Reads back raw flash (`0x70000000 + wireSlot * 8192`) strictly read-only
  ///    plus the 544-byte name table and returns a typed [MvaveWriteResult].
  Future<MvaveWriteResult> uploadIrAndSave({
    required int wireSlot,
    required List<double> normalizedSamples,
    String? name,
    int? cabOnRawOverride,
    MvavePresetBlock? baselinePreset,
    MvaveBackupReceipt? backupReceipt,
    MvaveBackupService? backupService,
    MvaveWriteProgressCallback? onProgress,
  }) {
    validateWireSlotIndex(wireSlot);
    if (normalizedSamples.length != MvavePresetLayout.irSampleCount) {
      throw ArgumentError.value(
        normalizedSamples.length,
        'normalizedSamples.length',
        'M-Vave IR must contain exactly ${MvavePresetLayout.irSampleCount} samples.',
      );
    }
    if (name != null) {
      encodeMvaveNameField(name);
    }

    return _serialized(() async {
      final stopwatch = Stopwatch()..start();
      // Gate persistent writes BEFORE mutating any device state.
      await _assertBackupGateUnlocked(
        backupReceipt: backupReceipt,
        backupService: backupService,
      );

      final active = await _readActiveSlotUnlocked();
      if (active.wireIndex != wireSlot) {
        onProgress?.call(
          MvaveWriteProgress(
            stage: MvaveWriteStage.selectingSlot,
            completedChunks: 0,
            totalChunks: 0,
            message: 'Selecting Slot ${formatDisplaySlot(wireSlot)}...',
          ),
        );
        await _selectSlotUnlocked(wireSlot, verifyReadback: true);
      }

      final MvavePresetBlock baseline;
      if (baselinePreset != null) {
        baseline = baselinePreset;
      } else {
        onProgress?.call(
          const MvaveWriteProgress(
            stage: MvaveWriteStage.readingBaseline,
            completedChunks: 0,
            totalChunks: 0,
            message: 'Reading current slot working copy...',
          ),
        );
        final currentRaw = await _readWorkingCopyRangeUnlocked(
          0,
          MvavePresetLayout.presetLength,
          chunkSize: readChunkSize,
        );
        baseline = MvavePresetBlock.parse(currentRaw, validateMagic: true);
      }

      final expected = baseline.withIrSamplesNormalized(
        normalizedSamples,
        name: name,
        cabOnRaw: cabOnRawOverride,
      );

      final headerBytes = expected.headerBytes;
      final irBlockBytes = expected.irBlockBytes;
      final totalChunks = _countWriteChunks(headerBytes.length) +
          _countWriteChunks(irBlockBytes.length);
      int sentChunks = 0;

      void reportChunk(int _) {
        sentChunks++;
        onProgress?.call(
          MvaveWriteProgress(
            stage: MvaveWriteStage.writingRam,
            completedChunks: sentChunks,
            totalChunks: totalChunks,
            message: 'Writing RAM ($sentChunks/$totalChunks chunks)...',
          ),
        );
      }

      onProgress?.call(
        MvaveWriteProgress(
          stage: MvaveWriteStage.writingRam,
          completedChunks: 0,
          totalChunks: totalChunks,
          message: 'Writing RAM (0/$totalChunks chunks)...',
        ),
      );

      await _writeChunkedUnlocked(
        regionType: MvaveRegionType.usr,
        baseAddress: MvavePresetLayout.headerOffset,
        data: headerBytes,
        onChunkSent: reportChunk,
      );
      await _writeChunkedUnlocked(
        regionType: MvaveRegionType.usr,
        baseAddress: MvavePresetLayout.irBlockOffset,
        data: irBlockBytes,
        onChunkSent: reportChunk,
      );

      onProgress?.call(
        MvaveWriteProgress(
          stage: MvaveWriteStage.refreshing,
          completedChunks: sentChunks,
          totalChunks: totalChunks,
          message: 'Refreshing (mode 1)...',
        ),
      );
      await _writeChunkedUnlocked(
        regionType: MvaveRegionType.usr,
        baseAddress: MvaveAddress.refresh,
        data: Uint8List.fromList(<int>[MvaveRefreshMode.ir]),
      );

      onProgress?.call(
        MvaveWriteProgress(
          stage: MvaveWriteStage.savingToFlash,
          completedChunks: sentChunks,
          totalChunks: totalChunks,
          message: 'Saving Slot ${formatDisplaySlot(wireSlot)} to flash...',
        ),
      );
      await _writeChunkedUnlocked(
        regionType: MvaveRegionType.usr,
        baseAddress: MvaveAddress.saveBase + wireSlot,
        data: Uint8List.fromList(const <int>[0x00]),
      );

      if (saveSettleDelay > Duration.zero) {
        await Future<void>.delayed(saveSettleDelay);
      }

      onProgress?.call(
        MvaveWriteProgress(
          stage: MvaveWriteStage.verifyingFlash,
          completedChunks: sentChunks,
          totalChunks: totalChunks,
          message: 'Verifying flash read-back...',
        ),
      );
      final verification = await _verifyRawFlashSlotUnlocked(
        wireSlot: wireSlot,
        expected: expected,
      );
      stopwatch.stop();

      if (verification.isVerified) {
        _logger.info(
          LogCategory.midi,
          'Uploaded IR and verified M-Vave slot '
          '${formatDisplaySlot(wireSlot)} (wire $wireSlot, '
          'name="${expected.name}", '
          'cab_on=0x${_hexByte(expected.cabOnRaw)}, '
          'vol=${expected.volume}, '
          '${sentChunks} chunks, ${stopwatch.elapsedMilliseconds} ms).',
        );
      } else {
        _logger.error(
          LogCategory.midi,
          'Post-save verification mismatch on M-Vave slot '
          '${formatDisplaySlot(wireSlot)} (wire $wireSlot): '
          '${verification.mismatches.map((m) => m.region).join(', ')} '
          '(${stopwatch.elapsedMilliseconds} ms).',
        );
      }

      return MvaveWriteResult(
        wireSlot: wireSlot,
        writtenPreset: expected,
        verification: verification,
        ramChunksWritten: sentChunks,
        appliedRefreshModes: const <int>[MvaveRefreshMode.ir],
        elapsed: stopwatch.elapsed,
      );
    });
  }

  /// Restores a **single** slot ([wireSlot], `0..31`) from a verified local
  /// 32-slot backup directory and verifies the result via raw-flash read-back.
  ///
  /// Writes only to the RAM working copy (`0x0000..0x1FFF`), applies
  /// `Refresh(1)` (plus `Refresh(2)` ONLY if the 40-byte EQ block differs from
  /// the live working copy), persists via `Save(wireSlot)`, and verifies every
  /// region on flash (including `cab_on = 0xFF`). Never writes to `0x7xxxxxxx`.
  Future<MvaveWriteResult> restoreSlotFromBackup({
    required int wireSlot,
    Directory? backupDirectory,
    MvaveBackupReceipt? backupReceipt,
    MvaveBackupService? backupService,
    MvaveWriteProgressCallback? onProgress,
  }) {
    validateWireSlotIndex(wireSlot);
    final service = backupService ?? _backupService;
    if (service == null) {
      throw const MvaveBackupRequiredException(
        'No MvaveBackupService configured to restore from a verified backup.',
      );
    }

    return _serialized(() async {
      final stopwatch = Stopwatch()..start();
      await _assertBackupGateUnlocked(
        backupReceipt: backupReceipt,
        backupService: service,
      );

      final effectiveReceipt = backupReceipt ?? _sessionBackupReceipt!;
      final dir = backupDirectory ?? Directory(effectiveReceipt.backupDirectoryPath);
      final loadedSlot = await service.readVerifiedSlot(
        dir,
        wireSlot,
        validatePresetMagic: true,
      );

      if (_lastQueriedDeviceName != null &&
          loadedSlot.deviceName != null &&
          loadedSlot.deviceName != _lastQueriedDeviceName) {
        throw MvaveBackupRequiredException(
          'Refusing restore: backup is for "${loadedSlot.deviceName}", '
          'connected device is "$_lastQueriedDeviceName".',
        );
      }

      final expected = loadedSlot.preset;

      final active = await _readActiveSlotUnlocked();
      if (active.wireIndex != wireSlot) {
        onProgress?.call(
          MvaveWriteProgress(
            stage: MvaveWriteStage.selectingSlot,
            completedChunks: 0,
            totalChunks: 0,
            message: 'Selecting Slot ${formatDisplaySlot(wireSlot)}...',
          ),
        );
        await _selectSlotUnlocked(wireSlot, verifyReadback: true);
      }

      onProgress?.call(
        const MvaveWriteProgress(
          stage: MvaveWriteStage.readingBaseline,
          completedChunks: 0,
          totalChunks: 0,
          message: 'Reading current slot working copy...',
        ),
      );
      final currentRaw = await _readWorkingCopyRangeUnlocked(
        0,
        MvavePresetLayout.presetLength,
        chunkSize: readChunkSize,
      );
      final currentBlock = MvavePresetBlock.parse(currentRaw, validateMagic: true);

      final eqDiffers = !_bytesEqual(currentBlock.eqBytes, expected.eqBytes);
      final padding1Differs =
          !_bytesEqual(currentBlock.padding1, expected.padding1);
      final padding2Differs =
          !_bytesEqual(currentBlock.padding2, expected.padding2);

      final headerBytes = expected.headerBytes;
      final irBlockBytes = expected.irBlockBytes;
      final totalChunks = _countWriteChunks(headerBytes.length) +
          _countWriteChunks(irBlockBytes.length) +
          (eqDiffers ? _countWriteChunks(expected.eqBytes.length) : 0) +
          (padding1Differs ? _countWriteChunks(expected.padding1.length) : 0) +
          (padding2Differs ? _countWriteChunks(expected.padding2.length) : 0);

      int sentChunks = 0;
      void reportChunk(int _) {
        sentChunks++;
        onProgress?.call(
          MvaveWriteProgress(
            stage: MvaveWriteStage.writingRam,
            completedChunks: sentChunks,
            totalChunks: totalChunks,
            message: 'Writing RAM ($sentChunks/$totalChunks chunks)...',
          ),
        );
      }

      onProgress?.call(
        MvaveWriteProgress(
          stage: MvaveWriteStage.writingRam,
          completedChunks: 0,
          totalChunks: totalChunks,
          message: 'Writing RAM (0/$totalChunks chunks)...',
        ),
      );

      await _writeChunkedUnlocked(
        regionType: MvaveRegionType.usr,
        baseAddress: MvavePresetLayout.headerOffset,
        data: headerBytes,
        onChunkSent: reportChunk,
      );
      await _writeChunkedUnlocked(
        regionType: MvaveRegionType.usr,
        baseAddress: MvavePresetLayout.irBlockOffset,
        data: irBlockBytes,
        onChunkSent: reportChunk,
      );
      if (padding1Differs) {
        await _writeChunkedUnlocked(
          regionType: MvaveRegionType.usr,
          baseAddress: MvavePresetLayout.padding1Offset,
          data: expected.padding1,
          onChunkSent: reportChunk,
        );
      }
      if (eqDiffers) {
        await _writeChunkedUnlocked(
          regionType: MvaveRegionType.usr,
          baseAddress: MvavePresetLayout.eqOffset,
          data: expected.eqBytes,
          onChunkSent: reportChunk,
        );
      }
      if (padding2Differs) {
        await _writeChunkedUnlocked(
          regionType: MvaveRegionType.usr,
          baseAddress: MvavePresetLayout.padding2Offset,
          data: expected.padding2,
          onChunkSent: reportChunk,
        );
      }

      final refreshModes = <int>[MvaveRefreshMode.ir];
      if (eqDiffers) {
        refreshModes.add(MvaveRefreshMode.eq);
      }
      onProgress?.call(
        MvaveWriteProgress(
          stage: MvaveWriteStage.refreshing,
          completedChunks: sentChunks,
          totalChunks: totalChunks,
          message: eqDiffers
              ? 'Refreshing (modes 1 & 2)...'
              : 'Refreshing (mode 1)...',
        ),
      );
      for (final mode in refreshModes) {
        await _writeChunkedUnlocked(
          regionType: MvaveRegionType.usr,
          baseAddress: MvaveAddress.refresh,
          data: Uint8List.fromList(<int>[mode]),
        );
      }

      onProgress?.call(
        MvaveWriteProgress(
          stage: MvaveWriteStage.savingToFlash,
          completedChunks: sentChunks,
          totalChunks: totalChunks,
          message: 'Saving restored Slot ${formatDisplaySlot(wireSlot)} to flash...',
        ),
      );
      await _writeChunkedUnlocked(
        regionType: MvaveRegionType.usr,
        baseAddress: MvaveAddress.saveBase + wireSlot,
        data: Uint8List.fromList(const <int>[0x00]),
      );

      if (saveSettleDelay > Duration.zero) {
        await Future<void>.delayed(saveSettleDelay);
      }

      onProgress?.call(
        MvaveWriteProgress(
          stage: MvaveWriteStage.verifyingFlash,
          completedChunks: sentChunks,
          totalChunks: totalChunks,
          message: 'Verifying restored flash read-back...',
        ),
      );
      final verification = await _verifyRawFlashSlotUnlocked(
        wireSlot: wireSlot,
        expected: expected,
      );
      stopwatch.stop();

      if (verification.isVerified) {
        _logger.info(
          LogCategory.midi,
          'Restored and verified M-Vave slot ${formatDisplaySlot(wireSlot)} '
          '(wire $wireSlot, name="${expected.name}", '
          'cab_on=0x${_hexByte(expected.cabOnRaw)}, '
          'eqRefreshed=$eqDiffers, crc32=${loadedSlot.crc32}, '
          '${sentChunks} chunks, ${stopwatch.elapsedMilliseconds} ms).',
        );
      } else {
        _logger.error(
          LogCategory.midi,
          'Post-restore verification mismatch on M-Vave slot '
          '${formatDisplaySlot(wireSlot)} (wire $wireSlot): '
          '${verification.mismatches.map((m) => m.region).join(', ')} '
          '(${stopwatch.elapsedMilliseconds} ms).',
        );
      }

      return MvaveWriteResult(
        wireSlot: wireSlot,
        writtenPreset: expected,
        verification: verification,
        ramChunksWritten: sentChunks,
        appliedRefreshModes: List<int>.unmodifiable(refreshModes),
        elapsed: stopwatch.elapsed,
      );
    });
  }

  /// Writes a live 40-byte EQ block preview (`0x1C00..0x1C27`) to the active
  /// RAM working copy and applies `Refresh(2)`.
  ///
  /// When [eqOnRaw] is provided, also writes the 24-byte header (`0x0000`) built
  /// from [baselinePreset] (preserving `name`, `cab_on` including `0xFF`, and
  /// `"patch"` verbatim) and applies `Refresh(1)` because `eq_on` takes effect
  /// on `Refresh(1)` rather than `Refresh(2)`.
  ///
  /// Strictly non-persistent: never writes to flash (`0xF0000000 + slot`).
  /// Enforces the verified 32-slot backup gate BEFORE sending any MIDI frames.
  Future<void> previewEqInWorkingCopy({
    required int wireSlot,
    required MvaveEqBlock eqBlock,
    required MvavePresetBlock baselinePreset,
    int? eqOnRaw,
    MvaveBackupReceipt? backupReceipt,
    MvaveBackupService? backupService,
    bool verifyBackupOnDisk = false,
  }) {
    validateWireSlotIndex(wireSlot);
    if (eqOnRaw != null && (eqOnRaw < 0 || eqOnRaw > 0xFF)) {
      throw RangeError.range(eqOnRaw, 0, 0xFF, 'eqOnRaw');
    }

    return _serialized(() async {
      await _assertBackupGateUnlocked(
        backupReceipt: backupReceipt,
        backupService: backupService,
        verifyOnDisk: verifyBackupOnDisk,
      );

      final active = await _readActiveSlotUnlocked();
      if (active.wireIndex != wireSlot) {
        await _selectSlotUnlocked(wireSlot, verifyReadback: true);
      }

      await _writeChunkedUnlocked(
        regionType: MvaveRegionType.usr,
        baseAddress: MvavePresetLayout.eqOffset,
        data: eqBlock.rawBytes,
      );
      await _writeChunkedUnlocked(
        regionType: MvaveRegionType.usr,
        baseAddress: MvaveAddress.refresh,
        data: Uint8List.fromList(const <int>[MvaveRefreshMode.eq]),
      );

      if (eqOnRaw != null) {
        final rebuilt = baselinePreset.withEq(
          eqBlock: eqBlock,
          eqOnRaw: eqOnRaw,
        );
        await _writeChunkedUnlocked(
          regionType: MvaveRegionType.usr,
          baseAddress: MvavePresetLayout.headerOffset,
          data: rebuilt.headerBytes,
        );
        await _writeChunkedUnlocked(
          regionType: MvaveRegionType.usr,
          baseAddress: MvaveAddress.refresh,
          data: Uint8List.fromList(const <int>[MvaveRefreshMode.ir]),
        );
      }
    });
  }

  /// Persists the 40-byte EQ block (`0x1C00..0x1C27`) — and optional global
  /// `eq_on` (`0x0012`) — to flash slot [wireSlot] (`0..31`) while preserving
  /// ALL other preset bytes verbatim (including `0x1C15`, `cab_on` / `0xFF`,
  /// `volume`, 6,144-byte IR payload, and `0xFF` padding).
  ///
  /// Enforces the verified 32-slot backup gate, applies `Refresh(2)` (plus
  /// `Refresh(1)` if `eq_on` changed), persists via `Save`, and verifies all
  /// regions via read-only raw-flash read-back.
  Future<MvaveWriteResult> saveEqToSlot({
    required int wireSlot,
    required MvaveEqBlock eqBlock,
    int? eqOnRaw,
    MvavePresetBlock? baselinePreset,
    MvaveBackupReceipt? backupReceipt,
    MvaveBackupService? backupService,
    MvaveWriteProgressCallback? onProgress,
  }) {
    validateWireSlotIndex(wireSlot);
    if (eqOnRaw != null && (eqOnRaw < 0 || eqOnRaw > 0xFF)) {
      throw RangeError.range(eqOnRaw, 0, 0xFF, 'eqOnRaw');
    }

    return _serialized(() async {
      final stopwatch = Stopwatch()..start();
      await _assertBackupGateUnlocked(
        backupReceipt: backupReceipt,
        backupService: backupService,
      );

      final active = await _readActiveSlotUnlocked();
      if (active.wireIndex != wireSlot) {
        onProgress?.call(
          MvaveWriteProgress(
            stage: MvaveWriteStage.selectingSlot,
            completedChunks: 0,
            totalChunks: 0,
            message: 'Selecting Slot ${formatDisplaySlot(wireSlot)}...',
          ),
        );
        await _selectSlotUnlocked(wireSlot, verifyReadback: true);
      }

      final MvavePresetBlock baseline;
      if (baselinePreset != null) {
        baseline = baselinePreset;
      } else {
        onProgress?.call(
          const MvaveWriteProgress(
            stage: MvaveWriteStage.readingBaseline,
            completedChunks: 0,
            totalChunks: 0,
            message: 'Reading current slot working copy...',
          ),
        );
        final currentRaw = await _readWorkingCopyRangeUnlocked(
          0,
          MvavePresetLayout.presetLength,
          chunkSize: readChunkSize,
        );
        baseline = MvavePresetBlock.parse(currentRaw, validateMagic: true);
      }

      final expected = baseline.withEq(
        eqBlock: eqBlock,
        eqOnRaw: eqOnRaw,
      );
      final eqOnChanged = expected.eqOnRaw != baseline.eqOnRaw;
      final headerBytes = expected.headerBytes;
      final eqBytes = expected.eqBytes;
      final totalChunks = _countWriteChunks(headerBytes.length) +
          _countWriteChunks(eqBytes.length);
      int sentChunks = 0;

      void reportChunk(int _) {
        sentChunks++;
        onProgress?.call(
          MvaveWriteProgress(
            stage: MvaveWriteStage.writingRam,
            completedChunks: sentChunks,
            totalChunks: totalChunks,
            message: 'Writing EQ RAM ($sentChunks/$totalChunks chunks)...',
          ),
        );
      }

      onProgress?.call(
        MvaveWriteProgress(
          stage: MvaveWriteStage.writingRam,
          completedChunks: 0,
          totalChunks: totalChunks,
          message: 'Writing EQ RAM (0/$totalChunks chunks)...',
        ),
      );

      await _writeChunkedUnlocked(
        regionType: MvaveRegionType.usr,
        baseAddress: MvavePresetLayout.eqOffset,
        data: eqBytes,
        onChunkSent: reportChunk,
      );
      await _writeChunkedUnlocked(
        regionType: MvaveRegionType.usr,
        baseAddress: MvavePresetLayout.headerOffset,
        data: headerBytes,
        onChunkSent: reportChunk,
      );

      final refreshModes = <int>[
        MvaveRefreshMode.eq,
        if (eqOnChanged) MvaveRefreshMode.ir,
      ];
      onProgress?.call(
        MvaveWriteProgress(
          stage: MvaveWriteStage.refreshing,
          completedChunks: sentChunks,
          totalChunks: totalChunks,
          message: eqOnChanged
              ? 'Refreshing (modes 2 & 1)...'
              : 'Refreshing (mode 2)...',
        ),
      );
      for (final mode in refreshModes) {
        await _writeChunkedUnlocked(
          regionType: MvaveRegionType.usr,
          baseAddress: MvaveAddress.refresh,
          data: Uint8List.fromList(<int>[mode]),
        );
      }

      onProgress?.call(
        MvaveWriteProgress(
          stage: MvaveWriteStage.savingToFlash,
          completedChunks: sentChunks,
          totalChunks: totalChunks,
          message: 'Saving EQ to Slot ${formatDisplaySlot(wireSlot)} flash...',
        ),
      );
      await _writeChunkedUnlocked(
        regionType: MvaveRegionType.usr,
        baseAddress: MvaveAddress.saveBase + wireSlot,
        data: Uint8List.fromList(const <int>[0x00]),
      );

      if (saveSettleDelay > Duration.zero) {
        await Future<void>.delayed(saveSettleDelay);
      }

      onProgress?.call(
        MvaveWriteProgress(
          stage: MvaveWriteStage.verifyingFlash,
          completedChunks: sentChunks,
          totalChunks: totalChunks,
          message: 'Verifying EQ flash read-back...',
        ),
      );
      final verification = await _verifyRawFlashSlotUnlocked(
        wireSlot: wireSlot,
        expected: expected,
      );
      stopwatch.stop();

      if (verification.isVerified) {
        _logger.info(
          LogCategory.midi,
          'Saved and verified EQ on M-Vave slot ${formatDisplaySlot(wireSlot)} '
          '(wire $wireSlot, eq_on=0x${_hexByte(expected.eqOnRaw)}, '
          'reserved=0x${_hexByte(expected.eq.reservedByte)}, '
          'refresh=${refreshModes.join('+')}, '
          '${stopwatch.elapsedMilliseconds} ms).',
        );
      } else {
        _logger.error(
          LogCategory.midi,
          'Post-save EQ verification mismatch on M-Vave slot '
          '${formatDisplaySlot(wireSlot)} (wire $wireSlot): '
          '${verification.mismatches.map((m) => m.region).join(', ')} '
          '(${stopwatch.elapsedMilliseconds} ms).',
        );
      }

      return MvaveWriteResult(
        wireSlot: wireSlot,
        writtenPreset: expected,
        verification: verification,
        ramChunksWritten: sentChunks,
        appliedRefreshModes: List<int>.unmodifiable(refreshModes),
        elapsed: stopwatch.elapsed,
      );
    });
  }

  /// Guarded low-level SysEx send helper enforcing [MvaveSafetyGuard] so even
  /// direct protocol calls cannot transmit forbidden frames or arbitrary SysEx.
  Future<MvaveFrame> sendValidatedSysEx(
    Uint8List sysexMessage, {
    int? expectCommand,
  }) {
    MvaveSafetyGuard.validateOutgoingSysEx(sysexMessage);
    final rawFrame = unwrapMvaveSysEx(sysexMessage);
    return _serialized(
      () => _transactUnlocked(rawFrame, expectCommand: expectCommand),
    );
  }

  // -- Internal serialized primitives -----------------------------------------

  Future<T> _serialized<T>(Future<T> Function() action) {
    final prev = _serialQueue;
    final completer = Completer<void>();
    _serialQueue = completer.future;

    return prev.then((_) => action()).whenComplete(() {
      if (!completer.isCompleted) {
        completer.complete();
      }
    });
  }

  Future<void> _assertBackupGateUnlocked({
    MvaveBackupReceipt? backupReceipt,
    MvaveBackupService? backupService,
    bool verifyOnDisk = true,
  }) async {
    final receipt = backupReceipt ?? _sessionBackupReceipt;
    if (receipt == null || !receipt.isValid) {
      _logger.warn(
        LogCategory.midi,
        'Blocked persistent M-Vave Save: no verified 32-slot backup receipt.',
      );
      throw const MvaveBackupRequiredException(
        'Refusing persistent M-Vave flash Save: create or verify a complete '
        '32-slot local backup before saving to flash.',
      );
    }

    if (_lastQueriedDeviceName != null &&
        receipt.deviceName != null &&
        receipt.deviceName != _lastQueriedDeviceName) {
      throw MvaveBackupRequiredException(
        'Refusing persistent M-Vave flash Save: backup receipt is for '
        '"${receipt.deviceName}", connected device is "$_lastQueriedDeviceName".',
      );
    }

    if (!verifyOnDisk) {
      return;
    }

    final verifier = backupService ?? _backupService;
    if (verifier != null) {
      final check = await verifier.verifyBackup(
        Directory(receipt.backupDirectoryPath),
      );
      if (!check.isValid) {
        _logger.warn(
          LogCategory.midi,
          'Blocked persistent M-Vave Save: backup verification failed at '
          '"${receipt.backupDirectoryPath}".',
        );
        throw MvaveBackupRequiredException(
          'Refusing persistent M-Vave flash Save: backup integrity check '
          'failed (${check.issues.join('; ')}).',
        );
      }
    }
  }

  Future<MvaveDeviceInfo> _queryDeviceUnlocked() async {
    final reply = await _transactUnlocked(
      buildMvaveQueryFrame(),
      expectCommand: MvaveCommand.query,
    );
    if (reply is! MvaveQueryReplyFrame) {
      throw MvaveDeviceException(
        'Unexpected reply cmd 0x${reply.command.toRadixString(16)} to 0x11 query.',
      );
    }
    _lastQueriedDeviceName = reply.deviceName;
    return MvaveDeviceInfo(name: reply.deviceName, restBytes: reply.rest);
  }

  Future<MvaveSlotSelection> _readActiveSlotUnlocked() async {
    final bytes = await _readSingleUnlocked(
      regionType: MvaveRegionType.dev,
      address: MvaveAddress.activeSlot,
      length: 1,
    );
    if (bytes.length != 1 || bytes[0] >= MvavePresetLayout.slotCount) {
      throw MvaveDeviceException(
        'Device reported invalid active slot payload: $bytes.',
      );
    }
    return MvaveSlotSelection(wireIndex: bytes[0]);
  }

  Future<Uint8List> _readNameTableRawUnlocked() async {
    final bytes = await _readSingleUnlocked(
      regionType: MvaveRegionType.usr,
      address: MvaveAddress.nameTable,
      length: MvavePresetLayout.nameTableLength,
    );
    if (bytes.length != MvavePresetLayout.nameTableLength) {
      throw MvaveDeviceException(
        'Name table read returned ${bytes.length} bytes '
        '(expected ${MvavePresetLayout.nameTableLength}).',
      );
    }
    return bytes;
  }

  Future<Uint8List> _readWorkingCopyRangeUnlocked(
    int address,
    int length, {
    required int chunkSize,
  }) async {
    if (address < 0 ||
        length <= 0 ||
        address + length > MvavePresetLayout.presetLength) {
      throw MvaveSafetyException(
        'Refusing working-copy read outside 0..8191 '
        '(addr=0x${address.toRadixString(16)}, len=$length).',
      );
    }
    return _readChunkedUnlocked(
      regionType: MvaveRegionType.usr,
      baseAddress: address,
      totalLength: length,
      chunkSize: chunkSize,
    );
  }

  Future<Uint8List> _readRawFlashSlotUnlocked(
    int wireSlot, {
    required int chunkSize,
  }) {
    final addr =
        MvaveAddress.rawFlashBase + wireSlot * MvavePresetLayout.presetLength;
    return _readChunkedUnlocked(
      regionType: MvaveRegionType.usr,
      baseAddress: addr,
      totalLength: MvavePresetLayout.presetLength,
      chunkSize: chunkSize,
    );
  }

  Future<void> _selectSlotUnlocked(
    int wireSlot, {
    required bool verifyReadback,
  }) async {
    await _writeChunkedUnlocked(
      regionType: MvaveRegionType.dev,
      baseAddress: MvaveAddress.selectBase + wireSlot,
      data: Uint8List.fromList(<int>[wireSlot]),
    );
    if (selectSettleDelay > Duration.zero) {
      await Future<void>.delayed(selectSettleDelay);
    }
    if (verifyReadback) {
      final active = await _readActiveSlotUnlocked();
      if (active.wireIndex != wireSlot) {
        throw MvaveDeviceException(
          'Selected slot ${formatDisplaySlot(wireSlot)} but device reported '
          '${active.displayLabel}.',
        );
      }
    }
  }

  Future<MvavePresetBlock> _stageIrInWorkingCopyUnlocked({
    required List<double> normalizedSamples,
    String? name,
    int? cabOnRawOverride,
    required bool verifyReadback,
  }) async {
    final currentRaw = await _readWorkingCopyRangeUnlocked(
      0,
      MvavePresetLayout.presetLength,
      chunkSize: readChunkSize,
    );
    final currentBlock = MvavePresetBlock.parse(currentRaw, validateMagic: true);
    final rebuilt = currentBlock.withIrSamplesNormalized(
      normalizedSamples,
      name: name,
      cabOnRaw: cabOnRawOverride,
    );

    // Write the 6,164-byte IR block (0x0018..0x182B), which preserves the
    // existing CAB header + volume byte at 0x002B verbatim.
    await _writeChunkedUnlocked(
      regionType: MvaveRegionType.usr,
      baseAddress: MvavePresetLayout.irBlockOffset,
      data: rebuilt.irBlockBytes,
    );

    // Write 24-byte header if name or cab_on changed.
    if (name != null || cabOnRawOverride != null) {
      await _writeChunkedUnlocked(
        regionType: MvaveRegionType.usr,
        baseAddress: MvavePresetLayout.headerOffset,
        data: rebuilt.headerBytes,
      );
    }

    // Apply IR + cab_on + eq_on via Refresh(1).
    await _writeChunkedUnlocked(
      regionType: MvaveRegionType.usr,
      baseAddress: MvaveAddress.refresh,
      data: Uint8List.fromList(<int>[MvaveRefreshMode.ir]),
    );

    if (verifyReadback) {
      final readback = await _readWorkingCopyRangeUnlocked(
        0,
        MvavePresetLayout.presetLength,
        chunkSize: readChunkSize,
      );
      if (!_bytesEqual(readback, rebuilt.rawBytes)) {
        throw const MvaveDeviceException(
          'Working-copy readback mismatch after staging IR.',
        );
      }
    }

    return rebuilt;
  }

  Future<MvavePresetBlock> _saveCurrentlyActiveSlotUnlocked({
    required int wireSlot,
    String? name,
    required bool verifyReadback,
  }) async {
    final workingRaw = await _readWorkingCopyRangeUnlocked(
      0,
      MvavePresetLayout.presetLength,
      chunkSize: readChunkSize,
    );
    var workingBlock = MvavePresetBlock.parse(workingRaw, validateMagic: true);
    if (name != null) {
      workingBlock = workingBlock.withHeader(name: name);
    }

    // Write the 24-byte header before Save (matching official app & reference).
    await _writeChunkedUnlocked(
      regionType: MvaveRegionType.usr,
      baseAddress: MvavePresetLayout.headerOffset,
      data: workingBlock.headerBytes,
    );

    // Persistent Save command: type 5, 0xF0000000 + wireSlot, data [0x00].
    await _writeChunkedUnlocked(
      regionType: MvaveRegionType.usr,
      baseAddress: MvaveAddress.saveBase + wireSlot,
      data: Uint8List.fromList(const <int>[0x00]),
    );

    if (saveSettleDelay > Duration.zero) {
      await Future<void>.delayed(saveSettleDelay);
    }

    if (verifyReadback) {
      final verification = await _verifyRawFlashSlotUnlocked(
        wireSlot: wireSlot,
        expected: workingBlock,
      );
      if (!verification.isVerified) {
        throw MvaveDeviceException(verification.describeSummary());
      }
    }

    return workingBlock;
  }

  /// Reads back [wireSlot] strictly read-only from raw preset flash
  /// (`type 5`, `0x70000000 + wireSlot * 8192`) and the 544-byte name table,
  /// comparing every region against [expected] without dumping raw IR bytes.
  Future<MvaveVerificationResult> _verifyRawFlashSlotUnlocked({
    required int wireSlot,
    required MvavePresetBlock expected,
  }) async {
    final passedRegions = <String>[];
    final mismatches = <MvaveVerificationMismatch>[];

    final flashBytes = await _readRawFlashSlotUnlocked(
      wireSlot,
      chunkSize: readChunkSize,
    );
    if (flashBytes.length != MvavePresetLayout.presetLength) {
      mismatches.add(
        MvaveVerificationMismatch(
          region: 'length',
          detail:
              'expected ${MvavePresetLayout.presetLength} B, got ${flashBytes.length} B',
        ),
      );
      return MvaveVerificationResult(
        wireSlot: wireSlot,
        passedRegions: List<String>.unmodifiable(passedRegions),
        mismatches: List<MvaveVerificationMismatch>.unmodifiable(mismatches),
        readbackRawBytes: flashBytes,
      );
    }
    passedRegions.add('length');

    final expectedBytes = expected.rawBytes;

    // Magic markers ("patch" at 19..23 and "CAB\0" at 24..27).
    final hasPatch = _matchesSlice(
      flashBytes,
      MvavePresetLayout.patchMagicOffset,
      MvavePresetLayout.patchMagic,
    );
    final hasCab = _matchesSlice(
      flashBytes,
      MvavePresetLayout.irBlockOffset,
      MvavePresetLayout.cabMagic,
    );
    if (!hasPatch || !hasCab) {
      final missing = <String>[
        if (!hasPatch) '"patch" (0x0013)',
        if (!hasCab) '"CAB\\0" (0x0018)',
      ];
      mismatches.add(
        MvaveVerificationMismatch(
          region: 'magic',
          detail: 'missing magic marker(s): ${missing.join(', ')}',
        ),
      );
    } else {
      passedRegions.add('magic');
    }

    // 17-byte name field (0x0000..0x0010).
    if (_rangesEqual(flashBytes, expectedBytes, 0, MvavePresetLayout.nameStride)) {
      passedRegions.add('name');
    } else {
      final actualName = decodeMvaveNameField(
            Uint8List.sublistView(flashBytes, 0, MvavePresetLayout.nameStride),
          ) ??
          '';
      mismatches.add(
        MvaveVerificationMismatch(
          region: 'name',
          detail: 'expected "${expected.name}", got "$actualName"',
        ),
      );
    }

    // cab_on raw byte (0x0011).
    final actualCabOn = flashBytes[MvavePresetLayout.cabOnOffset];
    if (actualCabOn == expected.cabOnRaw) {
      passedRegions.add('cab_on');
    } else {
      mismatches.add(
        MvaveVerificationMismatch(
          region: 'cab_on',
          detail:
              'expected 0x${_hexByte(expected.cabOnRaw)}, got 0x${_hexByte(actualCabOn)}',
        ),
      );
    }

    // eq_on raw byte (0x0012).
    final actualEqOn = flashBytes[MvavePresetLayout.eqOnOffset];
    if (actualEqOn == expected.eqOnRaw) {
      passedRegions.add('eq_on');
    } else {
      mismatches.add(
        MvaveVerificationMismatch(
          region: 'eq_on',
          detail:
              'expected 0x${_hexByte(expected.eqOnRaw)}, got 0x${_hexByte(actualEqOn)}',
        ),
      );
    }

    // CAB header & volume (0x001C..0x002B).
    final cabHeaderLen =
        MvavePresetLayout.irSamplesOffset - MvavePresetLayout.cabNameOffset;
    if (_rangesEqual(
      flashBytes,
      expectedBytes,
      MvavePresetLayout.cabNameOffset,
      cabHeaderLen,
    )) {
      passedRegions.add('cab_header_volume');
    } else {
      final actualVol = flashBytes[MvavePresetLayout.volumeOffset];
      final volNote = actualVol != expected.volume
          ? 'volume expected ${expected.volume}, got $actualVol'
          : _describeRangeDiff(
              flashBytes,
              expectedBytes,
              MvavePresetLayout.cabNameOffset,
              cabHeaderLen,
            );
      mismatches.add(
        MvaveVerificationMismatch(
          region: 'cab_header_volume',
          detail: volNote,
        ),
      );
    }

    // 6,144-byte IR payload (0x002C..0x182B).
    if (_rangesEqual(
      flashBytes,
      expectedBytes,
      MvavePresetLayout.irSamplesOffset,
      MvavePresetLayout.irByteLength,
    )) {
      passedRegions.add('ir_payload');
    } else {
      mismatches.add(
        MvaveVerificationMismatch(
          region: 'ir_payload',
          detail: _describeRangeDiff(
            flashBytes,
            expectedBytes,
            MvavePresetLayout.irSamplesOffset,
            MvavePresetLayout.irByteLength,
          ),
        ),
      );
    }

    // Padding 1 (0x182C..0x1BFF, 980 B).
    if (_rangesEqual(
      flashBytes,
      expectedBytes,
      MvavePresetLayout.padding1Offset,
      MvavePresetLayout.padding1Length,
    )) {
      passedRegions.add('padding_1');
    } else {
      mismatches.add(
        MvaveVerificationMismatch(
          region: 'padding_1',
          detail: _describeRangeDiff(
            flashBytes,
            expectedBytes,
            MvavePresetLayout.padding1Offset,
            MvavePresetLayout.padding1Length,
          ),
        ),
      );
    }

    // 40-byte EQ block (0x1C00..0x1C27).
    if (_rangesEqual(
      flashBytes,
      expectedBytes,
      MvavePresetLayout.eqOffset,
      MvavePresetLayout.eqLength,
    )) {
      passedRegions.add('eq_block');
    } else {
      mismatches.add(
        MvaveVerificationMismatch(
          region: 'eq_block',
          detail: _describeRangeDiff(
            flashBytes,
            expectedBytes,
            MvavePresetLayout.eqOffset,
            MvavePresetLayout.eqLength,
          ),
        ),
      );
    }

    // Padding 2 (0x1C28..0x1FFF, 984 B).
    if (_rangesEqual(
      flashBytes,
      expectedBytes,
      MvavePresetLayout.padding2Offset,
      MvavePresetLayout.padding2Length,
    )) {
      passedRegions.add('padding_2');
    } else {
      mismatches.add(
        MvaveVerificationMismatch(
          region: 'padding_2',
          detail: _describeRangeDiff(
            flashBytes,
            expectedBytes,
            MvavePresetLayout.padding2Offset,
            MvavePresetLayout.padding2Length,
          ),
        ),
      );
    }

    // 544-byte name table entry check.
    final names = parseMvaveNameTable(await _readNameTableRawUnlocked());
    final expectedName = expected.name.isEmpty ? null : expected.name;
    if (names[wireSlot] == expectedName) {
      passedRegions.add('name_table');
    } else {
      mismatches.add(
        MvaveVerificationMismatch(
          region: 'name_table',
          detail: 'expected "${expectedName ?? ''}", got "${names[wireSlot] ?? ''}"',
        ),
      );
    }

    final parsedPreset = (hasPatch && hasCab)
        ? MvavePresetBlock.parse(flashBytes, validateMagic: true)
        : null;

    return MvaveVerificationResult(
      wireSlot: wireSlot,
      passedRegions: List<String>.unmodifiable(passedRegions),
      mismatches: List<MvaveVerificationMismatch>.unmodifiable(mismatches),
      readbackRawBytes: flashBytes,
      readbackPreset: parsedPreset,
    );
  }

  Future<Uint8List> _readSingleUnlocked({
    required int regionType,
    required int address,
    required int length,
  }) async {
    final request = buildMvaveReadFrame(
      regionType: regionType,
      address: address,
      length: length,
    );
    final reply = await _transactUnlocked(
      request,
      expectCommand: MvaveCommand.read,
      acceptErrorAck: true,
    );
    if (reply is MvaveAckFrame) {
      throw MvaveDeviceException(
        'Device rejected READ (type=$regionType, '
        'addr=0x${address.toRadixString(16)}, len=$length) with ACK status '
        '${reply.status}.',
      );
    }
    if (reply is! MvaveReadResponseFrame) {
      throw MvaveDeviceException(
        'Unexpected reply cmd 0x${reply.command.toRadixString(16)} to READ.',
      );
    }
    if (reply.regionType != regionType ||
        reply.address != address ||
        reply.length != length) {
      throw MvaveDeviceException(
        'READ echo mismatch: expected type=$regionType '
        'addr=0x${address.toRadixString(16)} len=$length, got '
        'type=${reply.regionType} addr=0x${reply.address.toRadixString(16)} '
        'len=${reply.length}.',
      );
    }
    return reply.data;
  }

  Future<Uint8List> _readChunkedUnlocked({
    required int regionType,
    required int baseAddress,
    required int totalLength,
    required int chunkSize,
  }) async {
    final out = Uint8List(totalLength);
    int offset = 0;
    for (final chunk in iterMvaveReadChunks(
      baseAddress,
      totalLength,
      chunkSize: chunkSize,
    )) {
      final part = await _readSingleUnlocked(
        regionType: regionType,
        address: chunk.address,
        length: chunk.length,
      );
      out.setRange(offset, offset + part.length, part);
      offset += part.length;
    }
    return out;
  }

  Future<int> _writeChunkedUnlocked({
    required int regionType,
    required int baseAddress,
    required Uint8List data,
    void Function(int sentChunkCount)? onChunkSent,
  }) async {
    int count = 0;
    for (final chunk in iterMvaveWriteChunks(
      baseAddress,
      data,
      chunkSize: MvaveAddress.writeChunkSize,
    )) {
      final request = buildMvaveWriteFrame(
        regionType: regionType,
        address: chunk.address,
        data: chunk.chunk,
      );
      final reply = await _transactUnlocked(
        request,
        expectCommand: MvaveCommand.ack,
      );
      if (reply is! MvaveAckFrame || !reply.isOk) {
        final status = reply is MvaveAckFrame ? reply.status : null;
        throw MvaveDeviceException(
          'Device rejected WRITE (type=$regionType, '
          'addr=0x${chunk.address.toRadixString(16)}, len=${chunk.chunk.length}) '
          'with status=$status.',
        );
      }
      count++;
      onChunkSent?.call(count);
    }
    return count;
  }

  Future<MvaveFrame> _transactUnlocked(
    Uint8List rawRequest, {
    int? expectCommand,
    bool acceptErrorAck = false,
  }) async {
    if (!_transport.isOpen) {
      throw const MvaveMidiException('MIDI transport is not open.');
    }
    // Enforce hard safety guard on both raw frame and wrapped SysEx.
    final wireSysEx = wrapMvaveSysEx(rawRequest);
    MvaveSafetyGuard.validateOutgoingSysEx(wireSysEx);

    await _transport.sendSysEx(wireSysEx);

    final deadline = DateTime.now().add(commandTimeout);
    int skipped = 0;
    while (true) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        throw MvaveTimeoutException(
          'Timed out waiting for reply to cmd 0x${rawRequest[2].toRadixString(16)}.',
        );
      }

      final incoming = await _transport.receiveSysEx(timeout: remaining);

      final Uint8List unwrapped;
      try {
        unwrapped = unwrapMvaveSysEx(incoming);
      } on MvaveProtocolException catch (e) {
        if (e.isNonProtocolMessage) {
          skipped++;
          if (skipped > maxIgnoredNoiseMessages) {
            throw MvaveTimeoutException(
              'Exceeded $maxIgnoredNoiseMessages ignored non-protocol MIDI '
              'messages while waiting for reply.',
            );
          }
          continue;
        }
        rethrow;
      }

      final frame = parseMvaveFrame(unwrapped);
      if (expectCommand == null ||
          frame.command == expectCommand ||
          (acceptErrorAck && frame is MvaveAckFrame)) {
        return frame;
      }

      skipped++;
      if (skipped > maxIgnoredNoiseMessages) {
        throw MvaveDeviceException(
          'Received $skipped unexpected M-Vave frames while awaiting cmd '
          '0x${expectCommand.toRadixString(16)}.',
        );
      }
    }
  }
}

bool _bytesEqual(Uint8List a, Uint8List b) {
  if (a.length != b.length) {
    return false;
  }
  for (int i = 0; i < a.length; i++) {
    if (a[i] != b[i]) {
      return false;
    }
  }
  return true;
}

bool _rangesEqual(Uint8List a, Uint8List b, int offset, int length) {
  for (int i = 0; i < length; i++) {
    if (a[offset + i] != b[offset + i]) {
      return false;
    }
  }
  return true;
}

bool _matchesSlice(Uint8List data, int offset, List<int> expected) {
  if (offset + expected.length > data.length) {
    return false;
  }
  for (int i = 0; i < expected.length; i++) {
    if (data[offset + i] != expected[i]) {
      return false;
    }
  }
  return true;
}

String _describeRangeDiff(
  Uint8List actual,
  Uint8List expected,
  int offset,
  int length,
) {
  int count = 0;
  int firstOffset = -1;
  for (int i = 0; i < length; i++) {
    if (actual[offset + i] != expected[offset + i]) {
      if (firstOffset < 0) {
        firstOffset = offset + i;
      }
      count++;
    }
  }
  final hex = '0x${firstOffset.toRadixString(16).toUpperCase().padLeft(4, '0')}';
  return '$count byte(s) differ (first offset $hex)';
}

String _hexByte(int value) =>
    (value & 0xFF).toRadixString(16).toUpperCase().padLeft(2, '0');

int _countWriteChunks(int length) {
  if (length <= 0) return 0;
  return (length + MvaveAddress.writeChunkSize - 1) ~/
      MvaveAddress.writeChunkSize;
}

