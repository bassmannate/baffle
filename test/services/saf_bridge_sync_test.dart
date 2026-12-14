import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:baffle/dsp/ir_processor.dart';
import 'package:baffle/dsp/wav_codec.dart';
import 'package:baffle/models/device_profile.dart';
import 'package:baffle/models/ir_slot.dart';
import 'package:baffle/services/diagnostic_logger.dart';
import 'package:baffle/services/rig_bank_service.dart';
import 'package:baffle/services/saf_bridge.dart';
import 'package:baffle/services/usb_drive_service.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeSafDoc {
  _FakeSafDoc({
    required this.documentId,
    required this.name,
    required this.mimeType,
    required this.isDirectory,
    required this.bytes,
  });

  final String documentId;
  final String name;
  final String mimeType;
  final bool isDirectory;
  Uint8List bytes;
}

/// In-memory [SafBridge] fake for deterministic Android SAF unit & widget tests.
class FakeSafBridge extends SafBridge {
  FakeSafBridge({
    this.savedTree,
    this.nextPickResult,
    this.isReachable = true,
    List<String>? nextPickedAudioPaths,
  }) : nextPickedAudioPaths =
            List<String>.from(nextPickedAudioPaths ?? const <String>[]);

  SafTreeInfo? savedTree;
  SafTreeInfo? nextPickResult;
  bool isReachable;
  List<String> nextPickedAudioPaths;

  int _docSeq = 0;
  final Map<String, _FakeSafDoc> _rootDocs = <String, _FakeSafDoc>{};
  final Map<String, Uint8List> backupFiles = <String, Uint8List>{};

  int pickTreeCalls = 0;
  int clearTreeCalls = 0;
  int pickAudioCalls = 0;
  final List<String> deletedNames = <String>[];
  final List<String> writtenNames = <String>[];
  final List<String> archivedBackupNames = <String>[];

  String seedFile(
    String name,
    Uint8List bytes, {
    String mimeType = 'audio/wav',
  }) {
    final docId = 'doc_${++_docSeq}';
    _rootDocs[docId] = _FakeSafDoc(
      documentId: docId,
      name: name,
      mimeType: mimeType,
      isDirectory: false,
      bytes: Uint8List.fromList(bytes),
    );
    return docId;
  }

  String seedDirectory(String name) {
    final docId = 'dir_${++_docSeq}';
    _rootDocs[docId] = _FakeSafDoc(
      documentId: docId,
      name: name,
      mimeType: 'vnd.android.document/directory',
      isDirectory: true,
      bytes: Uint8List(0),
    );
    return docId;
  }

  Uint8List? readRootFileByName(String name) {
    for (final doc in _rootDocs.values) {
      if (!doc.isDirectory && doc.name == name) {
        return doc.bytes;
      }
    }
    return null;
  }

  bool hasRootEntry(String name) {
    return _rootDocs.values.any((d) => d.name == name);
  }

  void _ensureReachable(String treeUri) {
    if (!isReachable || savedTree == null || savedTree!.uri != treeUri) {
      throw SafException(
        'SAF volume disconnected or permission revoked.',
        code: 'SAF_PERMISSION_DENIED',
        uri: treeUri,
      );
    }
  }

  @override
  Future<SafTreeInfo?> pickSafTreeDirectory() async {
    pickTreeCalls++;
    if (nextPickResult == null) {
      return null;
    }
    savedTree = nextPickResult;
    isReachable = nextPickResult!.connected;
    return savedTree;
  }

  @override
  Future<SafTreeInfo?> getSavedSafTreeDirectory() async {
    if (savedTree == null) {
      return null;
    }
    return savedTree!.copyWith(connected: isReachable);
  }

  @override
  Future<void> clearSavedSafTreeDirectory() async {
    clearTreeCalls++;
    savedTree = null;
  }

  @override
  Future<List<SafDocumentEntry>> listSafTreeChildren(String treeUri) async {
    _ensureReachable(treeUri);
    return _rootDocs.values
        .map(
          (d) => SafDocumentEntry(
            documentId: d.documentId,
            name: d.name,
            mimeType: d.mimeType,
            size: d.bytes.length,
            isDirectory: d.isDirectory,
          ),
        )
        .toList();
  }

  @override
  Future<Uint8List> readSafDocumentBytes(
    String treeUri,
    String documentId,
  ) async {
    _ensureReachable(treeUri);
    final doc = _rootDocs[documentId];
    if (doc == null || doc.isDirectory) {
      throw SafException(
        'Document not found: $documentId',
        code: 'SAF_IO_ERROR',
        uri: treeUri,
      );
    }
    return Uint8List.fromList(doc.bytes);
  }

  @override
  Future<String?> writeSafDocumentBytes(
    String treeUri, {
    required String fileName,
    String mimeType = 'audio/wav',
    required Uint8List bytes,
  }) async {
    _ensureReachable(treeUri);
    writtenNames.add(fileName);

    String? existingId;
    for (final entry in _rootDocs.entries) {
      if (!entry.value.isDirectory &&
          entry.value.name.toLowerCase() == fileName.toLowerCase()) {
        existingId = entry.key;
        break;
      }
    }
    if (existingId != null) {
      _rootDocs.remove(existingId);
    }
    return seedFile(fileName, bytes, mimeType: mimeType);
  }

  @override
  Future<bool> deleteSafDocument(String treeUri, String documentId) async {
    _ensureReachable(treeUri);
    final removed = _rootDocs.remove(documentId);
    if (removed != null) {
      deletedNames.add(removed.name);
      return true;
    }
    return false;
  }

  @override
  Future<String?> archiveSafDocumentToBackup(
    String treeUri, {
    required String documentId,
    required String backupFileName,
  }) async {
    _ensureReachable(treeUri);
    final doc = _rootDocs[documentId];
    if (doc == null || doc.isDirectory) {
      throw SafException(
        'Source document not found for archive: $documentId',
        code: 'SAF_IO_ERROR',
        uri: treeUri,
      );
    }
    if (!_rootDocs.values
        .any((d) => d.isDirectory && d.name == '_baffle_backup')) {
      seedDirectory('_baffle_backup');
    }
    backupFiles[backupFileName] = Uint8List.fromList(doc.bytes);
    archivedBackupNames.add(backupFileName);
    _rootDocs.remove(documentId);
    return backupFileName;
  }

  @override
  Future<List<String>> pickAudioWavFiles({bool allowMultiple = true}) async {
    pickAudioCalls++;
    if (nextPickedAudioPaths.isEmpty) {
      return const <String>[];
    }
    return allowMultiple
        ? List<String>.from(nextPickedAudioPaths)
        : <String>[nextPickedAudioPaths.first];
  }
}

Uint8List _encodeSonicIrWav({double marker = 0.25}) {
  const encoder = WavEncoder();
  final samples = Float64List(1024);
  samples[0] = marker;
  samples[8] = -marker * 0.5;
  return encoder.encode(samples, sampleRate: 44100);
}

Uint8List _encode48kStereo16BitWav({int frames = 4096}) {
  const sampleRate = 48000;
  const channels = 2;
  const blockAlign = 4;
  final dataSize = frames * blockAlign;
  final out = Uint8List(44 + dataSize);
  final view = ByteData.sublistView(out);

  out.setRange(0, 4, ascii.encode('RIFF'));
  view.setUint32(4, 36 + dataSize, Endian.little);
  out.setRange(8, 12, ascii.encode('WAVE'));
  out.setRange(12, 16, ascii.encode('fmt '));
  view.setUint32(16, 16, Endian.little);
  view.setUint16(20, 1, Endian.little);
  view.setUint16(22, channels, Endian.little);
  view.setUint32(24, sampleRate, Endian.little);
  view.setUint32(28, sampleRate * blockAlign, Endian.little);
  view.setUint16(32, blockAlign, Endian.little);
  view.setUint16(34, 16, Endian.little);
  out.setRange(36, 40, ascii.encode('data'));
  view.setUint32(40, dataSize, Endian.little);

  for (int i = 0; i < frames; i++) {
    final s = 0.5 * math.sin(2.0 * math.pi * 440.0 * i / sampleRate);
    final v = (s * 32767).round().clamp(-32768, 32767);
    final off = 44 + i * blockAlign;
    view.setInt16(off, v, Endian.little);
    view.setInt16(off + 2, v, Endian.little);
  }
  return out;
}

void main() {
  const testTreeUri =
      'content://com.android.externalstorage.documents/tree/SONIC-IR%3A';

  group('Android SAF bridge & UsbDriveService integration', () {
    late Directory tempRoot;
    late Directory localIrDir;
    late DiagnosticLogger logger;
    late FakeSafBridge fakeSaf;
    late UsbDriveService service;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('baffle_saf_test_');
      localIrDir = await Directory('${tempRoot.path}/local_irs').create();
      logger = DiagnosticLogger(
        nowProvider: () => DateTime(2026, 12, 13, 16, 0, 0),
      );
      fakeSaf = FakeSafBridge(
        savedTree: const SafTreeInfo(
          uri: testTreeUri,
          displayName: 'SONICIR',
          connected: true,
        ),
        isReachable: true,
      );
      service = UsbDriveService(
        logger: logger,
        safBridge: fakeSaf,
        isAndroidOverride: true,
        nowProvider: () => DateTime(2026, 12, 13, 16, 15, 30),
      );
    });

    tearDown(() async {
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    test('detects persisted SAF drive and parses 01..11 slots, corrupt WAVs, displaced WAVs, and FILELIST', () async {
      fakeSaf
        ..seedFile('01 CleanTwin.wav', _encodeSonicIrWav(marker: 0.3))
        ..seedFile('02_CrunchPlexi.wav', _encodeSonicIrWav(marker: 0.6))
        ..seedFile('03 ZeroBroken.wav', Uint8List(0))
        ..seedFile(
          '04 BadHeader.wav',
          Uint8List.fromList(ascii.encode('NOT_A_WAV')),
        )
        ..seedFile('11 HighGain.WAV', _encodeSonicIrWav(marker: 0.8))
        ..seedFile('UnprefixedStray.wav', _encodeSonicIrWav())
        ..seedFile('12 OutOfRange.wav', _encodeSonicIrWav())
        ..seedFile('FILELIST', Uint8List.fromList(<int>[1, 2, 3]),
            mimeType: 'application/octet-stream')
        ..seedFile('FILELIST.DAT', Uint8List.fromList(<int>[4, 5]),
            mimeType: 'application/octet-stream')
        ..seedDirectory('.Trash-1000')
        ..seedDirectory('System Volume Information')
        ..seedDirectory('_baffle_backup');

      final drives = await service.detectUsbDrives();
      expect(drives, isNotEmpty);
      expect(drives.first.path, testTreeUri);
      expect(drives.first.isSaf, isTrue);
      expect(drives.first.looksLikeSonicIr, isTrue);
      expect(drives.first.label, contains('SONICIR'));

      final scan = await service.scanDrive(testTreeUri);
      expect(scan.slots.length, 11);
      expect(scan.slots[0].status, SlotStatus.onPedal);
      expect(scan.slots[0].displayName, 'CleanTwin');
      expect(scan.slots[0].existingFileSizeBytes, 3116);

      expect(scan.slots[1].status, SlotStatus.onPedal);
      expect(scan.slots[1].displayName, 'CrunchPlexi');

      expect(scan.slots[2].status, SlotStatus.corrupt);
      expect(scan.slots[2].existingFileSizeBytes, 0);
      expect(scan.slots[2].errorMessage, contains('0-byte'));

      expect(scan.slots[3].status, SlotStatus.corrupt);
      expect(scan.slots[3].errorMessage, contains('Invalid WAV'));

      expect(scan.slots[10].status, SlotStatus.onPedal);
      expect(scan.slots[10].displayName, 'HighGain');

      expect(
        scan.displacedRootWavs,
        unorderedEquals(<String>['UnprefixedStray.wav', '12 OutOfRange.wav']),
      );
      expect(
        scan.corruptFiles,
        unorderedEquals(<String>['03 ZeroBroken.wav', '04 BadHeader.wav']),
      );
      expect(
        scan.foundIndexFiles,
        unorderedEquals(<String>['FILELIST', 'FILELIST.DAT']),
      );
      expect(
        scan.ignoredEntries,
        containsAll(<String>[
          '.Trash-1000',
          'System Volume Information',
          '_baffle_backup',
        ]),
      );

      // Verify USB scan logging
      expect(
        logger.entries.any(
          (e) =>
              e.category == LogCategory.usb &&
              e.message.contains('Scanned SAF'),
        ),
        isTrue,
      );
    });

    test('syncToDrive over SAF archives displaced/replaced/corrupt WAVs to _baffle_backup/, swaps slots safely, writes 3116-byte WAVs, and deletes FILELIST', () async {
      fakeSaf
        ..seedFile('01 Alpha.wav', _encodeSonicIrWav(marker: 0.2))
        ..seedFile('02 Beta.wav', _encodeSonicIrWav(marker: 0.75))
        ..seedFile('03 Zero.wav', Uint8List(0))
        ..seedFile('04 OldSlot.wav', _encodeSonicIrWav(marker: 0.1))
        ..seedFile('StrayCab.wav', _encodeSonicIrWav())
        ..seedFile('FILELIST', Uint8List.fromList(ascii.encode('IDX')),
            mimeType: 'application/octet-stream')
        ..seedFile('FILELIST.BIN', Uint8List.fromList(<int>[9, 8]),
            mimeType: 'application/octet-stream');

      final localWavPath = '${localIrDir.path}/07 Mesa 4x12.wav';
      await File(localWavPath).writeAsBytes(_encode48kStereo16BitWav());

      final scan = await service.scanDrive(testTreeUri);
      final slots = List<IrSlot>.from(scan.slots);

      // Swap slot 1 (Alpha) and slot 2 (Beta)
      final s1 = slots[0];
      final s2 = slots[1];
      slots[0] = s2.copyWith(slotNumber: 1, status: SlotStatus.renamed);
      slots[1] = s1.copyWith(slotNumber: 2, status: SlotStatus.renamed);

      // Clear corrupt slot 3
      slots[2] = IrSlot.empty(3);

      // Replace slot 4 with local 48 kHz stereo WAV
      slots[3] = slots[3].copyWith(
        displayName: IrSlot.sanitizeFromFilePath(localWavPath),
        sourceFilePath: localWavPath,
        status: SlotStatus.pendingConvert,
        errorMessage: null,
      );

      final result = await service.syncToDrive(
        drivePath: testTreeUri,
        slots: slots,
        dspOptions: const IrProcessingOptions(
          normalizationMode: NormalizationMode.peak,
          targetPeakDbFs: -0.5,
          fadeOutSamples: 48,
        ),
      );

      expect(result.drivePath, testTreeUri);
      expect(result.syncedSlotCount, 3);
      expect(result.convertedCount, 1);
      expect(result.renamedCount, 2);
      expect(result.unchangedCount, 0);
      expect(result.backedUpFileCount, 3);
      expect(
        result.backedUpFiles,
        unorderedEquals(<String>['03 Zero.wav', '04 OldSlot.wav', 'StrayCab.wav']),
      );
      expect(result.backupDirectoryPath, '_baffle_backup/');
      expect(result.indexFileDeleted, isTrue);
      expect(
        result.deletedIndexFiles,
        unorderedEquals(<String>['FILELIST', 'FILELIST.BIN']),
      );
      expect(result.allVerified, isTrue);

      // Verify _baffle_backup received timestamped copies and originals are gone from root
      expect(
        fakeSaf.backupFiles.keys,
        unorderedEquals(<String>[
          '20261213_161530_03 Zero.wav',
          '20261213_161530_04 OldSlot.wav',
          '20261213_161530_StrayCab.wav',
        ]),
      );
      expect(fakeSaf.hasRootEntry('StrayCab.wav'), isFalse);
      expect(fakeSaf.hasRootEntry('03 Zero.wav'), isFalse);
      expect(fakeSaf.hasRootEntry('04 OldSlot.wav'), isFalse);
      expect(fakeSaf.hasRootEntry('FILELIST'), isFalse);
      expect(fakeSaf.hasRootEntry('FILELIST.BIN'), isFalse);

      // Verify written slot files & decoded WAV format
      const decoder = WavDecoder();
      final bytes1 = fakeSaf.readRootFileByName('01 Beta.wav');
      final bytes2 = fakeSaf.readRootFileByName('02 Alpha.wav');
      final bytes4 = fakeSaf.readRootFileByName('04 Mesa 4x12.wav');

      expect(bytes1, isNotNull);
      expect(bytes2, isNotNull);
      expect(bytes4, isNotNull);
      expect(bytes1!.length, 3116);
      expect(bytes2!.length, 3116);
      expect(bytes4!.length, 3116);

      expect(decoder.decode(bytes1).samples[0], closeTo(0.75, 1e-5));
      expect(decoder.decode(bytes2).samples[0], closeTo(0.2, 1e-5));

      final decoded4 = decoder.decode(bytes4);
      expect(decoded4.sampleRate, 44100);
      expect(decoded4.originalChannels, 1);
      expect(decoded4.originalBitDepth, 24);
      expect(decoded4.samples.length, 1024);

      // Verify SYNC diagnostic logs record backups, FILELIST deletions, and completion
      expect(
        logger.entries.any(
          (e) =>
              e.category == LogCategory.sync &&
              e.message.contains('Archived 3 SAF file(s)'),
        ),
        isTrue,
      );
      expect(
        logger.entries.any(
          (e) =>
              e.category == LogCategory.sync &&
              e.message.contains('Deleted SAF pedal index file(s)'),
        ),
        isTrue,
      );
      expect(
        logger.entries.any(
          (e) =>
              e.category == LogCategory.sync &&
              e.message.contains('SAF sync complete'),
        ),
        isTrue,
      );
    });

    test('handles disconnected/revoked SAF URI cleanly and logs diagnostics', () async {
      // Initial connected detection logs mount transition
      final connectedDrives = await service.detectUsbDrives();
      expect(connectedDrives.any((d) => d.path == testTreeUri), isTrue);

      // Simulate USB OTG unplugged or SAF permission revoked
      fakeSaf.isReachable = false;

      final afterDisconnect = await service.detectUsbDrives();
      expect(afterDisconnect.any((d) => d.path == testTreeUri), isFalse);
      expect(
        logger.entries.any(
          (e) =>
              e.category == LogCategory.usb &&
              e.severity == LogSeverity.warn &&
              e.message.contains('disconnected or permission was revoked'),
        ),
        isTrue,
      );

      // Attempting scanDrive against disconnected SAF URI fails cleanly & logs error
      await expectLater(
        service.scanDrive(testTreeUri),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        logger.entries.any(
          (e) =>
              e.category == LogCategory.usb &&
              e.severity == LogSeverity.error &&
              e.message.contains('SAF scan failed'),
        ),
        isTrue,
      );

      // Attempting syncToDrive against disconnected SAF URI fails cleanly & logs error
      final emptySlots = List<IrSlot>.generate(11, (i) => IrSlot.empty(i + 1));
      await expectLater(
        service.syncToDrive(drivePath: testTreeUri, slots: emptySlots),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        logger.entries.any(
          (e) =>
              e.category == LogCategory.sync &&
              e.severity == LogSeverity.error &&
              e.message.contains('SAF sync failed'),
        ),
        isTrue,
      );
    });

    test('aborts SAF sync before mutating drive when a pending local WAV is corrupt', () async {
      fakeSaf
        ..seedFile('01 Existing.wav', _encodeSonicIrWav())
        ..seedFile('FILELIST', Uint8List.fromList(<int>[1, 2]),
            mimeType: 'application/octet-stream');

      final badLocal = '${localIrDir.path}/CorruptLocal.wav';
      await File(badLocal).writeAsBytes(<int>[1, 2, 3, 4]);

      final scan = await service.scanDrive(testTreeUri);
      final slots = List<IrSlot>.from(scan.slots);
      slots[1] = IrSlot(
        slotNumber: 2,
        displayName: 'CorruptLocal',
        sourceFilePath: badLocal,
        status: SlotStatus.pendingConvert,
      );

      await expectLater(
        service.syncToDrive(drivePath: testTreeUri, slots: slots),
        throwsA(isA<FormatException>()),
      );

      expect(fakeSaf.hasRootEntry('FILELIST'), isTrue);
      expect(fakeSaf.hasRootEntry('01 Existing.wav'), isTrue);
      expect(fakeSaf.backupFiles, isEmpty);
    });

    test('pickWavFiles delegates to SafBridge.pickAudioWavFiles on Android and RigBankService saves from SAF slots', () async {
      final cachedPath = '${localIrDir.path}/05 BassCab.wav';
      await File(cachedPath).writeAsBytes(_encode48kStereo16BitWav());
      fakeSaf.nextPickedAudioPaths = <String>[cachedPath];

      final picked = await service.pickWavFiles(allowMultiple: true);
      expect(picked, <String>[cachedPath]);
      expect(fakeSaf.pickAudioCalls, 1);

      // Verify saving a Rig Bank directly from an active SAF pedal slot works
      fakeSaf.seedFile('01 PedalClean.wav', _encodeSonicIrWav(marker: 0.42));
      final scan = await service.scanDrive(testTreeUri);
      final bankRoot = await Directory('${tempRoot.path}/banks').create();
      final rigBankService = RigBankService(
        baseDirectoryOverride: bankRoot,
        logger: logger,
        safBridge: fakeSaf,
      );

      final saved = await rigBankService.saveBank(
        name: 'Android OTG Bank',
        slots: scan.slots,
        profile: DeviceProfile.sonicakeSonicIr,
        activeDrivePath: testTreeUri,
      );
      expect(saved.occupiedSlotCount, 1);

      final loaded = await rigBankService.loadBank(saved.id);
      expect(loaded.slots[0].displayName, 'PedalClean');
      expect(loaded.slots[0].sourceFilePath, isNotNull);
      expect(File(loaded.slots[0].sourceFilePath!).lengthSync(), 3116);
    });
  });
}

