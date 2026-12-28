import 'dart:io';
import 'dart:math' as math;

import 'package:baffle/midi/fake_mvave_transport.dart';
import 'package:baffle/midi/mvave_eq_model.dart';
import 'package:baffle/midi/mvave_preset_codec.dart';
import 'package:baffle/midi/mvave_protocol.dart';
import 'package:baffle/services/mvave_backup_service.dart';
import 'package:baffle/ui/mvave_manager_view.dart';
import 'package:baffle/ui/widgets/mvave_eq_editor.dart';
import 'package:baffle/ui/widgets/mvave_eq_graph.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

List<Uint8List> _makeEqInteractionSlots() {
  final impulse = List<double>.generate(
    MvavePresetLayout.irSampleCount,
    (i) => i < 40 ? 0.8 * math.exp(-i / 10.0) * math.sin(i * 0.7) : 0.0,
  );
  return List<Uint8List>.generate(
    MvavePresetLayout.slotCount,
    (slot) => MvavePresetBlock.createBlank(
      name: 'Slot ${(slot + 1).toString().padLeft(2, '0')}',
      cabOnRaw: slot == 6 ? 0xFF : 1,
      eqOnRaw: 1,
      volume: 100,
      irSamplesNormalized: impulse,
    ).rawBytes,
  );
}

class _EqEditorTestHarness extends StatefulWidget {
  const _EqEditorTestHarness({
    super.key,
    required this.initialEq,
    this.initialSelectedBand = 4, // Peak 3 (1 kHz, 0 dB, Q 0.5)
    this.hasVerifiedBackup = true,
    this.isBusy = false,
    this.scrollController,
  });

  final MvaveEqBlock initialEq;
  final int initialSelectedBand;
  final bool hasVerifiedBackup;
  final bool isBusy;
  final ScrollController? scrollController;

  @override
  State<_EqEditorTestHarness> createState() => _EqEditorTestHarnessState();
}

class _EqEditorTestHarnessState extends State<_EqEditorTestHarness> {
  late MvaveEqBlock _eq;
  late int _selectedBand;

  MvaveEqBlock get currentEq => _eq;
  int get selectedBand => _selectedBand;

  @override
  void initState() {
    super.initState();
    _eq = widget.initialEq;
    _selectedBand = widget.initialSelectedBand;
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      theme: ThemeData.dark(useMaterial3: true),
      home: Scaffold(
        body: SingleChildScrollView(
          key: const ValueKey<String>('test_parent_scroll'),
          controller: widget.scrollController,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                const SizedBox(height: 120),
                MvaveEqEditor(
                  eqBlock: _eq,
                  eqOnRaw: 1,
                  selectedBandIndex: _selectedBand,
                  livePreviewEnabled: true,
                  hasVerifiedBackup: widget.hasVerifiedBackup,
                  hasUnsavedChanges: _eq != widget.initialEq,
                  isBusy: widget.isBusy,
                  isSaving: false,
                  onSelectedBandChanged: (idx) {
                    setState(() => _selectedBand = idx);
                  },
                  onBandChanged: (band) {
                    setState(() => _eq = updateMvaveEqBand(_eq, band));
                  },
                  onGlobalEqEnabledChanged: (_) {},
                  onLivePreviewChanged: (_) {},
                  onRevert: () => setState(() => _eq = widget.initialEq),
                  onSave: () {},
                ),
                const SizedBox(height: 600),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

void _setViewport(WidgetTester tester, Size size) {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = size;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

Future<void> _sendWheel(
  WidgetTester tester,
  Offset position,
  double dy, {
  double dx = 0.0,
  PointerDeviceKind kind = PointerDeviceKind.mouse,
  Duration timeStamp = Duration.zero,
}) async {
  tester.binding.handlePointerEvent(
    PointerScrollEvent(
      position: position,
      scrollDelta: Offset(dx, dy),
      kind: kind,
      timeStamp: timeStamp,
    ),
  );
  await tester.pump();
}

int _nextTrackpadPointerId = 500;

Future<void> _sendTrackpadPan(
  WidgetTester tester,
  Offset position,
  List<Offset> panDeltas, {
  Duration stepDuration = const Duration(milliseconds: 16),
}) async {
  final pointer = _nextTrackpadPointerId++;
  var timeStamp = const Duration(milliseconds: 100);
  tester.binding.handlePointerEvent(
    PointerPanZoomStartEvent(
      pointer: pointer,
      position: position,
      timeStamp: timeStamp,
    ),
  );
  await tester.pump();

  Offset cumulativePan = Offset.zero;
  for (final delta in panDeltas) {
    timeStamp += stepDuration;
    cumulativePan += delta;
    tester.binding.handlePointerEvent(
      PointerPanZoomUpdateEvent(
        pointer: pointer,
        position: position,
        pan: cumulativePan,
        panDelta: delta,
        timeStamp: timeStamp,
      ),
    );
    await tester.pump();
  }

  timeStamp += stepDuration;
  tester.binding.handlePointerEvent(
    PointerPanZoomEndEvent(
      pointer: pointer,
      position: position,
      timeStamp: timeStamp,
    ),
  );
  await tester.pump();
}

Offset _nodeGlobalCenter(
  WidgetTester tester,
  MvaveEqBlock eq,
  int bandIndex,
) {
  final graphRect =
      tester.getRect(find.byKey(const ValueKey<String>('mvave_eq_graph')));
  final plotRect = MvaveEqGraph.plotRectForSize(graphRect.size);
  final band = decodeMvaveEqBands(eq)[bandIndex];
  return graphRect.topLeft + MvaveEqGraph.nodePosition(band, plotRect);
}

void main() {
  const desktopVariant = TargetPlatformVariant(<TargetPlatform>{
    TargetPlatform.linux,
    TargetPlatform.windows,
  });

  group('Desktop scroll-wheel on EQ sliders (Linux & Windows)', () {
    testWidgets(
      'wheel up/down updates Freq, Gain, and Q, caps large flicks, clamps at bounds, and keeps parent scroll fixed',
      (tester) async {
        _setViewport(tester, const Size(960, 720));
        final scrollController = ScrollController(initialScrollOffset: 100);
        addTearDown(scrollController.dispose);

        final harnessKey = GlobalKey<_EqEditorTestHarnessState>();
        await tester.pumpWidget(
          _EqEditorTestHarness(
            key: harnessKey,
            initialEq: MvaveEqBlock.factoryDefault(),
            initialSelectedBand: 4, // Band 5 · Peak 3 (1000 Hz, 0.0 dB, Q 0.5)
            scrollController: scrollController,
          ),
        );
        await tester.pumpAndSettle();

        final freqSlider =
            find.byKey(const ValueKey<String>('mvave_eq_freq_slider'));
        final gainSlider =
            find.byKey(const ValueKey<String>('mvave_eq_gain_slider'));
        final qSlider = find.byKey(const ValueKey<String>('mvave_eq_q_slider'));

        await tester.ensureVisible(
          find.byKey(const ValueKey<String>('mvave_eq_selected_band_card')),
        );
        await tester.pump();
        final scrollBefore = scrollController.offset;

        // Frequency: wheel up increases, wheel down decreases, parent scroll stays put.
        final freqCenter = tester.getCenter(freqSlider);
        await _sendWheel(tester, freqCenter, -120);
        final freqAfterUp =
            decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4]
                .frequencyHz;
        expect(freqAfterUp, greaterThan(1000));
        expect(scrollController.offset, equals(scrollBefore));

        await _sendWheel(tester, freqCenter, 120);
        final freqAfterDown =
            decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4]
                .frequencyHz;
        expect(freqAfterDown, lessThan(freqAfterUp));
        expect(scrollController.offset, equals(scrollBefore));

        // Large flick does not jump end-to-end.
        await _sendWheel(tester, freqCenter, -5000);
        final freqAfterFlick =
            decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4]
                .frequencyHz;
        expect(freqAfterFlick, greaterThan(freqAfterDown));
        expect(freqAfterFlick, lessThan(MvaveEqLimits.maxFreqHz));

        // Gain: +0.5 dB up, -0.5 dB down, parent scroll stays put.
        final gainCenter = tester.getCenter(gainSlider);
        await _sendWheel(tester, gainCenter, -120);
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4]
              .gainTenthsDb,
          5,
        );
        expect(scrollController.offset, equals(scrollBefore));

        await _sendWheel(tester, gainCenter, 120);
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4]
              .gainTenthsDb,
          0,
        );
        expect(scrollController.offset, equals(scrollBefore));

        // Q: wheel up increases (0.5 -> 0.6), wheel down decreases (0.6 -> 0.5).
        final qCenter = tester.getCenter(qSlider);
        await _sendWheel(tester, qCenter, -120);
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4].qTenths,
          6,
        );
        expect(scrollController.offset, equals(scrollBefore));

        await _sendWheel(tester, qCenter, 120);
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4].qTenths,
          5,
        );
        expect(scrollController.offset, equals(scrollBefore));

        // Verify min/max clamping for Freq, Gain, and Q.
        for (int i = 0; i < 40; i++) {
          await _sendWheel(tester, gainCenter, -360);
        }
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4]
              .gainTenthsDb,
          MvaveEqLimits.maxGainTenthsDb,
        );
        for (int i = 0; i < 40; i++) {
          await _sendWheel(tester, gainCenter, 360);
        }
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4]
              .gainTenthsDb,
          MvaveEqLimits.minGainTenthsDb,
        );

        for (int i = 0; i < 40; i++) {
          await _sendWheel(tester, qCenter, -360);
        }
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4].qTenths,
          MvaveEqLimits.maxQTenths,
        );
        for (int i = 0; i < 40; i++) {
          await _sendWheel(tester, qCenter, 360);
        }
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4].qTenths,
          MvaveEqLimits.minQTenths,
        );

        for (int i = 0; i < 40; i++) {
          await _sendWheel(tester, freqCenter, -360);
        }
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4].frequencyHz,
          MvaveEqLimits.maxFreqHz,
        );
        for (int i = 0; i < 40; i++) {
          await _sendWheel(tester, freqCenter, 360);
        }
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4].frequencyHz,
          MvaveEqLimits.minFreqHz,
        );
        expect(scrollController.offset, equals(scrollBefore));
        expect(
          harnessKey.currentState!.currentEq.reservedByte,
          0xFF,
        );
      },
      variant: desktopVariant,
    );

    testWidgets(
      'disabled/locked sliders do not mutate and let scroll bubble to parent',
      (tester) async {
        _setViewport(tester, const Size(960, 560));
        final scrollController = ScrollController(initialScrollOffset: 60);
        addTearDown(scrollController.dispose);

        // Read-only (no verified backup): all sliders disabled.
        final lockedKey = GlobalKey<_EqEditorTestHarnessState>();
        await tester.pumpWidget(
          _EqEditorTestHarness(
            key: lockedKey,
            initialEq: MvaveEqBlock.factoryDefault(),
            initialSelectedBand: 4,
            hasVerifiedBackup: false,
            scrollController: scrollController,
          ),
        );
        await tester.pumpAndSettle();

        final freqSlider =
            find.byKey(const ValueKey<String>('mvave_eq_freq_slider'));
        final gainSlider =
            find.byKey(const ValueKey<String>('mvave_eq_gain_slider'));
        final qSlider = find.byKey(const ValueKey<String>('mvave_eq_q_slider'));
        final bandCard =
            find.byKey(const ValueKey<String>('mvave_eq_selected_band_card'));
        await tester.ensureVisible(bandCard);
        await tester.pump();

        final eqBefore = lockedKey.currentState!.currentEq;
        final scrollBefore = scrollController.offset;

        await _sendWheel(tester, tester.getCenter(freqSlider), 120);
        await _sendWheel(tester, tester.getCenter(gainSlider), 120);
        await _sendWheel(tester, tester.getCenter(qSlider), 120);

        expect(lockedKey.currentState!.currentEq, equals(eqBefore));
        expect(scrollController.offset, greaterThan(scrollBefore));

        // Band 1 (HPF) enabled editor: Gain & Q are disabled for HPF -> scroll bubbles.
        final hpfScrollController = ScrollController(initialScrollOffset: 60);
        addTearDown(hpfScrollController.dispose);
        final hpfKey = GlobalKey<_EqEditorTestHarnessState>();
        await tester.pumpWidget(
          _EqEditorTestHarness(
            key: hpfKey,
            initialEq: MvaveEqBlock.factoryDefault(),
            initialSelectedBand: 0, // HPF
            hasVerifiedBackup: true,
            scrollController: hpfScrollController,
          ),
        );
        await tester.pumpAndSettle();

        await tester.ensureVisible(bandCard);
        await tester.pump();
        final hpfEqBefore = hpfKey.currentState!.currentEq;
        final hpfScrollBefore = hpfScrollController.offset;

        await _sendWheel(tester, tester.getCenter(gainSlider), 120);
        await _sendWheel(tester, tester.getCenter(qSlider), 120);

        expect(hpfKey.currentState!.currentEq, equals(hpfEqBefore));
        expect(hpfScrollController.offset, greaterThan(hpfScrollBefore));

        // Busy state (`isBusy: true`) disables all sliders and lets scroll bubble.
        final busyScrollController = ScrollController(initialScrollOffset: 60);
        addTearDown(busyScrollController.dispose);
        final busyKey = GlobalKey<_EqEditorTestHarnessState>();
        await tester.pumpWidget(
          _EqEditorTestHarness(
            key: busyKey,
            initialEq: MvaveEqBlock.factoryDefault(),
            initialSelectedBand: 4,
            hasVerifiedBackup: true,
            isBusy: true,
            scrollController: busyScrollController,
          ),
        );
        await tester.pumpAndSettle();

        await tester.ensureVisible(bandCard);
        await tester.pump();
        final busyEqBefore = busyKey.currentState!.currentEq;
        final busyScrollBefore = busyScrollController.offset;

        await _sendWheel(tester, tester.getCenter(freqSlider), 120);
        await _sendWheel(tester, tester.getCenter(gainSlider), 120);
        await _sendWheel(tester, tester.getCenter(qSlider), 120);

        expect(busyKey.currentState!.currentEq, equals(busyEqBefore));
        expect(busyScrollController.offset, greaterThan(busyScrollBefore));
      },
      variant: desktopVariant,
    );
  });

  group('Desktop hover + scroll-wheel Q on 2D EQ graph nodes (Linux & Windows)',
      () {
    testWidgets(
      'hovering Peak node and scrolling updates Q, selects hovered node, keeps parent scroll fixed, and passes through off-node / non-Q-node scrolls',
      (tester) async {
        _setViewport(tester, const Size(960, 560));
        final scrollController = ScrollController(initialScrollOffset: 80);
        addTearDown(scrollController.dispose);

        final harnessKey = GlobalKey<_EqEditorTestHarnessState>();
        await tester.pumpWidget(
          _EqEditorTestHarness(
            key: harnessKey,
            initialEq: MvaveEqBlock.factoryDefault(),
            initialSelectedBand: 2, // Start on Peak 1 (index 2)
            scrollController: scrollController,
          ),
        );
        await tester.pumpAndSettle();

        final graphFinder =
            find.byKey(const ValueKey<String>('mvave_eq_graph'));
        await tester.ensureVisible(graphFinder);
        await tester.pump();
        final scrollBefore = scrollController.offset;

        // Hover over Peak 3 (band index 4, default 1 kHz, 0 dB, Q 0.5) which is NOT selected.
        final peak3Pos = _nodeGlobalCenter(
          tester,
          harnessKey.currentState!.currentEq,
          4,
        );
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: peak3Pos);
        await mouse.moveTo(peak3Pos);
        await tester.pump();

        // Scroll up -> increases Q (0.5 -> 0.6), selects Peak 3, parent stays put!
        await _sendWheel(tester, peak3Pos, -120);
        expect(harnessKey.currentState!.selectedBand, 4);
        expect(find.text('Band 5 · Peak 3'), findsOneWidget);
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4].qTenths,
          6,
        );
        expect(scrollController.offset, equals(scrollBefore));

        // Scroll down -> decreases Q (0.6 -> 0.5), parent stays put!
        await _sendWheel(tester, peak3Pos, 120);
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4].qTenths,
          5,
        );
        expect(scrollController.offset, equals(scrollBefore));

        // Hover over non-Q-editable Low Shelf node (band index 1) -> does NOT mutate Q, does NOT select, passes scroll to parent!
        final lowShelfPos = _nodeGlobalCenter(
          tester,
          harnessKey.currentState!.currentEq,
          1,
        );
        await mouse.moveTo(lowShelfPos);
        await tester.pump();
        final eqBeforeShelfWheel = harnessKey.currentState!.currentEq;

        await _sendWheel(tester, lowShelfPos, 120);
        expect(harnessKey.currentState!.currentEq, equals(eqBeforeShelfWheel));
        expect(harnessKey.currentState!.selectedBand, 4);
        expect(scrollController.offset, greaterThan(scrollBefore));

        // Move to empty graph space (ensure graph is visible first so emptyPos is on-screen) -> passes scroll through!
        await tester.ensureVisible(graphFinder);
        await tester.pump();
        final scrollBeforeEmpty = scrollController.offset;
        final graphRect = tester.getRect(graphFinder);
        final emptyPos = Offset(graphRect.right - 20, graphRect.top + 22);
        await mouse.moveTo(emptyPos);
        await tester.pump();

        await _sendWheel(tester, emptyPos, 120);
        expect(harnessKey.currentState!.currentEq, equals(eqBeforeShelfWheel));
        expect(scrollController.offset, greaterThan(scrollBeforeEmpty));

        await mouse.removePointer();
      },
      variant: desktopVariant,
    );

    testWidgets(
      'desktop 2D single-finger tap/drag continues working and Android pinch is inactive on desktop',
      (tester) async {
        _setViewport(tester, const Size(960, 720));
        final harnessKey = GlobalKey<_EqEditorTestHarnessState>();
        await tester.pumpWidget(
          _EqEditorTestHarness(
            key: harnessKey,
            initialEq: MvaveEqBlock.factoryDefault(),
            initialSelectedBand: 4, // Peak 3 (1 kHz, 0 dB, Q 0.5)
          ),
        );
        await tester.pumpAndSettle();

        final graphRect = tester
            .getRect(find.byKey(const ValueKey<String>('mvave_eq_graph')));

        // 2-finger pinch on empty graph space on desktop must NOT mutate Q.
        final f1 = await tester.startGesture(
          Offset(graphRect.left + 80, graphRect.top + 35),
        );
        final f2 = await tester.startGesture(
          Offset(graphRect.right - 80, graphRect.top + 35),
        );
        await f1.moveTo(Offset(graphRect.center.dx - 20, graphRect.top + 35));
        await f2.moveTo(Offset(graphRect.center.dx + 20, graphRect.top + 35));
        await f1.up();
        await f2.up();
        await tester.pump();
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4].qTenths,
          5,
        );

        // Single-finger drag on Peak 3 still moves Freq & Gain cleanly.
        final startPos = _nodeGlobalCenter(
          tester,
          harnessKey.currentState!.currentEq,
          4,
        );
        final drag = await tester.startGesture(startPos);
        await drag.moveTo(startPos + const Offset(50, -35));
        await drag.up();
        await tester.pump();

        final dragged =
            decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4];
        expect(dragged.frequencyHz, greaterThan(1000));
        expect(dragged.gainTenthsDb, greaterThan(0));
      },
      variant: desktopVariant,
    );
  });

  group('Android platform behavior: wheel inactive & two-finger pinch-to-Q', () {
    testWidgets(
      'desktop wheel behavior is inactive on Android for sliders and graph nodes',
      (tester) async {
        _setViewport(tester, const Size(420, 844));
        final scrollController = ScrollController(initialScrollOffset: 60);
        addTearDown(scrollController.dispose);

        final harnessKey = GlobalKey<_EqEditorTestHarnessState>();
        await tester.pumpWidget(
          _EqEditorTestHarness(
            key: harnessKey,
            initialEq: MvaveEqBlock.factoryDefault(),
            initialSelectedBand: 4,
            scrollController: scrollController,
          ),
        );
        await tester.pumpAndSettle();

        final eqBefore = harnessKey.currentState!.currentEq;
        final peak3Pos = _nodeGlobalCenter(tester, eqBefore, 4);
        await _sendWheel(tester, peak3Pos, -120);
        expect(harnessKey.currentState!.currentEq, equals(eqBefore));

        final freqSlider =
            find.byKey(const ValueKey<String>('mvave_eq_freq_slider'));
        final gainSlider =
            find.byKey(const ValueKey<String>('mvave_eq_gain_slider'));
        final qSlider = find.byKey(const ValueKey<String>('mvave_eq_q_slider'));
        await tester.ensureVisible(
          find.byKey(const ValueKey<String>('mvave_eq_selected_band_card')),
        );
        await tester.pump();

        await _sendWheel(tester, tester.getCenter(freqSlider), -120);
        await _sendWheel(tester, tester.getCenter(gainSlider), -120);
        await _sendWheel(tester, tester.getCenter(qSlider), -120);
        expect(harnessKey.currentState!.currentEq, equals(eqBefore));
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets(
      'two-finger pinch-in increases Q, pinch-out decreases Q, clamps at bounds, freezes Freq/Gain during pinch and after lifting one finger, and allows fresh single-finger tap/drag',
      (tester) async {
        _setViewport(tester, const Size(420, 844));
        final harnessKey = GlobalKey<_EqEditorTestHarnessState>();
        await tester.pumpWidget(
          _EqEditorTestHarness(
            key: harnessKey,
            initialEq: MvaveEqBlock.factoryDefault(),
            initialSelectedBand: 4, // Peak 3 (1000 Hz, 0.0 dB, Q 0.5)
          ),
        );
        await tester.pumpAndSettle();

        final graphFinder =
            find.byKey(const ValueKey<String>('mvave_eq_graph'));
        await tester.ensureVisible(graphFinder);
        await tester.pump();
        final graphRect = tester.getRect(graphFinder);

        // 1) Pinch IN (scale = 0.5 -> Q 0.5 / 0.5 = 1.0 -> qTenths = 10),
        // starting Finger 1 directly ON Peak 3 node to verify Freq/Gain freeze!
        final peak3Start = _nodeGlobalCenter(
          tester,
          harnessKey.currentState!.currentEq,
          4,
        );
        final finger1Start = peak3Start;
        final finger2Start = Offset(
          math.min(graphRect.right - 20, peak3Start.dx + 120),
          peak3Start.dy,
        );
        final startSpan = (finger2Start - finger1Start).distance;

        final f1 = await tester.startGesture(finger1Start);
        final f2 = await tester.startGesture(finger2Start);

        // Move both fingers closer together (half distance -> scale ~ 0.5).
        final mid = Offset(
          (finger1Start.dx + finger2Start.dx) / 2,
          peak3Start.dy,
        );
        await f1.moveTo(Offset(mid.dx - startSpan * 0.25, mid.dy - 25));
        await f2.moveTo(Offset(mid.dx + startSpan * 0.25, mid.dy - 25));
        await tester.pump();

        var band4 = decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4];
        expect(band4.qTenths, 10); // Q 1.0
        // Freq and Gain must remain completely frozen during pinch!
        expect(band4.frequencyHz, 1000);
        expect(band4.gainTenthsDb, 0);

        // Lift finger 2, then move remaining finger 1 dramatically -> Freq/Gain MUST stay frozen!
        await f2.up();
        await tester.pump();
        await f1.moveTo(peak3Start + const Offset(80, -60));
        await tester.pump();

        band4 = decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4];
        expect(band4.qTenths, 10);
        expect(band4.frequencyHz, 1000);
        expect(band4.gainTenthsDb, 0);

        // Lift finger 1 so all fingers are up.
        await f1.up();
        await tester.pump();

        // 2) Pinch OUT (spread fingers apart, scale = 2.0 -> Q 1.0 / 2.0 = 0.5 -> qTenths = 5).
        final pOut1 = await tester.startGesture(
          Offset(graphRect.center.dx - 40, graphRect.top + 40),
        );
        final pOut2 = await tester.startGesture(
          Offset(graphRect.center.dx + 40, graphRect.top + 40),
        );
        await pOut1.moveTo(Offset(graphRect.center.dx - 80, graphRect.top + 40));
        await pOut2.moveTo(Offset(graphRect.center.dx + 80, graphRect.top + 40));
        await pOut1.up();
        await pOut2.up();
        await tester.pump();

        band4 = decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4];
        expect(band4.qTenths, 5); // Q 0.5
        expect(band4.frequencyHz, 1000);
        expect(band4.gainTenthsDb, 0);

        // 3) Clamp to max Q (16.0) on extreme pinch-in, then min Q (0.1) on extreme pinch-out.
        final pMax1 = await tester.startGesture(
          Offset(graphRect.left + 40, graphRect.top + 40),
        );
        final pMax2 = await tester.startGesture(
          Offset(graphRect.right - 40, graphRect.top + 40),
        );
        await pMax1.moveTo(Offset(graphRect.center.dx - 2, graphRect.top + 40));
        await pMax2.moveTo(Offset(graphRect.center.dx + 2, graphRect.top + 40));
        await pMax1.up();
        await pMax2.up();
        await tester.pump();
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4].qTenths,
          MvaveEqLimits.maxQTenths,
        );

        // Pinch out repeatedly to clamp cleanly to min Q (0.1).
        for (int i = 0; i < 3; i++) {
          final pMin1 = await tester.startGesture(
            Offset(graphRect.center.dx - 8, graphRect.top + 40),
          );
          final pMin2 = await tester.startGesture(
            Offset(graphRect.center.dx + 8, graphRect.top + 40),
          );
          await pMin1.moveTo(Offset(graphRect.left + 20, graphRect.top + 40));
          await pMin2.moveTo(Offset(graphRect.right - 20, graphRect.top + 40));
          await pMin1.up();
          await pMin2.up();
          await tester.pump();
        }
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4].qTenths,
          MvaveEqLimits.minQTenths,
        );

        // 4) Fresh single-finger tap selects another node, and fresh single-finger drag moves Freq/Gain.
        final peak2Pos = _nodeGlobalCenter(
          tester,
          harnessKey.currentState!.currentEq,
          3,
        );
        final tap = await tester.startGesture(peak2Pos);
        await tap.up();
        await tester.pump();
        expect(harnessKey.currentState!.selectedBand, 3);

        final drag = await tester.startGesture(peak2Pos);
        await drag.moveTo(peak2Pos + const Offset(45, -35));
        await drag.up();
        await tester.pump();
        final draggedBand3 =
            decodeMvaveEqBands(harnessKey.currentState!.currentEq)[3];
        expect(draggedBand3.frequencyHz, greaterThan(500));
        expect(draggedBand3.gainTenthsDb, greaterThan(0));
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets(
      'Android pinch is ignored when selected band has no editable Q or editor is read-only',
      (tester) async {
        _setViewport(tester, const Size(420, 844));
        final harnessKey = GlobalKey<_EqEditorTestHarnessState>();
        await tester.pumpWidget(
          _EqEditorTestHarness(
            key: harnessKey,
            initialEq: MvaveEqBlock.factoryDefault(),
            initialSelectedBand: 1, // Low Shelf (supportsQ == false)
          ),
        );
        await tester.pumpAndSettle();

        final eqBefore = harnessKey.currentState!.currentEq;
        final graphRect = tester
            .getRect(find.byKey(const ValueKey<String>('mvave_eq_graph')));

        final f1 = await tester.startGesture(
          Offset(graphRect.left + 60, graphRect.top + 40),
        );
        final f2 = await tester.startGesture(
          Offset(graphRect.right - 60, graphRect.top + 40),
        );
        await f1.moveTo(Offset(graphRect.center.dx - 20, graphRect.top + 40));
        await f2.moveTo(Offset(graphRect.center.dx + 20, graphRect.top + 40));
        await f1.up();
        await f2.up();
        await tester.pump();

        expect(harnessKey.currentState!.currentEq, equals(eqBefore));

        // Read-only (no backup) on Peak 3 also ignores pinch cleanly.
        final lockedKey = GlobalKey<_EqEditorTestHarnessState>();
        await tester.pumpWidget(
          _EqEditorTestHarness(
            key: lockedKey,
            initialEq: MvaveEqBlock.factoryDefault(),
            initialSelectedBand: 4, // Peak 3
            hasVerifiedBackup: false,
          ),
        );
        await tester.pumpAndSettle();

        final lockedBefore = lockedKey.currentState!.currentEq;
        final l1 = await tester.startGesture(
          Offset(graphRect.left + 60, graphRect.top + 40),
        );
        final l2 = await tester.startGesture(
          Offset(graphRect.right - 60, graphRect.top + 40),
        );
        await l1.moveTo(Offset(graphRect.center.dx - 20, graphRect.top + 40));
        await l2.moveTo(Offset(graphRect.center.dx + 20, graphRect.top + 40));
        await l1.up();
        await l2.up();
        await tester.pump();

        expect(lockedKey.currentState!.currentEq, equals(lockedBefore));
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  });

  group('End-to-end MvaveManagerView throttled preview & dirty-tracking', () {
    late Directory backupDir;

    setUp(() async {
      backupDir = await Directory.systemTemp.createTemp('baffle_eq_wheel_e2e_');
    });

    tearDown(() async {
      if (await backupDir.exists()) {
        await backupDir.delete(recursive: true);
      }
    });

    testWidgets(
      'rapid desktop wheel ticks coalesce through MvaveEqPreviewThrottler and mark unsaved edits without unthrottled MIDI writes',
      (tester) async {
        _setViewport(tester, const Size(1280, 900));
        final fake = FakeMvaveTransport(
          deviceName: 'IR-BOX_010',
          initialActiveSlot: 6,
          initialFlashSlots: _makeEqInteractionSlots(),
        );
        final backupService = MvaveBackupService(baseDirectoryOverride: backupDir);
        await tester.runAsync(() async {
          await backupService.writeBackup(
            slotBlocks:
                List<Uint8List>.generate(32, (i) => fake.flashSlotBytes(i)),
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
                onActivityChanged: ({
                  required isBusy,
                  required hasUnsavedEdits,
                }) {
                  latestDirty = hasUnsavedEdits;
                },
              ),
            ),
          ),
        );

        for (int i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump();
        }
        await tester.tap(
          find.byKey(const ValueKey<String>('mvave_connect_button')),
        );
        for (int i = 0; i < 600; i++) {
          if (find
              .byKey(const ValueKey<String>('mvave_eq_editor'))
              .evaluate()
              .isNotEmpty) {
            break;
          }
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump();
        }

        final gainSlider =
            find.byKey(const ValueKey<String>('mvave_eq_gain_slider'));
        await tester.ensureVisible(gainSlider);
        await tester.pump();

        final refreshesBefore = fake.appliedRefreshModes.length;
        final gainCenter = tester.getCenter(gainSlider);

        // Fire 6 rapid wheel ticks synchronously before throttler interval elapses.
        for (int i = 0; i < 6; i++) {
          await _sendWheel(tester, gainCenter, -120);
        }

        expect(latestDirty, isTrue);
        expect(
          find.byKey(const ValueKey<String>('mvave_eq_unsaved_badge')),
          findsOneWidget,
        );
        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey<String>('mvave_eq_gain_value')),
              )
              .data,
          '+3.0 dB',
        );
        // Zero unthrottled synchronous MIDI writes fired per tick.
        expect(fake.appliedRefreshModes.length, refreshesBefore);

        // Let coalescing throttler flush once -> Refresh(2) sent cleanly, flash untouched.
        for (int i = 0; i < 40; i++) {
          await tester.pump(const Duration(milliseconds: 10));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump();
          if (fake.appliedRefreshModes.length > refreshesBefore) {
            break;
          }
        }
        expect(fake.appliedRefreshModes.length, refreshesBefore + 1);
        expect(fake.appliedRefreshModes.last, MvaveRefreshMode.eq);
        expect(fake.savedSlots, isEmpty);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.linux),
    );
  });

  group('Desktop touchpad PointerPanZoom*, smooth scroll & Shift+scroll fine mode (Linux & Windows)', () {
    testWidgets(
      'trackpad PointerPanZoom* scroll up/down adjusts Freq, Gain, and Q sliders and keeps parent pane stationary',
      (tester) async {
        _setViewport(tester, const Size(960, 720));
        final scrollController = ScrollController(initialScrollOffset: 100);
        addTearDown(scrollController.dispose);

        final harnessKey = GlobalKey<_EqEditorTestHarnessState>();
        await tester.pumpWidget(
          _EqEditorTestHarness(
            key: harnessKey,
            initialEq: MvaveEqBlock.factoryDefault(),
            initialSelectedBand: 4, // Peak 3 (1000 Hz, 0.0 dB, Q 0.5)
            scrollController: scrollController,
          ),
        );
        await tester.pumpAndSettle();

        final bandCard =
            find.byKey(const ValueKey<String>('mvave_eq_selected_band_card'));
        final freqSlider =
            find.byKey(const ValueKey<String>('mvave_eq_freq_slider'));
        final gainSlider =
            find.byKey(const ValueKey<String>('mvave_eq_gain_slider'));
        final qSlider = find.byKey(const ValueKey<String>('mvave_eq_q_slider'));

        await tester.ensureVisible(bandCard);
        await tester.pump();
        final scrollBefore = scrollController.offset;

        // Frequency: panDelta.dy > 0 (scroll view up) increases; panDelta.dy < 0 decreases.
        final freqCenter = tester.getCenter(freqSlider);
        await _sendTrackpadPan(
          tester,
          freqCenter,
          const <Offset>[Offset(0, 16), Offset(0, 16)], // +32 -> +1 notch
        );
        final freqAfterUp =
            decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4]
                .frequencyHz;
        expect(freqAfterUp, greaterThan(1000));
        expect(scrollController.offset, equals(scrollBefore));

        await _sendTrackpadPan(
          tester,
          freqCenter,
          const <Offset>[Offset(0, -16), Offset(0, -16)], // -32 -> -1 notch
        );
        final freqAfterDown =
            decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4]
                .frequencyHz;
        expect(freqAfterDown, lessThan(freqAfterUp));
        expect(scrollController.offset, equals(scrollBefore));

        // Gain: +32 pan -> +0.5 dB (5 tenths); -32 pan -> 0.0 dB.
        final gainCenter = tester.getCenter(gainSlider);
        await _sendTrackpadPan(
          tester,
          gainCenter,
          const <Offset>[Offset(0, 16), Offset(0, 16)],
        );
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4]
              .gainTenthsDb,
          5,
        );
        expect(scrollController.offset, equals(scrollBefore));

        await _sendTrackpadPan(
          tester,
          gainCenter,
          const <Offset>[Offset(0, -16), Offset(0, -16)],
        );
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4]
              .gainTenthsDb,
          0,
        );
        expect(scrollController.offset, equals(scrollBefore));

        // Q: +32 pan -> Q 0.6 (6); -32 pan -> Q 0.5 (5).
        final qCenter = tester.getCenter(qSlider);
        await _sendTrackpadPan(
          tester,
          qCenter,
          const <Offset>[Offset(0, 16), Offset(0, 16)],
        );
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4].qTenths,
          6,
        );
        expect(scrollController.offset, equals(scrollBefore));

        await _sendTrackpadPan(
          tester,
          qCenter,
          const <Offset>[Offset(0, -16), Offset(0, -16)],
        );
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4].qTenths,
          5,
        );
        expect(scrollController.offset, equals(scrollBefore));
      },
      variant: desktopVariant,
    );

    testWidgets(
      'trackpad PointerPanZoom* over Q-editable graph node selects it, adjusts Q without triggering Freq/Gain drag, and passes through off-node / non-Q / locked / busy controls',
      (tester) async {
        _setViewport(tester, const Size(960, 560));
        final scrollController = ScrollController(initialScrollOffset: 100);
        addTearDown(scrollController.dispose);

        final harnessKey = GlobalKey<_EqEditorTestHarnessState>();
        await tester.pumpWidget(
          _EqEditorTestHarness(
            key: harnessKey,
            initialEq: MvaveEqBlock.factoryDefault(),
            initialSelectedBand: 2, // Start on Peak 1
            scrollController: scrollController,
          ),
        );
        await tester.pumpAndSettle();

        final graphFinder =
            find.byKey(const ValueKey<String>('mvave_eq_graph'));
        await tester.ensureVisible(graphFinder);
        await tester.pump();
        final scrollBefore = scrollController.offset;

        // Trackpad pan-up over unselected Peak 3 node -> selects Peak 3, increases Q (5 -> 6), Freq/Gain unchanged, parent stationary.
        final peak3Pos = _nodeGlobalCenter(
          tester,
          harnessKey.currentState!.currentEq,
          4,
        );
        await _sendTrackpadPan(
          tester,
          peak3Pos,
          const <Offset>[Offset(0, 16), Offset(0, 16)],
        );
        expect(harnessKey.currentState!.selectedBand, 4);
        var band4 = decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4];
        expect(band4.qTenths, 6);
        expect(band4.frequencyHz, 1000);
        expect(band4.gainTenthsDb, 0);
        expect(scrollController.offset, equals(scrollBefore));

        // Trackpad pan-down over Peak 3 -> decreases Q (6 -> 5), parent stationary.
        await _sendTrackpadPan(
          tester,
          peak3Pos,
          const <Offset>[Offset(0, -16), Offset(0, -16)],
        );
        band4 = decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4];
        expect(band4.qTenths, 5);
        expect(band4.frequencyHz, 1000);
        expect(band4.gainTenthsDb, 0);
        expect(scrollController.offset, equals(scrollBefore));

        // Trackpad pan over non-Q Low Shelf node (band 1) -> passes through to parent scroll, no mutation!
        final lowShelfPos = _nodeGlobalCenter(
          tester,
          harnessKey.currentState!.currentEq,
          1,
        );
        final eqBeforePassthrough = harnessKey.currentState!.currentEq;
        await _sendTrackpadPan(
          tester,
          lowShelfPos,
          const <Offset>[Offset(0, -30), Offset(0, -40), Offset(0, -40)],
        );
        expect(
          harnessKey.currentState!.currentEq,
          equals(eqBeforePassthrough),
        );
        expect(scrollController.offset, greaterThan(scrollBefore));

        // Trackpad pan over empty graph space -> passes through to parent scroll!
        await tester.ensureVisible(graphFinder);
        await tester.pump();
        final scrollBeforeEmpty = scrollController.offset;
        final graphRect = tester.getRect(graphFinder);
        final emptyPos = Offset(graphRect.right - 20, graphRect.top + 22);
        await _sendTrackpadPan(
          tester,
          emptyPos,
          const <Offset>[Offset(0, -30), Offset(0, -40), Offset(0, -40)],
        );
        expect(
          harnessKey.currentState!.currentEq,
          equals(eqBeforePassthrough),
        );
        expect(scrollController.offset, greaterThan(scrollBeforeEmpty));

        // Locked (no verified backup) and busy controls pass trackpad pan through to parent scroll!
        for (final mode in const <(bool, bool)>[(false, false), (true, true)]) {
          final (hasBackup, isBusy) = mode;
          final sc = ScrollController(initialScrollOffset: 60);
          addTearDown(sc.dispose);
          final k = GlobalKey<_EqEditorTestHarnessState>();
          await tester.pumpWidget(
            _EqEditorTestHarness(
              key: k,
              initialEq: MvaveEqBlock.factoryDefault(),
              initialSelectedBand: 4,
              hasVerifiedBackup: hasBackup,
              isBusy: isBusy,
              scrollController: sc,
            ),
          );
          await tester.pumpAndSettle();

          final bandCard =
              find.byKey(const ValueKey<String>('mvave_eq_selected_band_card'));
          await tester.ensureVisible(bandCard);
          await tester.pump();
          final scBefore = sc.offset;
          final eqBefore = k.currentState!.currentEq;

          await _sendTrackpadPan(
            tester,
            tester.getCenter(
              find.byKey(const ValueKey<String>('mvave_eq_gain_slider')),
            ),
            const <Offset>[Offset(0, -30), Offset(0, -40), Offset(0, -40)],
          );
          expect(k.currentState!.currentEq, equals(eqBefore));
          expect(sc.offset, greaterThan(scBefore));
        }
      },
      variant: desktopVariant,
    );

    testWidgets(
      'small-delta smooth PointerScrollEvent stream accumulates smoothly without jumping per tiny tick and keeps parent stationary',
      (tester) async {
        _setViewport(tester, const Size(960, 720));
        final scrollController = ScrollController(initialScrollOffset: 100);
        addTearDown(scrollController.dispose);

        final harnessKey = GlobalKey<_EqEditorTestHarnessState>();
        await tester.pumpWidget(
          _EqEditorTestHarness(
            key: harnessKey,
            initialEq: MvaveEqBlock.factoryDefault(),
            initialSelectedBand: 4, // Peak 3 (0.0 dB, Q 0.5)
            scrollController: scrollController,
          ),
        );
        await tester.pumpAndSettle();

        final bandCard =
            find.byKey(const ValueKey<String>('mvave_eq_selected_band_card'));
        final gainSlider =
            find.byKey(const ValueKey<String>('mvave_eq_gain_slider'));
        await tester.ensureVisible(bandCard);
        await tester.pump();

        final scrollBefore = scrollController.offset;
        final gainCenter = tester.getCenter(gainSlider);

        // Send 3 small -8 px trackpad ticks (-24 px total < 32 px threshold) -> 0 steps yet, parent stationary.
        var ts = const Duration(milliseconds: 100);
        for (int i = 0; i < 3; i++) {
          ts += const Duration(milliseconds: 16);
          await _sendWheel(
            tester,
            gainCenter,
            -8,
            kind: PointerDeviceKind.trackpad,
            timeStamp: ts,
          );
        }
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4]
              .gainTenthsDb,
          0,
        );
        expect(scrollController.offset, equals(scrollBefore));

        // 4th -8 px tick hits -32 px -> steps exactly +0.5 dB (5 tenths).
        ts += const Duration(milliseconds: 16);
        await _sendWheel(
          tester,
          gainCenter,
          -8,
          kind: PointerDeviceKind.trackpad,
          timeStamp: ts,
        );
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4]
              .gainTenthsDb,
          5,
        );
        expect(scrollController.offset, equals(scrollBefore));

        // 4 more continuous small ticks (default mouse kind, -8 px each) -> steps to +1.0 dB (10 tenths), never dropped by deferral guard.
        for (int i = 0; i < 4; i++) {
          ts += const Duration(milliseconds: 16);
          await _sendWheel(tester, gainCenter, -8, timeStamp: ts);
        }
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4]
              .gainTenthsDb,
          10,
        );
        expect(scrollController.offset, equals(scrollBefore));
      },
      variant: desktopVariant,
    );

    testWidgets(
      'Shift + scroll performs fine adjustment on sliders and hovered graph nodes, including horizontal-axis remapping (dy == 0, dx != 0)',
      (tester) async {
        _setViewport(tester, const Size(960, 720));
        final scrollController = ScrollController(initialScrollOffset: 60);
        addTearDown(scrollController.dispose);

        // Start Peak 3 at 1000 Hz, 0.0 dB, Q 4.0 (qTenths = 40) so normal Q step (+9) vs fine Q step (+1) is unmistakable.
        final baseBands = decodeMvaveEqBands(MvaveEqBlock.factoryDefault());
        final initialEq = updateMvaveEqBand(
          MvaveEqBlock.factoryDefault(),
          baseBands[4].copyWith(qTenths: 40),
        );

        final harnessKey = GlobalKey<_EqEditorTestHarnessState>();
        await tester.pumpWidget(
          _EqEditorTestHarness(
            key: harnessKey,
            initialEq: initialEq,
            initialSelectedBand: 4,
            scrollController: scrollController,
          ),
        );
        await tester.pumpAndSettle();

        final bandCard =
            find.byKey(const ValueKey<String>('mvave_eq_selected_band_card'));
        final freqSlider =
            find.byKey(const ValueKey<String>('mvave_eq_freq_slider'));
        final gainSlider =
            find.byKey(const ValueKey<String>('mvave_eq_gain_slider'));
        final qSlider = find.byKey(const ValueKey<String>('mvave_eq_q_slider'));
        final graphFinder =
            find.byKey(const ValueKey<String>('mvave_eq_graph'));

        await tester.ensureVisible(bandCard);
        await tester.pump();
        final scrollBefore = scrollController.offset;

        // Hold ShiftLeft.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        addTearDown(() async {
          if (HardwareKeyboard.instance.isShiftPressed) {
            await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
          }
        });

        // 1) Shift + vertical wheel on Frequency -> fine +1.4% (1000 -> 1014 Hz).
        await _sendWheel(tester, tester.getCenter(freqSlider), -120);
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4].frequencyHz,
          1014,
        );

        // 2) Shift + horizontal-remapped wheel (dy == 0, dx = -120) on Gain -> fine +0.1 dB (0 -> +1 tenth).
        await _sendWheel(tester, tester.getCenter(gainSlider), 0, dx: -120);
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4]
              .gainTenthsDb,
          1,
        );

        // Shift + horizontal-remapped wheel (dy == 0, dx = +120) on Gain -> fine -0.1 dB (+1 -> 0).
        await _sendWheel(tester, tester.getCenter(gainSlider), 0, dx: 120);
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4]
              .gainTenthsDb,
          0,
        );

        // 3) Shift + vertical wheel on Q slider -> exact +0.1 (40 -> 41).
        await _sendWheel(tester, tester.getCenter(qSlider), -120);
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4].qTenths,
          41,
        );
        expect(scrollController.offset, equals(scrollBefore));

        // 4) Shift + horizontal-remapped wheel on hovered Peak 3 graph node -> exact +0.1 (41 -> 42).
        await tester.ensureVisible(graphFinder);
        await tester.pump();
        final scrollAtGraph = scrollController.offset;
        final peak3Pos = _nodeGlobalCenter(
          tester,
          harnessKey.currentState!.currentEq,
          4,
        );
        await _sendWheel(tester, peak3Pos, 0, dx: -120);
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4].qTenths,
          42,
        );
        expect(scrollController.offset, equals(scrollAtGraph));

        // 5) Shift + trackpad pan-zoom (horizontal fallback: panDelta.dx = +32 -> equivalent dx = -32 -> increase) -> exact +0.1 (42 -> 43).
        await _sendTrackpadPan(
          tester,
          peak3Pos,
          const <Offset>[Offset(16, 0), Offset(16, 0)],
        );
        expect(
          decodeMvaveEqBands(harnessKey.currentState!.currentEq)[4].qTenths,
          43,
        );
        expect(scrollController.offset, equals(scrollAtGraph));

        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      },
      variant: desktopVariant,
    );
  });
}

