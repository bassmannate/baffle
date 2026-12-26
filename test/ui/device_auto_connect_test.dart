import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:baffle/dsp/wav_codec.dart';
import 'package:baffle/main.dart';
import 'package:baffle/midi/fake_mvave_transport.dart';
import 'package:baffle/midi/midi_transport.dart';
import 'package:baffle/midi/mvave_preset_codec.dart';
import 'package:baffle/midi/mvave_protocol.dart';
import 'package:baffle/services/device_connection_coordinator.dart';
import 'package:baffle/services/diagnostic_logger.dart';
import 'package:baffle/services/usb_drive_service.dart';
import 'package:baffle/ui/device_conflict_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _makeValidSonicIrBytes({double marker = 0.4}) {
  const encoder = WavEncoder();
  final samples = Float64List(1024);
  samples[0] = marker;
  return encoder.encode(samples, sampleRate: 44100);
}

List<Uint8List> _makeMvaveSlots() {
  final impulse = List<double>.generate(
    MvavePresetLayout.irSampleCount,
    (i) => i < 32 ? 0.6 * math.exp(-i / 8.0) : 0.0,
  );
  return List<Uint8List>.generate(
    MvavePresetLayout.slotCount,
    (slot) => MvavePresetBlock.createBlank(
      name: 'Cab ${(slot + 1).toString().padLeft(2, '0')}',
      cabOnRaw: 1,
      eqOnRaw: 0,
      volume: 100,
      irSamplesNormalized: impulse,
    ).rawBytes,
  );
}

void main() {
  late Directory tempRoot;
  late Directory driveADir;
  late Directory driveBDir;
  late Directory localDir;
  late Directory backupDir;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('baffle_autoconnect_');
    driveADir = await Directory('${tempRoot.path}/SONICIR_A').create();
    driveBDir = await Directory('${tempRoot.path}/SONICIR_B').create();
    localDir = await Directory('${tempRoot.path}/LOCAL').create();
    backupDir = await Directory('${tempRoot.path}/BACKUP').create();
    File('${driveADir.path}/01 AlphaCab.wav')
        .writeAsBytesSync(_makeValidSonicIrBytes(marker: 0.3));
    File('${driveBDir.path}/01 BetaCab.wav')
        .writeAsBytesSync(_makeValidSonicIrBytes(marker: 0.6));
    File('${localDir.path}/StagedIr.wav')
        .writeAsBytesSync(_makeValidSonicIrBytes(marker: 0.5));
  });

  tearDown(() async {
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  void setViewport(WidgetTester tester, Size size) {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  Future<void> pumpIo(WidgetTester tester, {int ticks = 40}) async {
    await tester.pump();
    for (int i = 0; i < ticks; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
  }

  Future<void> pumpUntilFound(WidgetTester tester, Finder finder) async {
    for (int i = 0; i < 200; i++) {
      if (finder.evaluate().isNotEmpty) {
        return;
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
  }

  const mvavePortA = MidiPortInfo(
    id: 'hw:1,0,0',
    name: 'SINCO MIDI 1 (hw:1,0,0)',
    isInput: true,
    isOutput: true,
  );
  const mvavePortB = MidiPortInfo(
    id: 'hw:2,0,0',
    name: 'USB-Midi 2 (hw:2,0,0)',
    isInput: true,
    isOutput: true,
  );

  testWidgets('0 devices stays idle with no conflict dialog', (tester) async {
    setViewport(tester, const Size(1280, 800));
    final driveService = UsbDriveService(
      driveDetectorOverride: () async => const <DetectedDrive>[],
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: driveService,
        midiPortEnumerator: () async => const <MidiPortInfo>[],
        mvaveBackupBaseDirectoryOverride: backupDir,
        enableDrivePolling: true,
      ),
    );
    await pumpIo(tester);

    expect(find.text('Sonicake SonicIR'), findsOneWidget);
    expect(find.byType(DeviceConflictDialog), findsNothing);
    expect(find.byKey(const ValueKey<String>('device_conflict_dialog')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('1 SonicIR auto-selects and scans drive on launch', (tester) async {
    setViewport(tester, const Size(1280, 800));
    final driveService = UsbDriveService(
      driveDetectorOverride: () async => <DetectedDrive>[
        DetectedDrive(
          path: driveADir.path,
          label: 'SONICIR_A',
          looksLikeSonicIr: true,
        ),
      ],
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: driveService,
        midiPortEnumerator: () async => const <MidiPortInfo>[],
        mvaveBackupBaseDirectoryOverride: backupDir,
        enableDrivePolling: false,
      ),
    );
    await pumpUntilFound(tester, find.text('AlphaCab'));

    expect(find.text('AlphaCab'), findsOneWidget);
    expect(find.byType(DeviceConflictDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('1 M-Vave auto-switches and connects strictly read-only', (tester) async {
    setViewport(tester, const Size(1280, 800));
    final fake = FakeMvaveTransport(
      deviceName: 'IR-BOX_010',
      initialActiveSlot: 0,
      initialFlashSlots: _makeMvaveSlots(),
      inputPorts: const <MidiPortInfo>[mvavePortA],
      outputPorts: const <MidiPortInfo>[mvavePortA],
    );
    final driveService = UsbDriveService(
      driveDetectorOverride: () async => const <DetectedDrive>[],
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: driveService,
        midiPortEnumerator: () async => const <MidiPortInfo>[mvavePortA],
        mvaveTransportFactory: () => fake,
        mvaveBackupBaseDirectoryOverride: backupDir,
        enableDrivePolling: false,
      ),
    );
    await pumpUntilFound(tester, find.text('IR-BOX_010'));
    await pumpIo(tester, ticks: 20);

    expect(find.text('IR-BOX_010'), findsOneWidget);
    expect(find.text('Active: Slot 01'), findsOneWidget);
    expect(fake.sentFrames, isNotEmpty);

    // Strictly read-only: ONLY 0x11 QUERY and 0x23 READ commands allowed.
    for (final frame in fake.sentFrames) {
      final cmd = frame.rawFrame[2];
      expect(
        cmd == MvaveCommand.query || cmd == MvaveCommand.read,
        isTrue,
        reason: 'Unexpected non-read-only command byte: 0x${cmd.toRadixString(16)}',
      );
    }
    expect(fake.appliedRefreshModes, isEmpty);
    expect(fake.savedSlots, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('1 SonicIR + 1 M-Vave opens conflict dialog and connects chosen SonicIR or M-Vave', (tester) async {
    setViewport(tester, const Size(1280, 800));
    final fake = FakeMvaveTransport(
      deviceName: 'IR-BOX_010',
      initialActiveSlot: 0,
      initialFlashSlots: _makeMvaveSlots(),
      inputPorts: const <MidiPortInfo>[mvavePortA],
      outputPorts: const <MidiPortInfo>[mvavePortA],
    );
    final driveService = UsbDriveService(
      driveDetectorOverride: () async => <DetectedDrive>[
        DetectedDrive(
          path: driveADir.path,
          label: 'SONICIR_A',
          looksLikeSonicIr: true,
        ),
      ],
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: driveService,
        midiPortEnumerator: () async => const <MidiPortInfo>[mvavePortA],
        mvaveTransportFactory: () => fake,
        mvaveBackupBaseDirectoryOverride: backupDir,
        enableDrivePolling: true,
      ),
    );
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('device_conflict_dialog')),
    );

    expect(find.text('SONICIR_A'), findsOneWidget);
    expect(find.text('SINCO MIDI 1 (hw:1,0,0)'), findsOneWidget);

    // Choosing SonicIR connects & scans SonicIR
    await tester.tap(
      find.byKey(ValueKey<String>('conflict_connect_sonicir:${driveADir.path}')),
    );
    await pumpUntilFound(tester, find.text('AlphaCab'));
    expect(find.byType(DeviceConflictDialog), findsNothing);
    expect(fake.sentFrames, isEmpty);

    // Repeated poll ticks with same device set must NOT re-open conflict dialog
    for (int i = 0; i < 3; i++) {
      await tester.pump(const Duration(seconds: 2));
      await pumpIo(tester, ticks: 5);
    }
    expect(find.byType(DeviceConflictDialog), findsNothing);

    // Manual Switch Device button re-opens dialog; choosing M-Vave connects read-only
    await tester.tap(find.byKey(const ValueKey<String>('scan_switch_device_button')));
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('device_conflict_dialog')),
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('conflict_connect_mvave:hw:1,0,0')),
    );
    await pumpUntilFound(tester, find.text('IR-BOX_010'));
    await pumpIo(tester, ticks: 15);
    expect(find.text('IR-BOX_010'), findsOneWidget);
    expect(fake.savedSlots, isEmpty);
    expect(fake.appliedRefreshModes, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('2 M-Vave endpoints opens conflict dialog with both candidates and connects selected', (tester) async {
    setViewport(tester, const Size(1280, 800));
    final fake = FakeMvaveTransport(
      deviceName: 'IR-BOX_SECOND',
      initialActiveSlot: 2,
      initialFlashSlots: _makeMvaveSlots(),
      inputPorts: const <MidiPortInfo>[mvavePortA, mvavePortB],
      outputPorts: const <MidiPortInfo>[mvavePortA, mvavePortB],
    );
    final driveService = UsbDriveService(
      driveDetectorOverride: () async => const <DetectedDrive>[],
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: driveService,
        midiPortEnumerator: () async => const <MidiPortInfo>[mvavePortA, mvavePortB],
        mvaveTransportFactory: () => fake,
        mvaveBackupBaseDirectoryOverride: backupDir,
        enableDrivePolling: false,
      ),
    );
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('device_conflict_dialog')),
    );

    expect(find.text('SINCO MIDI 1 (hw:1,0,0)'), findsOneWidget);
    expect(find.text('USB-Midi 2 (hw:2,0,0)'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('conflict_connect_mvave:hw:2,0,0')),
    );
    await pumpUntilFound(tester, find.text('IR-BOX_SECOND'));
    expect(fake.activeInputPort?.id, mvavePortB.id);
    expect(find.text('Active: Slot 03'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('2 SonicIR candidate drives opens conflict dialog and connects chosen drive', (tester) async {
    setViewport(tester, const Size(1280, 800));
    final driveService = UsbDriveService(
      driveDetectorOverride: () async => <DetectedDrive>[
        DetectedDrive(
          path: driveADir.path,
          label: 'SONICIR_A',
          looksLikeSonicIr: true,
        ),
        DetectedDrive(
          path: driveBDir.path,
          label: 'SONICIR_B',
          looksLikeSonicIr: true,
        ),
      ],
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: driveService,
        midiPortEnumerator: () async => const <MidiPortInfo>[],
        mvaveBackupBaseDirectoryOverride: backupDir,
        enableDrivePolling: false,
      ),
    );
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('device_conflict_dialog')),
    );

    expect(find.text('SONICIR_A'), findsOneWidget);
    expect(find.text('SONICIR_B'), findsOneWidget);

    await tester.tap(
      find.byKey(ValueKey<String>('conflict_connect_sonicir:${driveBDir.path}')),
    );
    await pumpUntilFound(tester, find.text('BetaCab'));
    expect(find.text('BetaCab'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('dismiss deduplicates, dialog-open guard prevents stacking, and plug/unplug re-evaluates', (tester) async {
    setViewport(tester, const Size(1280, 800));
    var drives = <DetectedDrive>[
      DetectedDrive(path: driveADir.path, label: 'SONICIR_A', looksLikeSonicIr: true),
    ];
    var midiPorts = <MidiPortInfo>[mvavePortA];

    final driveService = UsbDriveService(
      driveDetectorOverride: () async => List<DetectedDrive>.from(drives),
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: driveService,
        midiPortEnumerator: () async => List<MidiPortInfo>.from(midiPorts),
        mvaveBackupBaseDirectoryOverride: backupDir,
        enableDrivePolling: true,
      ),
    );
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('device_conflict_dialog')),
    );

    // Fire multiple 2-second ticks while dialog is open -> strictly 1 dialog!
    for (int i = 0; i < 3; i++) {
      await tester.pump(const Duration(seconds: 2));
      await pumpIo(tester, ticks: 5);
    }
    expect(find.byType(DeviceConflictDialog), findsOneWidget);

    // Dismiss with Decide Later -> stays dismissed on repeated polls
    await tester.tap(find.byKey(const ValueKey<String>('conflict_decide_later_button')));
    await tester.pumpAndSettle();
    expect(find.byType(DeviceConflictDialog), findsNothing);

    for (int i = 0; i < 3; i++) {
      await tester.pump(const Duration(seconds: 2));
      await pumpIo(tester, ticks: 5);
    }
    expect(find.byType(DeviceConflictDialog), findsNothing);

    // Plug in a second SonicIR drive -> signature changes -> re-prompts!
    drives = <DetectedDrive>[
      DetectedDrive(path: driveADir.path, label: 'SONICIR_A', looksLikeSonicIr: true),
      DetectedDrive(path: driveBDir.path, label: 'SONICIR_B', looksLikeSonicIr: true),
    ];
    await tester.pump(const Duration(seconds: 2));
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('device_conflict_dialog')),
    );
    expect(find.byType(DeviceConflictDialog), findsOneWidget);
    expect(find.text('SONICIR_B'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('manual Disconnect keeps M-Vave disconnected until replugged', (tester) async {
    setViewport(tester, const Size(1280, 800));
    var midiPorts = <MidiPortInfo>[mvavePortA];
    final fake = FakeMvaveTransport(
      deviceName: 'IR-BOX_010',
      initialActiveSlot: 0,
      initialFlashSlots: _makeMvaveSlots(),
      inputPorts: const <MidiPortInfo>[mvavePortA],
      outputPorts: const <MidiPortInfo>[mvavePortA],
    );
    final driveService = UsbDriveService(
      driveDetectorOverride: () async => const <DetectedDrive>[],
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: driveService,
        midiPortEnumerator: () async => List<MidiPortInfo>.from(midiPorts),
        mvaveTransportFactory: () => fake,
        mvaveBackupBaseDirectoryOverride: backupDir,
        enableDrivePolling: true,
      ),
    );
    await pumpUntilFound(tester, find.text('IR-BOX_010'));

    // Click Disconnect
    await tester.tap(find.byKey(const ValueKey<String>('mvave_connect_button')));
    await pumpIo(tester, ticks: 15);
    expect(find.text('IR-BOX_010'), findsNothing);
    expect(fake.isOpen, isFalse);

    // Subsequent 2s polls MUST NOT reconnect
    for (int i = 0; i < 3; i++) {
      await tester.pump(const Duration(seconds: 2));
      await pumpIo(tester, ticks: 8);
    }
    expect(fake.isOpen, isFalse);
    expect(find.text('IR-BOX_010'), findsNothing);

    // Unplug then replug -> auto-connects again
    midiPorts = <MidiPortInfo>[];
    await tester.pump(const Duration(seconds: 2));
    await pumpIo(tester, ticks: 8);
    midiPorts = <MidiPortInfo>[mvavePortA];
    await tester.pump(const Duration(seconds: 2));
    await pumpUntilFound(tester, find.text('IR-BOX_010'));
    expect(find.text('IR-BOX_010'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('manual SonicIR Disconnect stays disconnected until replugged', (tester) async {
    setViewport(tester, const Size(1280, 800));
    var drives = <DetectedDrive>[
      DetectedDrive(path: driveADir.path, label: 'SONICIR_A', looksLikeSonicIr: true),
    ];
    final driveService = UsbDriveService(
      driveDetectorOverride: () async => List<DetectedDrive>.from(drives),
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: driveService,
        midiPortEnumerator: () async => const <MidiPortInfo>[],
        mvaveBackupBaseDirectoryOverride: backupDir,
        enableDrivePolling: true,
      ),
    );
    await pumpUntilFound(tester, find.text('AlphaCab'));

    await tester.tap(find.byKey(const ValueKey<String>('sonicir_disconnect_button')));
    await pumpIo(tester, ticks: 10);
    expect(find.text('AlphaCab'), findsNothing);

    for (int i = 0; i < 3; i++) {
      await tester.pump(const Duration(seconds: 2));
      await pumpIo(tester, ticks: 5);
    }
    expect(find.text('AlphaCab'), findsNothing);

    // Unplug and replug -> reconnects
    drives = <DetectedDrive>[];
    await tester.pump(const Duration(seconds: 2));
    await pumpIo(tester, ticks: 5);
    drives = <DetectedDrive>[
      DetectedDrive(path: driveADir.path, label: 'SONICIR_A', looksLikeSonicIr: true),
    ];
    await tester.pump(const Duration(seconds: 2));
    await pumpUntilFound(tester, find.text('AlphaCab'));
    expect(find.text('AlphaCab'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unsaved staged WAV blocks view switch and conflict dialog', (tester) async {
    setViewport(tester, const Size(1280, 800));
    var midiPorts = <MidiPortInfo>[];
    final driveService = UsbDriveService(
      driveDetectorOverride: () async => <DetectedDrive>[
        DetectedDrive(path: driveADir.path, label: 'SONICIR_A', looksLikeSonicIr: true),
      ],
      wavPickerOverride: ({bool allowMultiple = true, String? initialDirectory}) async =>
          <String>['${localDir.path}/StagedIr.wav'],
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: driveService,
        midiPortEnumerator: () async => List<MidiPortInfo>.from(midiPorts),
        mvaveBackupBaseDirectoryOverride: backupDir,
        enableDrivePolling: true,
      ),
    );
    await pumpUntilFound(tester, find.text('AlphaCab'));

    // Stage a local WAV (unsaved dirty edit)
    await tester.tap(find.byKey(const ValueKey<String>('batch_import_button')));
    await pumpUntilFound(tester, find.text('StagedIr'));

    // Plug in M-Vave while user has unsaved staged WAV
    midiPorts = <MidiPortInfo>[mvavePortA];
    await tester.pump(const Duration(seconds: 2));
    await pumpIo(tester, ticks: 10);

    // Must NOT pop conflict dialog or switch away from SonicIR
    expect(find.byType(DeviceConflictDialog), findsNothing);
    expect(find.text('StagedIr'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('device_deferred_notice_snackbar')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('hot-unplug of connected M-Vave cleans up without exception', (tester) async {
    setViewport(tester, const Size(1280, 800));
    var midiPorts = <MidiPortInfo>[mvavePortA];
    final fake = FakeMvaveTransport(
      deviceName: 'IR-BOX_010',
      initialActiveSlot: 0,
      initialFlashSlots: _makeMvaveSlots(),
      inputPorts: const <MidiPortInfo>[mvavePortA],
      outputPorts: const <MidiPortInfo>[mvavePortA],
    );
    final driveService = UsbDriveService(
      driveDetectorOverride: () async => const <DetectedDrive>[],
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: driveService,
        midiPortEnumerator: () async => List<MidiPortInfo>.from(midiPorts),
        mvaveTransportFactory: () => fake,
        mvaveBackupBaseDirectoryOverride: backupDir,
        enableDrivePolling: true,
      ),
    );
    await pumpUntilFound(tester, find.text('IR-BOX_010'));
    expect(fake.isOpen, isTrue);

    midiPorts = <MidiPortInfo>[];
    await tester.pump(const Duration(seconds: 2));
    await pumpIo(tester, ticks: 20);

    expect(fake.isOpen, isFalse);
    expect(find.text('IR-BOX_010'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('steady-state 2s polling with connected M-Vave does not spam DiagnosticLogger', (tester) async {
    setViewport(tester, const Size(1280, 800));
    final logger = DiagnosticLogger(capacity: 200);
    final fake = FakeMvaveTransport(
      deviceName: 'IR-BOX_010',
      initialActiveSlot: 0,
      initialFlashSlots: _makeMvaveSlots(),
      inputPorts: const <MidiPortInfo>[mvavePortA],
      outputPorts: const <MidiPortInfo>[mvavePortA],
    );
    final driveService = UsbDriveService(
      logger: logger,
      driveDetectorOverride: () async => const <DetectedDrive>[],
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: driveService,
        logger: logger,
        midiPortEnumerator: () async => const <MidiPortInfo>[mvavePortA],
        mvaveTransportFactory: () => fake,
        mvaveBackupBaseDirectoryOverride: backupDir,
        enableDrivePolling: true,
      ),
    );
    await pumpUntilFound(tester, find.text('IR-BOX_010'));
    await pumpIo(tester, ticks: 20);

    final baselineCount = logger.length;
    for (int i = 0; i < 5; i++) {
      await tester.pump(const Duration(seconds: 2));
      await pumpIo(tester, ticks: 5);
    }
    expect(logger.length, baselineCount);
    expect(tester.takeException(), isNull);
  });

  testWidgets('DeviceConflictDialog renders without overflow at 390x844 and 1280x800', (tester) async {
    final candidates = <DetectedDeviceCandidate>[
      DetectedDeviceCandidate.fromSonicIrDrive(
        DetectedDrive(path: driveADir.path, label: 'SONICIR_A', looksLikeSonicIr: true),
      ),
      DetectedDeviceCandidate.fromMvavePort(mvavePortA),
      DetectedDeviceCandidate.fromMvavePort(mvavePortB),
    ];

    for (final size in <Size>[const Size(390, 844), const Size(1280, 800)]) {
      setViewport(tester, size);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: Scaffold(
            body: DeviceConflictDialog(
              candidates: candidates,
              activeDeviceId: candidates.first.id,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('device_conflict_dialog')), findsOneWidget);
      expect(find.text('Keep Connected'), findsOneWidget);
      expect(find.text('Connect'), findsNWidgets(2));
      expect(tester.takeException(), isNull);
    }
  });
}
