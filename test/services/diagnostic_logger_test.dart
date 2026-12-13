import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:baffle/core/app_info.dart';
import 'package:baffle/dsp/ir_processor.dart';
import 'package:baffle/dsp/wav_codec.dart';
import 'package:baffle/models/device_profile.dart';
import 'package:baffle/models/ir_slot.dart';
import 'package:baffle/services/diagnostic_logger.dart';
import 'package:baffle/services/usb_drive_service.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _make48kStereoWav({int frames = 2048}) {
  const sampleRate = 48000;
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
  view.setUint16(22, 2, Endian.little);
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

Uint8List _makeValidSonicIrWav() {
  const encoder = WavEncoder();
  final samples = Float64List(1024);
  samples[0] = 0.4;
  return encoder.encode(samples, sampleRate: 44100);
}

void main() {
  group('DiagnosticLogger', () {
    test('enforces bounded ring-buffer eviction cap and preserves chronological order', () {
      var tick = 0;
      final logger = DiagnosticLogger(
        capacity: 5,
        nowProvider: () => DateTime(2026, 12, 13, 12, 0, tick++),
      );

      for (int i = 1; i <= 8; i++) {
        logger.info(LogCategory.app, 'Entry $i');
      }

      expect(logger.length, 5);
      expect(
        logger.entries.map((e) => e.message).toList(),
        <String>['Entry 4', 'Entry 5', 'Entry 6', 'Entry 7', 'Entry 8'],
      );
    });

    test('default capacity caps at 500 entries over long sessions', () {
      final logger = DiagnosticLogger();
      expect(logger.capacity, 500);

      for (int i = 1; i <= 620; i++) {
        logger.debug(LogCategory.app, 'Message #$i');
      }

      expect(logger.length, 500);
      expect(logger.entries.first.message, 'Message #121');
      expect(logger.entries.last.message, 'Message #620');
    });

    test('notifies listeners on log and clear', () {
      final logger = DiagnosticLogger(capacity: 10);
      var notifications = 0;
      void listener() => notifications++;
      logger.addListener(listener);

      logger.info(LogCategory.usb, 'Drive mounted');
      logger.warn(LogCategory.bank, 'Sparse bank');
      expect(notifications, 2);

      logger.clear();
      expect(logger.isEmpty, isTrue);
      expect(notifications, 3);

      // Clearing an already-empty buffer does not spuriously notify.
      logger.clear();
      expect(notifications, 3);

      logger.removeListener(listener);
      logger.error(LogCategory.sync, 'After unsubscribe');
      expect(notifications, 3);
    });

    test('exportReport includes app metadata, OS info, active profile, drives, and entries', () {
      final fixedTime = DateTime(2026, 12, 13, 15, 30, 45);
      final logger = DiagnosticLogger(
        capacity: 50,
        nowProvider: () => fixedTime,
      );

      logger.info(LogCategory.usb, 'Mounted /media/user/SONICIR');
      logger.warn(LogCategory.sync, 'Archived 1 stray WAV');
      logger.error(LogCategory.dsp, 'Corrupt header encountered');

      final report = logger.exportReport(
        activeProfile: DeviceProfile.sonicakeSonicIr,
        detectedDrives: const <String>[
          'SONICIR (/media/user/SONICIR) [SonicIR]',
        ],
        activeDrivePath: '/media/user/SONICIR',
      );

      expect(report, contains(AppInfo.appName));
      expect(report, contains(AppInfo.appVersion));
      expect(report, contains(AppInfo.appId));
      expect(report, contains(AppInfo.repoUrl));
      expect(report, contains(Platform.operatingSystem));
      expect(report, contains(Platform.operatingSystemVersion));
      expect(report, contains('Sonicake SonicIR'));
      expect(report, contains('3116 bytes'));
      expect(report, contains('SONICIR (/media/user/SONICIR) [SonicIR]'));
      expect(report, contains('[INFO ] [USB ] Mounted /media/user/SONICIR'));
      expect(report, contains('[WARN ] [SYNC] Archived 1 stray WAV'));
      expect(report, contains('[ERROR] [DSP ] Corrupt header encountered'));
      expect(
        logger.buildLogFileName(fixedTime),
        'baffle_diagnostics_20261213_153045.log',
      );
    });

    test('IrProcessor logs DSP conversion details and errors to injected logger', () {
      final logger = DiagnosticLogger(capacity: 50);
      final processor = IrProcessor(logger: logger);

      processor.process(
        _make48kStereoWav(),
        options: const IrProcessingOptions(
          targetSampleRate: 44100,
          targetLengthSamples: 1024,
          fadeOutSamples: 48,
          normalizationMode: NormalizationMode.rms,
          targetRmsDbFs: -18.0,
          targetPeakDbFs: -0.5,
        ),
        sourceLabel: 'TestCab.wav',
      );

      expect(logger.entries, hasLength(1));
      final entry = logger.entries.first;
      expect(entry.category, LogCategory.dsp);
      expect(entry.severity, LogSeverity.info);
      expect(entry.message, contains('TestCab.wav'));
      expect(entry.message, contains('48000 Hz/16-bit/2ch'));
      expect(entry.message, contains('44100 Hz/24-bit/1ch (1024 smp, 3116 B)'));
      expect(entry.message, contains('norm=rms'));

      expect(
        () => processor.process(Uint8List.fromList(<int>[1, 2, 3])),
        throwsFormatException,
      );
      expect(logger.entries.last.category, LogCategory.dsp);
      expect(logger.entries.last.severity, LogSeverity.error);
    });

    test('UsbDriveService logs scan summaries, DSP conversion, backups, and FILELIST deletion', () async {
      final tempRoot = await Directory.systemTemp.createTemp('baffle_log_sync_');
      addTearDown(() async {
        if (await tempRoot.exists()) {
          await tempRoot.delete(recursive: true);
        }
      });

      final driveDir = await Directory('${tempRoot.path}/SONICIR').create();
      final localDir = await Directory('${tempRoot.path}/LOCAL').create();

      await File('${driveDir.path}/01 OldCab.wav')
          .writeAsBytes(_makeValidSonicIrWav());
      await File('${driveDir.path}/Stray.wav')
          .writeAsBytes(_makeValidSonicIrWav());
      await File('${driveDir.path}/02 Broken.wav').writeAsBytes(<int>[]);
      await File('${driveDir.path}/FILELIST').writeAsString('INDEX');

      final srcWav = File('${localDir.path}/NewLead.wav');
      await srcWav.writeAsBytes(_make48kStereoWav());

      final logger = DiagnosticLogger(capacity: 100);
      final service = UsbDriveService(
        logger: logger,
        nowProvider: () => DateTime(2026, 12, 13, 16, 0, 0),
      );

      final scan = await service.scanDrive(driveDir.path);
      final slots = List<IrSlot>.from(scan.slots);
      slots[1] = IrSlot(
        slotNumber: 2,
        displayName: 'NewLead',
        sourceFilePath: srcWav.path,
        status: SlotStatus.pendingConvert,
      );

      await service.syncToDrive(drivePath: driveDir.path, slots: slots);

      final lines = logger.entries.map((e) => e.formatLine()).join('\n');
      expect(lines, contains('[USB ] Scanned'));
      expect(lines, contains('Corrupt/unreadable WAV(s)'));
      expect(lines, contains('Displaced/unprefixed root WAV(s)'));
      expect(lines, contains('[DSP ] Slot 02 (NewLead.wav): Converted'));
      expect(lines, contains('_baffle_backup'));
      expect(lines, contains('Deleted pedal index file(s) for re-indexing: FILELIST'));
      expect(lines, contains('Sync complete'));
    });
  });
}

