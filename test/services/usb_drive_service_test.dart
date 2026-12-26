import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:baffle/dsp/ir_processor.dart';
import 'package:baffle/dsp/wav_codec.dart';
import 'package:baffle/models/device_profile.dart';
import 'package:baffle/models/ir_slot.dart';
import 'package:baffle/services/usb_drive_service.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _encodeTest16BitStereoWav({
  required int sampleRate,
  required int frames,
  double amplitude = 0.5,
}) {
  const channels = 2;
  const bitsPerSample = 16;
  const blockAlign = channels * (bitsPerSample ~/ 8);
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
  view.setUint16(34, bitsPerSample, Endian.little);
  out.setRange(36, 40, ascii.encode('data'));
  view.setUint32(40, dataSize, Endian.little);

  for (int i = 0; i < frames; i++) {
    final s = amplitude * math.sin(2.0 * math.pi * 440.0 * i / sampleRate);
    final intVal = (s * 32767).round().clamp(-32768, 32767);
    final offset = 44 + i * blockAlign;
    view.setInt16(offset, intVal, Endian.little);
    view.setInt16(offset + 2, intVal, Endian.little);
  }
  return out;
}

Uint8List _encodeSonicIrWav({double markerValue = 0.25}) {
  const encoder = WavEncoder();
  final samples = Float64List(1024);
  samples[0] = markerValue;
  samples[10] = -markerValue * 0.5;
  return encoder.encode(samples, sampleRate: 44100);
}

void main() {
  group('DeviceProfile', () {
    test('Sonicake SonicIR and M-Vave IR Box specs match hardware requirements', () {
      const sonicIr = DeviceProfile.sonicakeSonicIr;
      expect(sonicIr.sampleRate, 44100);
      expect(sonicIr.bitDepth, 24);
      expect(sonicIr.channels, 1);
      expect(sonicIr.sampleLength, 1024);
      expect(sonicIr.slotCount, 11);
      expect(sonicIr.expectedWavByteSize, 3116);
      expect(sonicIr.indexFilesToDelete, contains('FILELIST'));
      expect(sonicIr.supportsUsbMassStorage, isTrue);
      expect(sonicIr.supportsBakedToneShaping, isTrue);
      expect(sonicIr.hardwareCompanionToneControls, isFalse);
      expect(sonicIr.isHardwareVerified, isTrue);
      expect(sonicIr.comingSoon, isFalse);
      expect(sonicIr.formatSlotPrefix(1), '01 ');
      expect(sonicIr.formatSlotPrefix(11), '11 ');
      expect(sonicIr.formatTargetFileName(2, 'BassCab'), '02 BassCab.wav');

      const mvave = DeviceProfile.mvaveIrBox;
      expect(mvave.sampleRate, 44100);
      expect(mvave.bitDepth, 24);
      expect(mvave.channels, 1);
      expect(mvave.sampleLength, 2048);
      expect(mvave.slotCount, 32);
      expect(mvave.transport, DeviceTransport.usbMidi);
      expect(mvave.supportsUsbMidi, isTrue);
      expect(mvave.supportsUsbMassStorage, isFalse);
      expect(mvave.supportsBakedToneShaping, isTrue);
      expect(mvave.hardwareCompanionToneControls, isTrue);
      expect(mvave.isHardwareVerified, isFalse);
      expect(mvave.uiStatusBadge, 'USB-MIDI · Read, Backup & Safe Write');
      expect(mvave.verificationNote, contains('5C-2B'));
      expect(mvave.comingSoon, isFalse);
    });
  });

  group('IrSlot filename sanitization', () {
    test('strips illegal FAT32/exFAT characters and trims whitespace', () {
      expect(
        IrSlot.sanitizeDisplayName(r'  Mesa\ / : * ? " < > | 4x12  .wav '),
        'Mesa 4x12',
      );
      expect(
        IrSlot.sanitizeDisplayName('  Clean   Tone : V30*?.WAV  '),
        'Clean Tone V30',
      );
    });

    test('strips leading numeric prefixes while preserving amp/cab numbers', () {
      expect(IrSlot.sanitizeFromFilePath('/tmp/irs/05 BassCab.wav'), 'BassCab');
      expect(IrSlot.sanitizeFromFilePath(r'C:\IRs\12_Greenback.WAV'), 'Greenback');
      expect(IrSlot.sanitizeFromFilePath('/tmp/03-Celestion V30.wav'), 'Celestion V30');
      expect(IrSlot.sanitizeFromFilePath('/tmp/01 - Fender Twin.wav'), 'Fender Twin');
      expect(IrSlot.sanitizeFromFilePath('/tmp/4x12 V30.wav'), '4x12 V30');
      expect(IrSlot.sanitizeFromFilePath('/tmp/5150 Lead.wav'), '5150 Lead');
    });

    test('formats loaded "05 BassCab.wav" in slot 2 as "02 BassCab.wav"', () {
      final clean = IrSlot.sanitizeFromFilePath('/home/user/05 BassCab.wav');
      final slot2 = IrSlot(
        slotNumber: 2,
        displayName: clean,
        sourceFilePath: '/home/user/05 BassCab.wav',
        status: SlotStatus.pendingConvert,
      );
      expect(
        slot2.targetFileName(DeviceProfile.sonicakeSonicIr),
        '02 BassCab.wav',
      );
    });
  });

  group('UsbDriveService', () {
    late Directory tempRoot;
    late Directory driveDir;
    late Directory localIrDir;
    late UsbDriveService service;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('baffle_usb_test_');
      driveDir = await Directory('${tempRoot.path}/sonicir_drive').create();
      localIrDir = await Directory('${tempRoot.path}/local_irs').create();
      service = UsbDriveService(
        nowProvider: () => DateTime(2026, 12, 13, 14, 30, 45),
      );
    });

    tearDown(() async {
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    test('scanDrive maps 01..11 WAVs, ignores OS folders, flags 0-byte corrupt and displaced root WAVs', () async {
      // Valid pedal slots
      await File('${driveDir.path}/01 CleanTwin.wav')
          .writeAsBytes(_encodeSonicIrWav(markerValue: 0.3));
      await File('${driveDir.path}/11 HighGain.WAV')
          .writeAsBytes(_encodeSonicIrWav(markerValue: 0.7));

      // 0-byte corrupt slot & invalid header slot
      await File('${driveDir.path}/03 BrokenZero.wav').writeAsBytes(<int>[]);
      await File('${driveDir.path}/04 CorruptHdr.wav')
          .writeAsBytes(ascii.encode('NOT_A_WAV_FILE'));

      // Displaced / unprefixed / out-of-range root WAVs
      await File('${driveDir.path}/UnprefixedCab.wav')
          .writeAsBytes(_encodeSonicIrWav());
      await File('${driveDir.path}/12 TooHigh.wav')
          .writeAsBytes(_encodeSonicIrWav());
      await File('${driveDir.path}/00 TooLow.wav')
          .writeAsBytes(_encodeSonicIrWav());

      // FILELIST index cache file
      await File('${driveDir.path}/FILELIST').writeAsBytes(<int>[1, 2, 3, 4]);

      // OS / system directories that MUST be ignored even if they contain WAVs
      for (final sysDirName in <String>[
        '.Trash-1000',
        'System Volume Information',
        r'$RECYCLE.BIN',
        '.Spotlight-V100',
        '.fseventsd',
        '_baffle_backup',
      ]) {
        final sysDir = await Directory('${driveDir.path}/$sysDirName').create();
        await File('${sysDir.path}/02 Ignored.wav')
            .writeAsBytes(_encodeSonicIrWav());
      }

      final scan = await service.scanDrive(driveDir.path);

      expect(scan.slots.length, 11);
      expect(scan.slots[0].status, SlotStatus.onPedal);
      expect(scan.slots[0].displayName, 'CleanTwin');
      expect(scan.slots[0].existingFileSizeBytes, 3116);

      expect(scan.slots[1].status, SlotStatus.empty);

      expect(scan.slots[2].status, SlotStatus.corrupt);
      expect(scan.slots[2].existingFileSizeBytes, 0);
      expect(scan.slots[2].errorMessage, contains('0-byte'));

      expect(scan.slots[3].status, SlotStatus.corrupt);
      expect(scan.slots[3].errorMessage, contains('Invalid WAV'));

      expect(scan.slots[10].status, SlotStatus.onPedal);
      expect(scan.slots[10].displayName, 'HighGain');

      expect(
        scan.displacedRootWavs,
        unorderedEquals(<String>[
          'UnprefixedCab.wav',
          '12 TooHigh.wav',
          '00 TooLow.wav',
        ]),
      );
      expect(
        scan.corruptFiles,
        unorderedEquals(<String>['03 BrokenZero.wav', '04 CorruptHdr.wav']),
      );
      expect(scan.foundIndexFiles, <String>['FILELIST']);
      expect(
        scan.ignoredEntries,
        containsAll(<String>[
          '.Trash-1000',
          'System Volume Information',
          r'$RECYCLE.BIN',
          '.Spotlight-V100',
          '.fseventsd',
          '_baffle_backup',
        ]),
      );
    });

    test('syncToDrive archives displaced/replaced/corrupt WAVs, converts pending IRs to 3116 bytes, swaps safely, and deletes FILELIST', () async {
      // Initial pedal state
      await File('${driveDir.path}/01 Alpha.wav')
          .writeAsBytes(_encodeSonicIrWav(markerValue: 0.2));
      await File('${driveDir.path}/02 Beta.wav')
          .writeAsBytes(_encodeSonicIrWav(markerValue: 0.8));
      await File('${driveDir.path}/03 Corrupt.wav').writeAsBytes(<int>[]);
      await File('${driveDir.path}/04 Replaced.wav')
          .writeAsBytes(_encodeSonicIrWav(markerValue: 0.1));
      await File('${driveDir.path}/ExtraRoot.wav')
          .writeAsBytes(_encodeSonicIrWav());
      await File('${driveDir.path}/filelist').writeAsString('INDEX');

      // Local 48 kHz stereo 16-bit WAV to import into slot 4
      final localWavPath = '${localIrDir.path}/09 Mesa V30.wav';
      await File(localWavPath).writeAsBytes(
        _encodeTest16BitStereoWav(sampleRate: 48000, frames: 4096),
      );

      final scan = await service.scanDrive(driveDir.path);
      final slots = List<IrSlot>.from(scan.slots);

      // Swap slot 1 (Alpha) and slot 2 (Beta) to verify collision-free staging
      final oldSlot1 = slots[0];
      final oldSlot2 = slots[1];
      slots[0] = oldSlot2.copyWith(slotNumber: 1, status: SlotStatus.renamed);
      slots[1] = oldSlot1.copyWith(slotNumber: 2, status: SlotStatus.renamed);

      // Leave slot 3 corrupt cleared
      slots[2] = IrSlot.empty(3);

      // Replace slot 4 with local 48 kHz stereo WAV ("09 Mesa V30.wav" -> "04 Mesa V30.wav")
      slots[3] = slots[3].copyWith(
        displayName: IrSlot.sanitizeFromFilePath(localWavPath),
        sourceFilePath: localWavPath,
        status: SlotStatus.pendingConvert,
        errorMessage: null,
      );

      final syncResult = await service.syncToDrive(
        drivePath: driveDir.path,
        slots: slots,
        dspOptions: const IrProcessingOptions(
          normalizationMode: NormalizationMode.peak,
          targetPeakDbFs: -0.5,
          fadeOutSamples: 48,
        ),
      );

      expect(syncResult.syncedSlotCount, 3);
      expect(syncResult.convertedCount, 1);
      expect(syncResult.renamedCount, 2);
      expect(syncResult.unchangedCount, 0);
      expect(syncResult.backedUpFileCount, 3);
      expect(
        syncResult.backedUpFiles,
        unorderedEquals(<String>[
          '03 Corrupt.wav',
          '04 Replaced.wav',
          'ExtraRoot.wav',
        ]),
      );
      expect(syncResult.indexFileDeleted, isTrue);
      expect(syncResult.deletedIndexFiles, <String>['filelist']);
      expect(syncResult.allVerified, isTrue);

      // Verify backup directory contents
      final expectedBackupDir =
          Directory('${driveDir.path}/_baffle_backup/20261213_143045');
      expect(await expectedBackupDir.exists(), isTrue);
      expect(
        await File('${expectedBackupDir.path}/ExtraRoot.wav').exists(),
        isTrue,
      );
      expect(
        await File('${expectedBackupDir.path}/03 Corrupt.wav').exists(),
        isTrue,
      );
      expect(
        await File('${expectedBackupDir.path}/04 Replaced.wav').exists(),
        isTrue,
      );

      // Verify FILELIST deleted
      expect(await File('${driveDir.path}/filelist').exists(), isFalse);
      expect(await File('${driveDir.path}/ExtraRoot.wav').exists(), isFalse);

      // Verify swapped slots preserved exact payloads
      const decoder = WavDecoder();
      final slot1File = File('${driveDir.path}/01 Beta.wav');
      final slot2File = File('${driveDir.path}/02 Alpha.wav');
      final slot4File = File('${driveDir.path}/04 Mesa V30.wav');

      expect(await slot1File.exists(), isTrue);
      expect(await slot2File.exists(), isTrue);
      expect(await slot4File.exists(), isTrue);

      expect(await slot1File.length(), 3116);
      expect(await slot2File.length(), 3116);
      expect(await slot4File.length(), 3116);

      final decoded1 = decoder.decode(await slot1File.readAsBytes());
      final decoded2 = decoder.decode(await slot2File.readAsBytes());
      expect(decoded1.samples[0], closeTo(0.8, 1e-5));
      expect(decoded2.samples[0], closeTo(0.2, 1e-5));

      final decoded4 = decoder.decode(await slot4File.readAsBytes());
      expect(decoded4.sampleRate, 44100);
      expect(decoded4.originalChannels, 1);
      expect(decoded4.originalBitDepth, 24);
      expect(decoded4.samples.length, 1024);
    });

    test('syncToDrive does not create _baffle_backup when no files need archiving', () async {
      final localWavPath = '${localIrDir.path}/FreshCab.wav';
      await File(localWavPath).writeAsBytes(
        _encodeTest16BitStereoWav(sampleRate: 44100, frames: 2048),
      );

      final slots = List<IrSlot>.generate(11, (i) => IrSlot.empty(i + 1));
      slots[0] = IrSlot(
        slotNumber: 1,
        displayName: 'FreshCab',
        sourceFilePath: localWavPath,
        status: SlotStatus.pendingConvert,
      );

      final result = await service.syncToDrive(
        drivePath: driveDir.path,
        slots: slots,
      );

      expect(result.backedUpFileCount, 0);
      expect(result.backupDirectoryPath, isNull);
      expect(await Directory('${driveDir.path}/_baffle_backup').exists(), isFalse);
      expect(await File('${driveDir.path}/01 FreshCab.wav').length(), 3116);
    });

    test('syncToDrive aborts before modifying drive if a pending local WAV is corrupt', () async {
      await File('${driveDir.path}/01 Existing.wav')
          .writeAsBytes(_encodeSonicIrWav());
      await File('${driveDir.path}/FILELIST').writeAsString('INDEX');

      final badLocal = '${localIrDir.path}/Bad.wav';
      await File(badLocal).writeAsBytes(<int>[1, 2, 3, 4]);

      final scan = await service.scanDrive(driveDir.path);
      final slots = List<IrSlot>.from(scan.slots);
      slots[1] = IrSlot(
        slotNumber: 2,
        displayName: 'Bad',
        sourceFilePath: badLocal,
        status: SlotStatus.pendingConvert,
      );

      await expectLater(
        service.syncToDrive(drivePath: driveDir.path, slots: slots),
        throwsA(isA<FormatException>()),
      );

      expect(await File('${driveDir.path}/FILELIST').exists(), isTrue);
      expect(await File('${driveDir.path}/01 Existing.wav').exists(), isTrue);
      expect(await Directory('${driveDir.path}/_baffle_backup').exists(), isFalse);
    });

    test('parseLinuxProcMounts filters removable filesystems under /media, /run/media, and /mnt and unescapes octal spaces', () {
      const sampleProcMounts = '''
/dev/nvme0n1p2 / ext4 rw,relatime 0 0
/dev/nvme0n1p1 /boot/efi vfat rw,relatime 0 0
tmpfs /run/media/nreynolds/temp tmpfs rw 0 0
/dev/sda1 /media/nreynolds/SONIC\\040IR vfat rw,nosuid,nodev 0 0
/dev/sdb1 /run/media/alice/BACKUP exfat rw,nosuid 0 0
/dev/sdc1 /mnt/pedal_msdos msdos rw 0 0
/dev/sdd1 /mnt/win_ntfs ntfs rw 0 0
/dev/sde1 /media/shared/ext_fuse fuseblk rw 0 0
/dev/sdf1 /mnt/linux_data ext4 rw 0 0
''';

      final mounts = UsbDriveService.parseLinuxProcMounts(sampleProcMounts);
      expect(
        mounts,
        equals(<String>[
          '/media/nreynolds/SONIC IR',
          '/run/media/alice/BACKUP',
          '/mnt/pedal_msdos',
          '/mnt/win_ntfs',
          '/media/shared/ext_fuse',
        ]),
      );
    });

    test('inspectDriveCandidates prioritizes SonicIR drives (FILELIST or 01..11 WAVs) over generic volumes', () async {
      final genericDrive =
          await Directory('${tempRoot.path}/aaa_generic_usb').create();
      await File('${genericDrive.path}/notes.txt').writeAsString('hello');
      await File('${genericDrive.path}/12 OutOfRange.wav')
          .writeAsBytes(_encodeSonicIrWav());

      final filelistDrive =
          await Directory('${tempRoot.path}/zzz_filelist_pedal').create();
      await File('${filelistDrive.path}/FILELIST').writeAsString('INDEX');

      final slotWavDrive =
          await Directory('${tempRoot.path}/mmm_slot_pedal').create();
      await File('${slotWavDrive.path}/05 CrunchCab.wav')
          .writeAsBytes(_encodeSonicIrWav());

      final detected = await service.inspectDriveCandidates(<String>[
        genericDrive.path,
        '${tempRoot.path}/does_not_exist',
        filelistDrive.path,
        slotWavDrive.path,
        '${filelistDrive.path}/', // duplicate with trailing slash
      ]);

      expect(detected.length, 3);
      expect(detected[0].path, slotWavDrive.path);
      expect(detected[0].looksLikeSonicIr, isTrue);
      expect(detected[1].path, filelistDrive.path);
      expect(detected[1].looksLikeSonicIr, isTrue);
      expect(detected[2].path, genericDrive.path);
      expect(detected[2].looksLikeSonicIr, isFalse);
    });

    test('detectUsbDrives sorts override results with SonicIR drives first', () async {
      final overriddenService = UsbDriveService(
        driveDetectorOverride: () async => const <DetectedDrive>[
          DetectedDrive(
            path: '/media/user/A_USB',
            label: 'A_USB',
            looksLikeSonicIr: false,
          ),
          DetectedDrive(
            path: '/media/user/Z_SONICIR',
            label: 'Z_SONICIR',
            looksLikeSonicIr: true,
          ),
        ],
      );

      final drives = await overriddenService.detectUsbDrives();
      expect(drives.map((d) => d.path).toList(), <String>[
        '/media/user/Z_SONICIR',
        '/media/user/A_USB',
      ]);
    });

    test('listBackups handles missing/empty _baffle_backup/ and orders timestamped & flat backups newest first', () async {
      // Missing _baffle_backup/
      expect(await service.listBackups(drivePath: driveDir.path), isEmpty);

      // Empty _baffle_backup/
      final backupRoot =
          await Directory('${driveDir.path}/_baffle_backup').create();
      expect(await service.listBackups(drivePath: driveDir.path), isEmpty);

      // Seed older, newer, suffix collision, and legacy flat WAV
      final older = await Directory('${backupRoot.path}/20250310_081500').create();
      final newer = await Directory('${backupRoot.path}/20261220_190000').create();
      final newerSuffix =
          await Directory('${backupRoot.path}/20261220_190000_1').create();

      await File('${older.path}/01 Old.wav').writeAsBytes(_encodeSonicIrWav());
      await File('${newer.path}/02 Mid.wav').writeAsBytes(_encodeSonicIrWav());
      await File('${newer.path}/01 First.wav').writeAsBytes(_encodeSonicIrWav());
      await File('${newer.path}/notes.txt').writeAsString('ignore me');
      await File('${newerSuffix.path}/03 Third.wav').writeAsBytes(_encodeSonicIrWav());
      await File('${backupRoot.path}/StrayLegacy.wav').writeAsBytes(_encodeSonicIrWav());

      final sets = await service.listBackups(drivePath: driveDir.path);
      expect(sets.length, 4);
      expect(sets[0].id, '20261220_190000_1');
      expect(sets[1].id, '20261220_190000');
      expect(sets[1].files.map((f) => f.originalFileName).toList(), <String>[
        '01 First.wav',
        '02 Mid.wav',
      ]);
      expect(sets[1].slotSummary, '2 files · Slots 01, 02');
      expect(sets[2].id, '20250310_081500');
      expect(sets[3].id, 'ungrouped');
    });

    test('restoreFromBackup copies WAV bytes verbatim, supports single-slot restore, deletes FILELIST, and leaves _baffle_backup/ intact', () async {
      // Create backup with deliberate non-DSP sentinel bytes so we prove byte-for-byte copy.
      final backupRoot =
          await Directory('${driveDir.path}/_baffle_backup').create();
      final snapDir = await Directory('${backupRoot.path}/20261225_120000').create();
      final sentinelBytes1 = Uint8List.fromList(<int>[0xDE, 0xAD, 0xBE, 0xEF, 1, 2, 3]);
      final sentinelBytes2 = _encodeSonicIrWav(markerValue: 0.77);
      await File('${snapDir.path}/01 OrigOne.wav').writeAsBytes(sentinelBytes1);
      await File('${snapDir.path}/02 OrigTwo.wav').writeAsBytes(sentinelBytes2);

      // Current drive has different slot 01, different slot 02, untouched slot 03, and FILELIST.
      await File('${driveDir.path}/01 CurrentOne.wav')
          .writeAsBytes(_encodeSonicIrWav(markerValue: 0.1));
      await File('${driveDir.path}/02 CurrentTwo.wav')
          .writeAsBytes(_encodeSonicIrWav(markerValue: 0.2));
      final slot3Bytes = _encodeSonicIrWav(markerValue: 0.3);
      await File('${driveDir.path}/03 KeepMe.wav').writeAsBytes(slot3Bytes);
      await File('${driveDir.path}/FILELIST').writeAsString('CACHE');

      final backups = await service.listBackups(drivePath: driveDir.path);
      expect(backups.length, 1);

      // 1. Single-slot restore of slot 2 only.
      final singlePreview = await service.previewRestore(
        drivePath: driveDir.path,
        backupSet: backups.first,
        singleSlotNumber: 2,
      );
      expect(singlePreview.isSingleSlot, isTrue);
      expect(singlePreview.overwrittenOrRemovedRootFiles, <String>['02 CurrentTwo.wav']);
      expect(singlePreview.indexFilesToDelete, <String>['FILELIST']);

      final singleResult = await service.restoreFromBackup(
        drivePath: driveDir.path,
        backupSet: backups.first,
        singleSlotNumber: 2,
      );
      expect(singleResult.restoredFiles, <String>['02 OrigTwo.wav']);
      expect(singleResult.indexFileDeleted, isTrue);
      expect(File('${driveDir.path}/02 CurrentTwo.wav').existsSync(), isFalse);
      expect(File('${driveDir.path}/02 OrigTwo.wav').readAsBytesSync(), sentinelBytes2);
      expect(File('${driveDir.path}/01 CurrentOne.wav').existsSync(), isTrue);
      expect(File('${driveDir.path}/03 KeepMe.wav').readAsBytesSync(), slot3Bytes);
      expect(File('${driveDir.path}/FILELIST').existsSync(), isFalse);

      // 2. Full restore verbatim (including non-WAV sentinel bytes in slot 01).
      await File('${driveDir.path}/FILELIST.BIN').writeAsString('CACHE2');
      final fullResult = await service.restoreFromBackup(
        drivePath: driveDir.path,
        backupSet: backups.first,
      );
      expect(fullResult.restoredFiles, <String>['01 OrigOne.wav', '02 OrigTwo.wav']);
      expect(fullResult.deletedIndexFiles, <String>['FILELIST.BIN']);
      expect(File('${driveDir.path}/01 CurrentOne.wav').existsSync(), isFalse);
      expect(File('${driveDir.path}/01 OrigOne.wav').readAsBytesSync(), sentinelBytes1);
      expect(File('${driveDir.path}/02 OrigTwo.wav').readAsBytesSync(), sentinelBytes2);
      expect(File('${driveDir.path}/03 KeepMe.wav').readAsBytesSync(), slot3Bytes);
      expect(File('${driveDir.path}/FILELIST.BIN').existsSync(), isFalse);

      // Verify _baffle_backup/ is untouched and not recursively nested.
      expect(backupRoot.listSync().length, 1);
      expect(File('${snapDir.path}/01 OrigOne.wav').readAsBytesSync(), sentinelBytes1);
      expect(File('${snapDir.path}/02 OrigTwo.wav').readAsBytesSync(), sentinelBytes2);
    });
  });
}

