import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:baffle/dsp/wav_codec.dart';
import 'package:baffle/main.dart';
import 'package:baffle/midi/fake_mvave_transport.dart';
import 'package:baffle/midi/method_channel_mvave_transport.dart';
import 'package:baffle/midi/midi_transport.dart';
import 'package:baffle/midi/mvave_preset_codec.dart';
import 'package:baffle/services/diagnostic_logger.dart';
import 'package:baffle/services/file_drop_service.dart';
import 'package:baffle/services/mvave_backup_service.dart';
import 'package:baffle/services/usb_drive_service.dart';
import 'package:baffle/ui/mvave_manager_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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

List<Uint8List> _makeTestSlots({bool slot32CabOff = false}) {
  final impulse = List<double>.generate(
    MvavePresetLayout.irSampleCount,
    (i) => i < 40 ? 0.8 * math.exp(-i / 10.0) * math.sin(i * 0.7) : 0.0,
  );
  return List<Uint8List>.generate(
    MvavePresetLayout.slotCount,
    (slot) {
      int cabOn = 1;
      if (slot == 6) cabOn = 0xFF; // Display slot 07
      if (slot32CabOff && slot == 31) cabOn = 0x00;
      return MvavePresetBlock.createBlank(
        name: 'Test ${(slot + 1).toString().padLeft(2, '0')}',
        cabOnRaw: cabOn,
        eqOnRaw: slot == 0 ? 1 : 0,
        volume: 85 + (slot % 30),
        irSamplesNormalized: impulse,
      ).rawBytes;
    },
  );
}

Uint8List _makeTestWav48k({int length = 4096}) {
  final samples = Float64List(length);
  for (int i = 0; i < length; i++) {
    samples[i] = 0.7 * math.exp(-i / 400.0) * math.cos(i * 0.12);
  }
  return const WavEncoder().encode(samples, sampleRate: 48000);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory backupDir;
  late Directory wavDir;
  late String wavPath;

  setUp(() async {
    backupDir = await Directory.systemTemp.createTemp('baffle_mvave_ui_test_');
    wavDir = await Directory.systemTemp.createTemp('baffle_mvave_wav_test_');
    wavPath = '${wavDir.path}/My Custom Cab.wav';
    await File(wavPath).writeAsBytes(_makeTestWav48k(), flush: true);
  });

  tearDown(() async {
    if (await backupDir.exists()) {
      await backupDir.delete(recursive: true);
    }
    if (await wavDir.exists()) {
      await wavDir.delete(recursive: true);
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
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump();
    }
  }

  Future<void> pumpUntilFound(WidgetTester tester, Finder finder) async {
    for (int i = 0; i < 1200; i++) {
      if (finder.evaluate().isNotEmpty) {
        return;
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 2)),
      );
      await tester.pump();
    }
  }

  testWidgets('gates write/restore behind verified backup, then stages WAV, dry-runs, writes, verifies, and restores factory 0xFF slot', (tester) async {
    setViewport(tester, const Size(1280, 800));
    final initialSlots = _makeTestSlots();
    final originalSlot7 = Uint8List.fromList(initialSlots[6]);
    final fake = FakeMvaveTransport(
      deviceName: 'IR-BOX_010',
      initialActiveSlot: 6, // Display slot 07 with cab_on = 0xFF
      initialFlashSlots: initialSlots,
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
            wavPickerOverride: () async => wavPath,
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

    // Without verified backup: gate banner visible & write/load/restore disabled.
    expect(find.text('IR-BOX_010'), findsOneWidget);
    expect(find.text('Active: Slot 07'), findsOneWidget);
    expect(
      find.textContaining('Create a verified 32-slot backup before writing'),
      findsOneWidget,
    );
    expect(
      tester.widget<OutlinedButton>(
        find.byKey(const ValueKey<String>('mvave_load_wav_button')),
      ).onPressed,
      isNull,
    );
    expect(
      tester.widget<FilledButton>(
        find.byKey(const ValueKey<String>('mvave_write_slot_button')),
      ).onPressed,
      isNull,
    );
    expect(
      tester.widget<OutlinedButton>(
        find.byKey(const ValueKey<String>('mvave_restore_slot_button')),
      ).onPressed,
      isNull,
    );

    // Raw factory cab_on (0xFF) shown; no opt-in CAB warning for 0xFF.
    expect(find.text('Factory (0xFF)'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('mvave_enable_cab_opt_in')), findsNothing);

    // Create verified 32-slot backup -> unlocks Load WAV & Restore!
    await tester.tap(find.byKey(const ValueKey<String>('mvave_backup_button')));
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('mvave_backup_receipt_badge')),
    );
    expect(find.byKey(const ValueKey<String>('mvave_error_banner')), findsNothing);
    expect(find.textContaining('32 slots · CRC32 verified'), findsOneWidget);
    expect(fake.savedSlots, isEmpty);

    // Stage local WAV (MUST NOT auto-write).
    final loadWavBtn = find.byKey(const ValueKey<String>('mvave_load_wav_button'));
    await tester.ensureVisible(loadWavBtn);
    await tester.tap(loadWavBtn);
    await pumpUntilReady(tester);

    expect(find.byKey(const ValueKey<String>('mvave_staged_badge')), findsOneWidget);
    expect(find.text('Staged (not yet written)'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('ir_waveform_mode_toggle')), findsOneWidget);
    expect(fake.savedSlots, isEmpty);

    // Switch Shaped <-> Raw toggle.
    final rawToggle = find.byKey(const ValueKey<String>('ir_waveform_mode_raw'));
    await tester.ensureVisible(rawToggle);
    await tester.tap(rawToggle);
    await tester.pump();
    final shapedToggle = find.byKey(const ValueKey<String>('ir_waveform_mode_shaped'));
    await tester.ensureVisible(shapedToggle);
    await tester.tap(shapedToggle);
    await tester.pump();

    // Expand Tone Shaping panel and toggle HPF (updates BiquadCurveView).
    final toneToggle = find.byKey(const ValueKey<String>('tone_shaping_toggle_button'));
    await tester.ensureVisible(toneToggle);
    await tester.tap(toneToggle);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('tone_shaping_curve_view')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('tone_hpf_switch')));
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('tone_shaping_active_badge')), findsOneWidget);

    // Edit slot name to a valid ASCII name.
    final nameField = find.byKey(const ValueKey<String>('mvave_slot_name_field'));
    await tester.ensureVisible(nameField);
    await tester.enterText(nameField, 'Live V30 IR');
    await tester.pump();

    // Open dry-run confirmation dialog -> verify diff & preserved 0xFF -> Cancel does NOT write.
    final writeBtn = find.byKey(const ValueKey<String>('mvave_write_slot_button'));
    await tester.ensureVisible(writeBtn);
    await tester.tap(writeBtn);
    await tester.pumpAndSettle();

    final writeDialog = find.byKey(const ValueKey<String>('mvave_write_confirm_dialog'));
    expect(writeDialog, findsOneWidget);
    expect(find.textContaining('"Test 07" -> "Live V30 IR"'), findsOneWidget);
    expect(find.text('0xFF (preserved)'), findsOneWidget);
    expect(find.textContaining('48 kHz -> 44.1 kHz'), findsOneWidget);
    expect(
      find.descendant(of: writeDialog, matching: find.textContaining('HPF=80Hz')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey<String>('mvave_write_cancel_button')));
    await tester.pumpAndSettle();
    expect(fake.savedSlots, isEmpty);

    // Re-open dry-run dialog and confirm Write & Verify.
    await tester.ensureVisible(writeBtn);
    await tester.tap(writeBtn);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('mvave_write_confirm_button')));
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('mvave_verified_flash_banner')),
    );

    expect(find.byKey(const ValueKey<String>('mvave_verified_flash_banner')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('mvave_staged_badge')), findsNothing);
    expect(fake.savedSlots, <int>[6]);
    final writtenBlock = MvavePresetBlock.parse(fake.flashSlotBytes(6));
    expect(writtenBlock.name, 'Live V30 IR');
    expect(writtenBlock.cabOnRaw, 0xFF);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('mvave_slot_row_6')),
        matching: find.text('Live V30 IR'),
      ),
      findsOneWidget,
    );

    // Now test single-slot Restore from Backup -> clears prior Verified banner
    // immediately and restores original factory 0xFF bytes.
    final restoreBtn = find.byKey(const ValueKey<String>('mvave_restore_slot_button'));
    await tester.ensureVisible(restoreBtn);
    await tester.tap(restoreBtn);
    await tester.pump();
    expect(
      find.byKey(const ValueKey<String>('mvave_verified_flash_banner')),
      findsNothing,
    );
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('mvave_restore_confirm_dialog')),
    );
    expect(
      find.byKey(const ValueKey<String>('mvave_verified_flash_banner')),
      findsNothing,
    );
    expect(find.textContaining('"Live V30 IR" -> "Test 07"'), findsOneWidget);
    expect(find.text('0xFF (unchanged)'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('mvave_restore_confirm_button')));
    await pumpUntilFound(
      tester,
      find.textContaining('Restored Slot 07'),
    );

    expect(find.byKey(const ValueKey<String>('mvave_verified_flash_banner')), findsOneWidget);
    expect(fake.flashSlotBytes(6), originalSlot7);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey<String>('mvave_slot_row_6')),
        matching: find.text('Test 07'),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('validates slot name ASCII rules and shows opt-in warning only when cab_on == 0x00', (tester) async {
    setViewport(tester, const Size(1280, 800));
    final fake = FakeMvaveTransport(
      deviceName: 'IR-BOX_010',
      initialActiveSlot: 31, // Display slot 32 with cab_on = 0x00
      initialFlashSlots: _makeTestSlots(slot32CabOff: true),
    );
    final backupService = MvaveBackupService(baseDirectoryOverride: backupDir);
    await tester.runAsync(() async {
      await backupService.writeBackup(
        slotBlocks: List<Uint8List>.generate(32, (i) => fake.flashSlotBytes(i)),
        deviceName: 'IR-BOX_010',
        activeSlotIndex: 31,
      );
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(
          body: MvaveManagerView(
            transportFactory: () => fake,
            backupService: backupService,
            backupBaseDirectoryOverride: backupDir,
            wavPickerOverride: () async => wavPath,
          ),
        ),
      ),
    );
    await pumpUntilReady(tester);
    await tester.tap(find.byKey(const ValueKey<String>('mvave_connect_button')));
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('mvave_enable_cab_opt_in')),
    );

    // Unchecked opt-in warning appears for cab_on == 0x00.
    final cabCheck = find.byKey(const ValueKey<String>('mvave_enable_cab_opt_in'));
    expect(cabCheck, findsOneWidget);
    expect(tester.widget<CheckboxListTile>(cabCheck).value, isFalse);

    // Stage WAV.
    final loadWavBtn = find.byKey(const ValueKey<String>('mvave_load_wav_button'));
    await tester.ensureVisible(loadWavBtn);
    await tester.tap(loadWavBtn);
    await pumpUntilReady(tester);

    // >16 chars rejected.
    final nameField = find.byKey(const ValueKey<String>('mvave_slot_name_field'));
    await tester.ensureVisible(nameField);
    await tester.enterText(nameField, 'ThisNameIsWayTooLong123');
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('mvave_slot_name_error')), findsOneWidget);
    expect(
      tester.widget<FilledButton>(
        find.byKey(const ValueKey<String>('mvave_write_slot_button')),
      ).onPressed,
      isNull,
    );

    // Non-ASCII rejected.
    await tester.enterText(nameField, 'Cab™');
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('mvave_slot_name_error')), findsOneWidget);
    expect(
      tester.widget<FilledButton>(
        find.byKey(const ValueKey<String>('mvave_write_slot_button')),
      ).onPressed,
      isNull,
    );

    // Valid name re-enables Write.
    await tester.enterText(nameField, 'Slot 32 Cab');
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('mvave_slot_name_error')), findsNothing);
    expect(
      tester.widget<FilledButton>(
        find.byKey(const ValueKey<String>('mvave_write_slot_button')),
      ).onPressed,
      isNotNull,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('displays mismatch banner with Restore from Backup button on simulated flash corruption', (tester) async {
    setViewport(tester, const Size(1280, 800));
    final fake = FakeMvaveTransport(
      deviceName: 'IR-BOX_010',
      initialActiveSlot: 6,
      initialFlashSlots: _makeTestSlots(),
    );
    fake.onAfterFlashSave = (_, flashBytes) {
      flashBytes[MvavePresetLayout.irSamplesOffset + 5] ^= 0xFF;
    };
    final backupService = MvaveBackupService(baseDirectoryOverride: backupDir);
    await tester.runAsync(() async {
      await backupService.writeBackup(
        slotBlocks: List<Uint8List>.generate(32, (i) => fake.flashSlotBytes(i)),
        deviceName: 'IR-BOX_010',
        activeSlotIndex: 6,
      );
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(
          body: MvaveManagerView(
            transportFactory: () => fake,
            backupService: backupService,
            backupBaseDirectoryOverride: backupDir,
            wavPickerOverride: () async => wavPath,
          ),
        ),
      ),
    );
    await pumpUntilReady(tester);
    await tester.tap(find.byKey(const ValueKey<String>('mvave_connect_button')));
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('mvave_load_wav_button')),
    );

    final loadWavBtn = find.byKey(const ValueKey<String>('mvave_load_wav_button'));
    await tester.ensureVisible(loadWavBtn);
    await tester.tap(loadWavBtn);
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('mvave_staged_badge')),
    );

    final writeBtn = find.byKey(const ValueKey<String>('mvave_write_slot_button'));
    await tester.ensureVisible(writeBtn);
    await tester.tap(writeBtn);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('mvave_write_confirm_button')));
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('mvave_mismatch_banner')),
    );

    expect(find.byKey(const ValueKey<String>('mvave_mismatch_banner')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('mvave_mismatch_restore_button')), findsOneWidget);
    expect(find.textContaining('ir_payload'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('handles desktop drag-and-drop cleanly on MvaveManagerView', (tester) async {
    setViewport(tester, const Size(1280, 800));
    const channel = MethodChannel(FileDropService.channelName);
    final dropService = FileDropService(
      channel: channel,
      platformOverride: FileDropPlatform.linux,
    );
    addTearDown(dropService.dispose);

    final fake = FakeMvaveTransport(
      deviceName: 'IR-BOX_010',
      initialActiveSlot: 0,
      initialFlashSlots: _makeTestSlots(),
    );
    final backupService = MvaveBackupService(baseDirectoryOverride: backupDir);
    await tester.runAsync(() async {
      await backupService.writeBackup(
        slotBlocks: List<Uint8List>.generate(32, (i) => fake.flashSlotBytes(i)),
        deviceName: 'IR-BOX_010',
        activeSlotIndex: 0,
      );
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(
          body: MvaveManagerView(
            transportFactory: () => fake,
            backupService: backupService,
            backupBaseDirectoryOverride: backupDir,
            fileDropService: dropService,
          ),
        ),
      ),
    );
    await pumpUntilReady(tester);
    await tester.tap(find.byKey(const ValueKey<String>('mvave_connect_button')));
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('mvave_load_wav_button')),
    );

    Future<void> emitDrop(List<String> paths) async {
      final codec = const StandardMethodCodec();
      final bytes = codec.encodeMethodCall(
        MethodCall(FileDropService.dropMethodName, paths),
      );
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        FileDropService.channelName,
        bytes,
        (_) {},
      );
    }

    // Multiple files -> friendly error message.
    await emitDrop(<String>[wavPath, '/tmp/other.wav']);
    await pumpUntilReady(tester);
    expect(find.textContaining('Drop a single .wav file'), findsOneWidget);

    // Non-WAV -> friendly error message.
    await emitDrop(<String>['/tmp/notes.txt']);
    await pumpUntilReady(tester);
    expect(find.textContaining('Only .wav files'), findsOneWidget);

    // Single WAV -> stages locally without auto-writing.
    await emitDrop(<String>[wavPath]);
    await pumpUntilReady(tester);
    expect(find.byKey(const ValueKey<String>('mvave_staged_badge')), findsOneWidget);
    expect(fake.savedSlots, isEmpty);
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
      await pumpUntilFound(
        tester,
        find.byKey(const ValueKey<String>('mvave_slot_actions_bar')),
      );

      expect(find.text('IR-BOX_010'), findsOneWidget);

      final actionsBar = find.byKey(const ValueKey<String>('mvave_slot_actions_bar'));
      final writeBtn = find.byKey(const ValueKey<String>('mvave_write_slot_button'));
      final restoreBtn = find.byKey(const ValueKey<String>('mvave_restore_slot_button'));
      expect(actionsBar, findsOneWidget);
      expect(find.descendant(of: actionsBar, matching: writeBtn), findsOneWidget);
      expect(find.descendant(of: actionsBar, matching: restoreBtn), findsOneWidget);
      expect(find.text('Restore Slot from Backup...'), findsOneWidget);

      // Still backup-gated before a verified backup exists.
      expect(tester.widget<OutlinedButton>(restoreBtn).onPressed, isNull);

      // Restore button fits cleanly inside the viewport width with zero overflow.
      await tester.ensureVisible(restoreBtn);
      await tester.pump();
      final restoreRect = tester.getRect(restoreBtn);
      expect(restoreRect.left, greaterThanOrEqualTo(0));
      expect(restoreRect.right, lessThanOrEqualTo(size.width));
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('clears previous Verified on flash banner immediately when starting restore or new write', (tester) async {
    setViewport(tester, const Size(1280, 800));
    final fake = FakeMvaveTransport(
      deviceName: 'IR-BOX_010',
      initialActiveSlot: 6,
      initialFlashSlots: _makeTestSlots(),
    );
    final backupService = MvaveBackupService(baseDirectoryOverride: backupDir);
    await tester.runAsync(() async {
      await backupService.writeBackup(
        slotBlocks: List<Uint8List>.generate(32, (i) => fake.flashSlotBytes(i)),
        deviceName: 'IR-BOX_010',
        activeSlotIndex: 6,
      );
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(
          body: MvaveManagerView(
            transportFactory: () => fake,
            backupService: backupService,
            backupBaseDirectoryOverride: backupDir,
            wavPickerOverride: () async => wavPath,
          ),
        ),
      ),
    );
    await pumpUntilReady(tester);

    await tester.tap(find.byKey(const ValueKey<String>('mvave_connect_button')));
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('mvave_restore_slot_button')),
    );

    // At 1280x800, Restore Slot from Backup... is visible above the fold without scrolling.
    final restoreBtn = find.byKey(const ValueKey<String>('mvave_restore_slot_button'));
    final restoreRect = tester.getRect(restoreBtn);
    expect(restoreRect.top, greaterThanOrEqualTo(0));
    expect(restoreRect.bottom, lessThanOrEqualTo(800));
    expect(tester.widget<OutlinedButton>(restoreBtn).onPressed, isNotNull);

    // Stage and write to produce a Verified on flash banner.
    final loadWavBtn = find.byKey(const ValueKey<String>('mvave_load_wav_button'));
    await tester.tap(loadWavBtn);
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('mvave_staged_badge')),
    );
    await tester.tap(find.byKey(const ValueKey<String>('mvave_write_slot_button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('mvave_write_confirm_button')));
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('mvave_verified_flash_banner')),
    );
    expect(find.byKey(const ValueKey<String>('mvave_verified_flash_banner')), findsOneWidget);

    // Tapping Restore clears the previous Verified banner immediately (before
    // backup verification / dialog confirmation finishes).
    await tester.tap(restoreBtn);
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('mvave_verified_flash_banner')), findsNothing);

    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('mvave_restore_confirm_dialog')),
    );
    expect(find.byKey(const ValueKey<String>('mvave_verified_flash_banner')), findsNothing);

    await tester.tap(find.byKey(const ValueKey<String>('mvave_restore_confirm_button')));
    await pumpUntilFound(
      tester,
      find.byKey(const ValueKey<String>('mvave_verified_flash_banner')),
    );
    expect(find.textContaining('Restored Slot 07'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
