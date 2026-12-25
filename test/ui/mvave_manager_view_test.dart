import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:baffle/main.dart';
import 'package:baffle/midi/fake_mvave_transport.dart';
import 'package:baffle/midi/method_channel_mvave_transport.dart';
import 'package:baffle/midi/midi_transport.dart';
import 'package:baffle/midi/mvave_preset_codec.dart';
import 'package:baffle/services/diagnostic_logger.dart';
import 'package:baffle/services/mvave_backup_service.dart';
import 'package:baffle/services/usb_drive_service.dart';
import 'package:baffle/ui/mvave_manager_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _BusyFakeTransport extends FakeMvaveTransport {
  _BusyFakeTransport();

  @override
  Future<void> open({
    required MidiPortInfo inputPort,
    required MidiPortInfo outputPort,
  }) async {
    throw MvaveMidiBridgeException(
      code: MvaveMidiErrorCode.portBusy,
      message:
          'MIDI port "${inputPort.name}" is currently busy. Close CubeSuite, '
          'any DAW, or other MIDI monitor holding the pedal and try again.',
    );
  }
}

List<Uint8List> _makeTestSlots() {
  final impulse = List<double>.generate(
    MvavePresetLayout.irSampleCount,
    (i) => i < 40 ? 0.8 * math.exp(-i / 10.0) * math.sin(i * 0.7) : 0.0,
  );
  return List<Uint8List>.generate(
    MvavePresetLayout.slotCount,
    (slot) => MvavePresetBlock.createBlank(
      name: 'Test ${(slot + 1).toString().padLeft(2, '0')}',
      cabOnRaw: slot == 6 ? 0xFF : 1,
      eqOnRaw: slot == 0 ? 1 : 0,
      volume: 85 + (slot % 30),
      irSamplesNormalized: impulse,
    ).rawBytes,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory backupDir;

  setUp(() async {
    backupDir = await Directory.systemTemp.createTemp('baffle_mvave_ui_test_');
  });

  tearDown(() async {
    if (await backupDir.exists()) {
      await backupDir.delete(recursive: true);
    }
  });

  void setViewport(WidgetTester tester, Size size) {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = size;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
  }

  Future<void> pumpUntilReady(WidgetTester tester) async {
    for (int i = 0; i < 60; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
    }
  }

  Future<void> pumpUntilFound(WidgetTester tester, Finder finder) async {
    for (int i = 0; i < 1200; i++) {
      if (finder.evaluate().isNotEmpty) {
        return;
      }
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 2)));
      await tester.pump();
    }
  }

  testWidgets('auto-selects SINCO port, connects, inspects 0xFF factory slot, switches slot, and completes 32-slot backup', (tester) async {
    setViewport(tester, const Size(1280, 800));
    final fake = FakeMvaveTransport(
      deviceName: 'IR-BOX_010',
      initialActiveSlot: 6, // Display slot 07 with cab_on = 0xFF
      initialFlashSlots: _makeTestSlots(),
      inputPorts: const <MidiPortInfo>[
        MidiPortInfo(id: 'hw:0,0,0', name: 'Generic Synth', isInput: true, isOutput: true),
        MidiPortInfo(id: 'hw:1,0,0', name: 'SINCO MIDI 1 (hw:1,0,0)', isInput: true, isOutput: true),
      ],
      outputPorts: const <MidiPortInfo>[
        MidiPortInfo(id: 'hw:0,0,0', name: 'Generic Synth', isInput: true, isOutput: true),
        MidiPortInfo(id: 'hw:1,0,0', name: 'SINCO MIDI 1 (hw:1,0,0)', isInput: true, isOutput: true),
      ],
    );
    final backupService = MvaveBackupService(baseDirectoryOverride: backupDir);
    final logger = DiagnosticLogger(capacity: 200);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(
          body: MvaveManagerView(
            transportFactory: () => fake,
            backupService: backupService,
            backupBaseDirectoryOverride: backupDir,
            logger: logger,
          ),
        ),
      ),
    );
    await pumpUntilReady(tester);

    // SINCO port is auto-selected.
    expect(find.textContaining('SINCO MIDI 1 (hw:1,0,0)'), findsOneWidget);

    // Connect
    await tester.tap(find.byKey(const ValueKey<String>('mvave_connect_button')));
    await pumpUntilReady(tester);

    // Device summary, 32-slot browser, safety gate banner, no upload/save controls.
    expect(find.text('IR-BOX_010'), findsOneWidget);
    expect(find.text('Active: Slot 07'), findsOneWidget);
    expect(
      find.textContaining('IR upload/save unlocks in 5C-2B'),
      findsOneWidget,
    );
    expect(find.text('Upload IR'), findsNothing);
    expect(find.text('Save to Flash'), findsNothing);

    // Waveform preview renders 2,048 smp and raw factory cab_on (0xFF).
    expect(find.byKey(const ValueKey<String>('ir_waveform_canvas')), findsOneWidget);
    final metadataText = tester.widget<Text>(
      find.byKey(const ValueKey<String>('ir_waveform_metadata')),
    );
    expect(metadataText.data, contains('2,048 smp · 46.4 ms'));
    expect(find.text('Factory (0xFF)'), findsOneWidget);
    expect(find.text('Off (0)'), findsOneWidget);
    expect(find.text('91 / 127'), findsOneWidget);

    // Tap Slot 01 (index 0) and inspect, then Activate Slot without saving flash.
    await tester.tap(find.byKey(const ValueKey<String>('mvave_slot_row_0')));
    await pumpUntilReady(tester);
    expect(find.text('On (1)'), findsNWidgets(2));
    expect(find.text('85 / 127'), findsOneWidget);
    expect(fake.activeSlotIndex, 6);

    await tester.tap(find.byKey(const ValueKey<String>('mvave_activate_slot_button')));
    await pumpUntilReady(tester);
    expect(fake.activeSlotIndex, 0);
    expect(fake.savedSlots, isEmpty);
    expect(find.text('Active: Slot 01'), findsOneWidget);

    // Run full 32-slot verified backup.
    await tester.tap(find.byKey(const ValueKey<String>('mvave_backup_button')));
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('mvave_backup_receipt_badge')),
    );

    expect(find.byKey(const ValueKey<String>('mvave_error_banner')), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('mvave_backup_receipt_badge')),
      findsOneWidget,
    );
    expect(find.text('32 slots · CRC32 verified'), findsOneWidget);
    expect(find.textContaining(backupDir.path), findsOneWidget);
    expect(fake.savedSlots, isEmpty);

    // Disconnect and reconnect -> surfaces existing verified backup receipt on disk.
    await tester.tap(find.byKey(const ValueKey<String>('mvave_connect_button')));
    await pumpUntilReady(tester);
    await tester.tap(find.byKey(const ValueKey<String>('mvave_connect_button')));
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('mvave_backup_receipt_badge')),
    );
    expect(
      find.byKey(const ValueKey<String>('mvave_backup_receipt_badge')),
      findsOneWidget,
    );

    final latest = await tester.runAsync(
      () => backupService.findLatestVerifiedBackup(deviceName: 'IR-BOX_010'),
    );
    expect(latest, isNotNull);
    expect(File('${latest!.backupDirectoryPath}/manifest.json').existsSync(), isTrue);
    expect(File('${latest.backupDirectoryPath}/slot_00.bin').lengthSync(), 8192);
    expect(File('${latest.backupDirectoryPath}/slot_31.bin').lengthSync(), 8192);
    expect(tester.takeException(), isNull);
  });

  testWidgets('surfaces portBusy inline banner mentioning CubeSuite and DAW', (tester) async {
    setViewport(tester, const Size(1280, 800));
    final busy = _BusyFakeTransport();

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(
          body: MvaveManagerView(
            transportFactory: () => busy,
            backupBaseDirectoryOverride: backupDir,
          ),
        ),
      ),
    );
    await pumpUntilReady(tester);

    await tester.tap(find.byKey(const ValueKey<String>('mvave_connect_button')));
    await pumpUntilReady(tester);

    expect(find.byKey(const ValueKey<String>('mvave_error_banner')), findsOneWidget);
    expect(find.textContaining('CubeSuite'), findsOneWidget);
    expect(find.textContaining('DAW'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('renders without RenderFlex overflow at 390x844 and 1280x800 inside BaffleApp', (tester) async {
    for (final size in <Size>[const Size(390, 844), const Size(1280, 800)]) {
      setViewport(tester, size);
      final fake = FakeMvaveTransport(
        deviceName: 'IR-BOX_010',
        initialActiveSlot: 0,
        initialFlashSlots: _makeTestSlots(),
      );
      final driveService = UsbDriveService(
        driveDetectorOverride: () async => const <DetectedDrive>[],
      );

      await tester.pumpWidget(
        BaffleApp(
          key: ValueKey<String>('app_${size.width}_${size.height}'),
          driveService: driveService,
          enableDrivePolling: false,
          mvaveTransportFactory: () => fake,
          mvaveBackupBaseDirectoryOverride: backupDir,
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey<String>('device_profile_dropdown')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('M-Vave IR Box').last);
      await pumpUntilReady(tester);

      final connectBtn = find.byKey(const ValueKey<String>('mvave_connect_button'));
      await tester.ensureVisible(connectBtn);
      await tester.tap(connectBtn);
      await pumpUntilReady(tester);

      expect(find.text('IR-BOX_010'), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
  });
}
