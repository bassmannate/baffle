import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:baffle/midi/fake_mvave_transport.dart';
import 'package:baffle/midi/mvave_eq_model.dart';
import 'package:baffle/midi/mvave_preset_codec.dart';
import 'package:baffle/midi/mvave_protocol.dart';
import 'package:baffle/services/mvave_backup_service.dart';
import 'package:baffle/ui/mvave_manager_view.dart';
import 'package:baffle/ui/widgets/mvave_eq_graph.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

List<Uint8List> _makeEqTestSlots() {
  final impulse = List<double>.generate(
    MvavePresetLayout.irSampleCount,
    (i) => i < 40 ? 0.8 * math.exp(-i / 10.0) * math.sin(i * 0.7) : 0.0,
  );
  return List<Uint8List>.generate(
    MvavePresetLayout.slotCount,
    (slot) => MvavePresetBlock.createBlank(
      name: 'Slot ${(slot + 1).toString().padLeft(2, '0')}',
      cabOnRaw: slot == 6 ? 0xFF : 1,
      eqOnRaw: 0,
      volume: 100,
      irSamplesNormalized: impulse,
    ).rawBytes,
  );
}

void main() {
  late Directory backupDir;

  setUp(() async {
    backupDir = await Directory.systemTemp.createTemp('baffle_mvave_eq_ui_');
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
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump();
    }
  }

  Future<void> pumpUntilFound(WidgetTester tester, Finder finder) async {
    for (int i = 0; i < 600; i++) {
      if (finder.evaluate().isNotEmpty) return;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump();
    }
  }

  Future<void> pumpWait(WidgetTester tester, [int ms = 120]) async {
    await tester.pump(Duration(milliseconds: ms));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump();
  }

  testWidgets('renders 9 color-coordinated chips & graph, drags node in 2D, adjusts sliders, tracks unsaved-edit state, reverts, and saves EQ', (tester) async {
    setViewport(tester, const Size(1280, 900));
    final fake = FakeMvaveTransport(
      deviceName: 'IR-BOX_010',
      initialActiveSlot: 6,
      initialFlashSlots: _makeEqTestSlots(),
    );
    final backupService = MvaveBackupService(baseDirectoryOverride: backupDir);
    await tester.runAsync(() async {
      await backupService.writeBackup(
        slotBlocks: List<Uint8List>.generate(32, (i) => fake.flashSlotBytes(i)),
        deviceName: 'IR-BOX_010',
        activeSlotIndex: 6,
      );
    });

    bool latestDirty = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(
          body: MvaveManagerView(
            transportFactory: () => fake,
            backupService: backupService,
            backupBaseDirectoryOverride: backupDir,
            onActivityChanged: ({required isBusy, required hasUnsavedEdits}) {
              latestDirty = hasUnsavedEdits;
            },
          ),
        ),
      ),
    );
    await pumpUntilReady(tester);
    await tester.tap(find.byKey(const ValueKey<String>('mvave_connect_button')));
    await pumpUntilFound(tester, find.byKey(const ValueKey<String>('mvave_eq_editor')));

    // All 9 color-coordinated band chips rendered.
    for (int i = 0; i < 9; i++) {
      expect(find.byKey(ValueKey<String>('mvave_eq_band_chip_$i')), findsOneWidget);
    }
    expect(find.byKey(const ValueKey<String>('mvave_eq_graph')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('mvave_eq_bypassed_badge')), findsOneWidget);
    expect(latestDirty, isFalse);

    // Select HPF chip (band 0) -> Gain & Q sliders disabled.
    final chip0 = find.byKey(const ValueKey<String>('mvave_eq_band_chip_0'));
    await tester.ensureVisible(chip0);
    await tester.tap(chip0);
    await tester.pump();
    expect(find.text('Band 1 · High-Pass'), findsOneWidget);
    expect(
      tester.widget<Slider>(find.byKey(const ValueKey<String>('mvave_eq_gain_slider'))).onChanged,
      isNull,
    );
    expect(
      tester.widget<Slider>(find.byKey(const ValueKey<String>('mvave_eq_q_slider'))).onChanged,
      isNull,
    );

    // Select Low Shelf chip (band 1) -> Gain enabled, Q disabled.
    await tester.tap(find.byKey(const ValueKey<String>('mvave_eq_band_chip_1')));
    await tester.pump();
    expect(find.text('Band 2 · Low Shelf'), findsOneWidget);
    expect(
      tester.widget<Slider>(find.byKey(const ValueKey<String>('mvave_eq_gain_slider'))).onChanged,
      isNotNull,
    );
    expect(
      tester.widget<Slider>(find.byKey(const ValueKey<String>('mvave_eq_q_slider'))).onChanged,
      isNull,
    );

    // Select Peak 3 chip (band 4, default 1 kHz, 0 dB, Q 0.5).
    await tester.tap(find.byKey(const ValueKey<String>('mvave_eq_band_chip_4')));
    await tester.pump();
    expect(find.text('Band 5 · Peak 3'), findsOneWidget);

    // Toggle global eq_on -> triggers Refresh(1) live preview & marks dirty.
    final globalSwitch = find.byKey(const ValueKey<String>('mvave_eq_global_switch'));
    await tester.ensureVisible(globalSwitch);
    await tester.tap(globalSwitch);
    await tester.pump();
    expect(latestDirty, isTrue);
    expect(find.byKey(const ValueKey<String>('mvave_eq_unsaved_badge')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('mvave_eq_bypassed_badge')), findsNothing);
    for (int i = 0; i < 60; i++) {
      if (fake.appliedRefreshModes.contains(MvaveRefreshMode.ir) &&
          fake.appliedRefreshModes.contains(MvaveRefreshMode.eq)) {
        break;
      }
      await pumpWait(tester, 40);
    }
    expect(find.byKey(const ValueKey<String>('mvave_error_banner')), findsNothing);
    expect(fake.appliedRefreshModes, contains(MvaveRefreshMode.ir));
    expect(fake.appliedRefreshModes, contains(MvaveRefreshMode.eq));

    // Toggle selected band enable switch.
    final bandSwitch = find.byKey(const ValueKey<String>('mvave_eq_band_enable_switch'));
    await tester.ensureVisible(bandSwitch);
    await tester.tap(bandSwitch);
    await tester.pump();
    expect(find.text('Enabled'), findsOneWidget);

    // 2D drag Peak 3 node right & up on graph -> updates BOTH frequency and gain!
    final graphFinder = find.byKey(const ValueKey<String>('mvave_eq_graph'));
    await tester.ensureVisible(graphFinder);
    await tester.pump();
    final graphRect = tester.getRect(graphFinder);
    final plotRect = MvaveEqGraph.plotRectForSize(graphRect.size);
    final startBand = decodeMvaveEqBands(MvaveEqBlock.factoryDefault())[4];
    final startLocal = MvaveEqGraph.nodePosition(startBand, plotRect);
    final startGlobal = graphRect.topLeft + startLocal;
    final targetGlobal = startGlobal + const Offset(55, -45);

    final gesture = await tester.startGesture(startGlobal);
    await gesture.moveTo(targetGlobal);
    await gesture.up();
    await tester.pump();

    final freqTextAfterDrag = tester
        .widget<Text>(find.byKey(const ValueKey<String>('mvave_eq_freq_value')))
        .data!;
    final gainTextAfterDrag = tester
        .widget<Text>(find.byKey(const ValueKey<String>('mvave_eq_gain_value')))
        .data!;
    expect(freqTextAfterDrag, isNot('1 kHz'));
    expect(gainTextAfterDrag, startsWith('+'));

    // Revert restores clean state.
    final revertBtn = find.byKey(const ValueKey<String>('mvave_eq_revert_button'));
    await tester.ensureVisible(revertBtn);
    await tester.tap(revertBtn);
    for (int i = 0; i < 400; i++) {
      if (!latestDirty &&
          find.byKey(const ValueKey<String>('mvave_eq_unsaved_badge')).evaluate().isEmpty) {
        break;
      }
      await pumpWait(tester, 10);
    }
    expect(latestDirty, isFalse);
    expect(find.byKey(const ValueKey<String>('mvave_eq_unsaved_badge')), findsNothing);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey<String>('mvave_eq_freq_value'))).data,
      '1 kHz',
    );
    expect(
      tester.widget<Text>(find.byKey(const ValueKey<String>('mvave_eq_gain_value'))).data,
      '0.0 dB',
    );

    // Disable Live Preview -> edit stays local (no additional MIDI refresh sent).
    final liveSwitch = find.byKey(const ValueKey<String>('mvave_eq_live_preview_switch'));
    await tester.ensureVisible(liveSwitch);
    await tester.tap(liveSwitch);
    await tester.pump();
    final refreshesBeforeLocalEdit = fake.appliedRefreshModes.length;

    await tester.ensureVisible(globalSwitch);
    await tester.tap(globalSwitch);
    await tester.pumpAndSettle();
    await tester.ensureVisible(bandSwitch);
    await tester.tap(bandSwitch);
    await tester.pumpAndSettle();
    final gainSlider = find.byKey(const ValueKey<String>('mvave_eq_gain_slider'));
    await tester.ensureVisible(gainSlider);
    await tester.pumpAndSettle();
    await tester.drag(gainSlider, const Offset(40, 0));
    await tester.pump();
    await pumpWait(tester, 120);
    expect(fake.appliedRefreshModes.length, refreshesBeforeLocalEdit);

    // Save EQ -> opens confirmation dialog -> confirm persists to flash & verifies!
    final saveBtn = find.byKey(const ValueKey<String>('mvave_eq_save_button'));
    await tester.ensureVisible(saveBtn);
    await tester.tap(saveBtn);
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey<String>('mvave_eq_save_confirm_dialog')), findsOneWidget);
    expect(find.textContaining('0xFF (preserved)'), findsWidgets);
    await tester.tap(find.byKey(const ValueKey<String>('mvave_eq_save_confirm_button')));
    await pumpUntilFound(tester, find.byKey(const ValueKey<String>('mvave_verified_flash_banner')));

    expect(find.textContaining('Saved 9-band EQ for Slot 07'), findsOneWidget);
    expect(latestDirty, isFalse);
    final saved = MvavePresetBlock.parse(fake.flashSlotBytes(6));
    expect(saved.eqOnRaw, 1);
    expect(saved.cabOnRaw, 0xFF);
    expect(saved.eq.reservedByte, 0xFF);
    expect(saved.eq.bandEnable[4], 1);
    expect(saved.eq.peakGainTenthsDb[2], greaterThan(0));
    expect(tester.takeException(), isNull);
  });

  testWidgets('renders EQ editor cleanly with zero overflow at 390x844', (tester) async {
    setViewport(tester, const Size(390, 844));
    final fake = FakeMvaveTransport(
      deviceName: 'IR-BOX_010',
      initialActiveSlot: 0,
      initialFlashSlots: _makeEqTestSlots(),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(
          body: MvaveManagerView(
            transportFactory: () => fake,
            backupBaseDirectoryOverride: backupDir,
          ),
        ),
      ),
    );
    await pumpUntilReady(tester);
    await tester.tap(find.byKey(const ValueKey<String>('mvave_connect_button')));
    await pumpUntilFound(tester, find.byKey(const ValueKey<String>('mvave_eq_editor')));

    await tester.ensureVisible(find.byKey(const ValueKey<String>('mvave_eq_save_button')));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}

