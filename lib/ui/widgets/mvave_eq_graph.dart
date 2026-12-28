import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../../midi/mvave_eq_model.dart';
import '../../midi/mvave_preset_codec.dart';

/// 9 distinct high-contrast band colors tuned for Baffle's dark theme.
/// Order matches [MvaveEqBlock.bandEnable]: HPF, LowShelf, P1..P5, HighShelf, LPF.
const List<Color> mvaveEqBandColors = <Color>[
  Color(0xFFF43F5E), // 0: HPF
  Color(0xFFFB923C), // 1: Low Shelf
  Color(0xFFFACC15), // 2: Peak 1
  Color(0xFF4ADE80), // 3: Peak 2
  Color(0xFF2DD4BF), // 4: Peak 3
  Color(0xFF38BDF8), // 5: Peak 4
  Color(0xFF818CF8), // 6: Peak 5
  Color(0xFFC084FC), // 7: High Shelf
  Color(0xFFF472B6), // 8: LPF
];

/// Interactive pure-Flutter 2D parametric EQ frequency response graph with
/// 9 color-coordinated draggable nodes (logarithmic X frequency, dB Y gain),
/// desktop hover + scroll-wheel Q adjustment (Linux/Windows), and Android
/// two-finger pinch-to-Q support.
class MvaveEqGraph extends StatefulWidget {
  const MvaveEqGraph({
    super.key,
    required this.eqBlock,
    required this.eqEnabled,
    required this.selectedBandIndex,
    required this.onBandSelected,
    required this.onBandDragged,
    this.onBandQChanged,
    this.shouldDeferWheelToPane,
    this.onWheelEventClaimed,
    this.onTrackpadGestureClaimed,
    this.isInteractive = true,
    this.height = 210.0,
    this.sampleRate = MvaveEqLimits.defaultSampleRate,
  });

  final MvaveEqBlock eqBlock;
  final bool eqEnabled;
  final int selectedBandIndex;
  final ValueChanged<int> onBandSelected;
  final void Function(int bandIndex, int freqHz, int gainTenthsDb)
      onBandDragged;
  final void Function(int bandIndex, int qTenths)? onBandQChanged;
  final bool Function(Offset globalPosition)? shouldDeferWheelToPane;
  final void Function(PointerScrollEvent event)? onWheelEventClaimed;
  final VoidCallback? onTrackpadGestureClaimed;
  final bool isInteractive;
  final double height;
  final double sampleRate;

  /// Visual dB bounds (slightly wider than ±12 dB so top/bottom nodes remain
  /// fully visible and comfortable to grab).
  static const double maxDisplayDb = 15.0;
  static const double minDisplayDb = -15.0;
  static const double minDisplayFreqHz = 20.0;
  static const double maxDisplayFreqHz = 20000.0;
  static const double hitRadiusPx = 24.0;

  static const double _leftPad = 36.0;
  static const double _rightPad = 14.0;
  static const double _topPad = 16.0;
  static const double _bottomPad = 22.0;

  /// Plot area inside [size] after axis padding.
  static Rect plotRectForSize(Size size) {
    final right = math.max(_leftPad + 1.0, size.width - _rightPad);
    final bottom = math.max(_topPad + 1.0, size.height - _bottomPad);
    return Rect.fromLTRB(_leftPad, _topPad, right, bottom);
  }

  /// Maps frequency in Hz (`20..20000`) to horizontal plot coordinate.
  static double freqToX(double hz, Rect plotRect) {
    final logMin = math.log(minDisplayFreqHz);
    final logSpan = math.log(maxDisplayFreqHz) - logMin;
    final clamped = hz.clamp(minDisplayFreqHz, maxDisplayFreqHz);
    final t = ((math.log(clamped) - logMin) / logSpan).clamp(0.0, 1.0);
    return plotRect.left + t * plotRect.width;
  }

  /// Inverse mapping from horizontal plot coordinate to integer Hz (`20..20000`).
  static int xToFreq(double x, Rect plotRect) {
    final t = ((x - plotRect.left) / plotRect.width).clamp(0.0, 1.0);
    final hz = minDisplayFreqHz *
        math.exp(t * math.log(maxDisplayFreqHz / minDisplayFreqHz));
    return hz.round().clamp(MvaveEqLimits.minFreqHz, MvaveEqLimits.maxFreqHz);
  }

  /// Maps gain in dB (`-15..+15`) to vertical plot coordinate.
  static double dbToY(double db, Rect plotRect) {
    final clamped = db.clamp(minDisplayDb, maxDisplayDb);
    final t = (maxDisplayDb - clamped) / (maxDisplayDb - minDisplayDb);
    return plotRect.top + t * plotRect.height;
  }

  /// Inverse mapping from vertical plot coordinate to signed tenths of a dB
  /// clamped to hardware bounds (`-120..+120`, i.e., `-12.0..+12.0 dB`).
  static int yToGainTenthsDb(double y, Rect plotRect) {
    final t = ((y - plotRect.top) / plotRect.height).clamp(0.0, 1.0);
    final db = maxDisplayDb - t * (maxDisplayDb - minDisplayDb);
    return (db * 10.0)
        .round()
        .clamp(MvaveEqLimits.minGainTenthsDb, MvaveEqLimits.maxGainTenthsDb);
  }

  /// Computes the center position of [band] within [plotRect].
  static Offset nodePosition(MvaveEqBand band, Rect plotRect) {
    final x = freqToX(band.frequencyHz.toDouble(), plotRect);
    final y = dbToY(band.supportsGain ? band.gainDb : 0.0, plotRect);
    return Offset(x, y);
  }

  @override
  State<MvaveEqGraph> createState() => _MvaveEqGraphState();
}

class _MvaveEqGraphState extends State<MvaveEqGraph> {
  final MvaveEqScrollAccumulator _qScrollAccumulator =
      MvaveEqScrollAccumulator();
  int? _draggingBandIndex;
  int? _hoveredBandIndex;
  int? _pinchingBandIndex;
  int? _pendingSelectedBandIndex;
  double? _pinchStartQ;
  int? _lastPinchSentQTenths;
  Size _lastSize = Size.zero;

  bool get _isDesktopScrollPlatform =>
      defaultTargetPlatform == TargetPlatform.linux ||
      defaultTargetPlatform == TargetPlatform.windows;

  bool get _isAndroidPinchPlatform =>
      defaultTargetPlatform == TargetPlatform.android;

  int get _effectiveSelectedBandIndex =>
      _pendingSelectedBandIndex ?? widget.selectedBandIndex;

  Duration _eventTimestamp(PointerEvent event) {
    return event.timeStamp != Duration.zero
        ? event.timeStamp
        : SchedulerBinding.instance.currentSystemFrameTimeStamp;
  }

  @override
  void didUpdateWidget(covariant MvaveEqGraph oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selectedBandIndex != oldWidget.selectedBandIndex ||
        _pendingSelectedBandIndex == widget.selectedBandIndex) {
      _pendingSelectedBandIndex = null;
    }
    if (!widget.isInteractive) {
      _qScrollAccumulator.reset();
      if (_pinchingBandIndex != null) {
        _pinchingBandIndex = null;
        _pinchStartQ = null;
        _lastPinchSentQTenths = null;
      }
    }
  }

  int? _hitTestNode(Offset localPosition) {
    if (_lastSize.isEmpty) return null;
    final plotRect = MvaveEqGraph.plotRectForSize(_lastSize);
    final bands = decodeMvaveEqBands(widget.eqBlock);

    int? bestIndex;
    double bestScore = double.infinity;
    for (final band in bands) {
      final center = MvaveEqGraph.nodePosition(band, plotRect);
      final dist = (localPosition - center).distance;
      if (dist > MvaveEqGraph.hitRadiusPx) continue;
      // Tie-break slightly toward already-selected and enabled bands so
      // overlapping handles remain intuitive.
      double score = dist;
      if (band.index == widget.selectedBandIndex) {
        score -= 0.75;
      }
      if (band.enabled) {
        score -= 0.25;
      }
      if (score < bestScore) {
        bestScore = score;
        bestIndex = band.index;
      }
    }
    return bestIndex;
  }

  void _applyDragPosition(int bandIndex, Offset localPosition) {
    if (!widget.isInteractive || _lastSize.isEmpty) return;
    final plotRect = MvaveEqGraph.plotRectForSize(_lastSize);
    final bands = decodeMvaveEqBands(widget.eqBlock);
    final band = bands[bandIndex];
    final nextFreq = MvaveEqGraph.xToFreq(localPosition.dx, plotRect);
    final nextGainTenths = band.supportsGain
        ? MvaveEqGraph.yToGainTenthsDb(localPosition.dy, plotRect)
        : 0;
    widget.onBandDragged(bandIndex, nextFreq, nextGainTenths);
  }

  void _handleHover(PointerHoverEvent event) {
    final nextHovered = _hitTestNode(event.localPosition);
    if (nextHovered != _hoveredBandIndex) {
      setState(() => _hoveredBandIndex = nextHovered);
    }
  }

  void _handleHoverExit(PointerExitEvent event) {
    if (_hoveredBandIndex != null) {
      setState(() => _hoveredBandIndex = null);
    }
  }

  MouseCursor _cursorForState() {
    if (!_isDesktopScrollPlatform) {
      return MouseCursor.defer;
    }
    if (_draggingBandIndex != null) {
      return SystemMouseCursors.grabbing;
    }
    if (_hoveredBandIndex != null) {
      return widget.isInteractive
          ? SystemMouseCursors.grab
          : SystemMouseCursors.click;
    }
    return MouseCursor.defer;
  }

  void _applyQScrollNotches(int bandIndex, int notches, {required bool fine}) {
    if (!mounted || !widget.isInteractive || notches == 0) return;
    final latestBands = decodeMvaveEqBands(widget.eqBlock);
    if (bandIndex < 0 || bandIndex >= latestBands.length) return;
    final latestBand = latestBands[bandIndex];
    if (!latestBand.supportsQ) return;
    if (bandIndex != widget.selectedBandIndex) {
      _pendingSelectedBandIndex = bandIndex;
      widget.onBandSelected(bandIndex);
    }
    final nextQTenths =
        stepMvaveEqQByNotches(latestBand.qTenths, notches, fine: fine);
    if (nextQTenths != latestBand.qTenths) {
      widget.onBandQChanged?.call(bandIndex, nextQTenths);
    }
  }

  int? _hitTestTrackpadQBand(Offset localPosition) {
    if (!_isDesktopScrollPlatform ||
        !widget.isInteractive ||
        widget.onBandQChanged == null) {
      return null;
    }
    final bandIndex = _hitTestNode(localPosition);
    if (bandIndex == null) return null;
    final bands = decodeMvaveEqBands(widget.eqBlock);
    return bands[bandIndex].supportsQ ? bandIndex : null;
  }

  void _handleTrackpadPanZoomStart(int bandIndex) {
    _qScrollAccumulator.reset();
    widget.onTrackpadGestureClaimed?.call();
    if (_hoveredBandIndex != bandIndex) {
      setState(() => _hoveredBandIndex = bandIndex);
    }
    if (bandIndex != widget.selectedBandIndex) {
      _pendingSelectedBandIndex = bandIndex;
      widget.onBandSelected(bandIndex);
    }
  }

  void _handleTrackpadPanZoomUpdate(
    int bandIndex,
    PointerPanZoomUpdateEvent event,
  ) {
    if (!mounted || !_isDesktopScrollPlatform || !widget.isInteractive) return;
    final fine = HardwareKeyboard.instance.isShiftPressed;
    // Flutter's Scrollable maps panDelta.dy < 0 to scrolling down (matching
    // scrollDelta.dy > 0) and panDelta.dy > 0 to scrolling up (scrollDelta.dy < 0).
    final effectiveDelta = resolveMvaveEqScrollDelta(
      dx: -event.panDelta.dx,
      dy: -event.panDelta.dy,
      shiftPressed: fine,
    );
    if (effectiveDelta == 0.0) return;
    final notches = _qScrollAccumulator.consume(
      deltaPx: effectiveDelta,
      isTrackpad: true,
      fine: fine,
      targetKey: bandIndex,
      timestamp: _eventTimestamp(event),
    );
    if (notches != 0) {
      _applyQScrollNotches(bandIndex, notches, fine: fine);
    }
  }

  void _handleTrackpadPanZoomEnd() {
    _qScrollAccumulator.reset();
  }

  void _handlePointerSignal(PointerSignalEvent event) {
    if (!_isDesktopScrollPlatform ||
        !widget.isInteractive ||
        widget.onBandQChanged == null ||
        event is! PointerScrollEvent) {
      return;
    }
    final fine = HardwareKeyboard.instance.isShiftPressed;
    final effectiveDelta = resolveMvaveEqScrollDelta(
      dx: event.scrollDelta.dx,
      dy: event.scrollDelta.dy,
      shiftPressed: fine,
    );
    if (effectiveDelta == 0.0) {
      return;
    }
    if (widget.shouldDeferWheelToPane?.call(event.position) == true) {
      return;
    }
    final bandIndex = _hitTestNode(event.localPosition);
    if (bandIndex == null) {
      return;
    }
    final bands = decodeMvaveEqBands(widget.eqBlock);
    final band = bands[bandIndex];
    if (!band.supportsQ) {
      return;
    }
    final isTrackpad = event.kind == PointerDeviceKind.trackpad;
    final timestamp = _eventTimestamp(event);
    widget.onWheelEventClaimed?.call(event);
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      if (!mounted || !widget.isInteractive) return;
      final notches = _qScrollAccumulator.consume(
        deltaPx: effectiveDelta,
        isTrackpad: isTrackpad,
        fine: fine,
        targetKey: bandIndex,
        timestamp: timestamp,
      );
      if (notches != 0) {
        _applyQScrollNotches(bandIndex, notches, fine: fine);
      }
    });
  }

  bool _canPinchSelectedBandQ() {
    if (!_isAndroidPinchPlatform ||
        !widget.isInteractive ||
        widget.onBandQChanged == null) {
      return false;
    }
    final bands = decodeMvaveEqBands(widget.eqBlock);
    final idx = _effectiveSelectedBandIndex;
    if (idx < 0 || idx >= bands.length) {
      return false;
    }
    return bands[idx].supportsQ;
  }

  void _handlePinchStart() {
    if (!_canPinchSelectedBandQ()) return;
    final bands = decodeMvaveEqBands(widget.eqBlock);
    final idx = _effectiveSelectedBandIndex;
    final band = bands[idx];
    _pinchStartQ = band.q;
    _lastPinchSentQTenths = band.qTenths;
    setState(() => _pinchingBandIndex = idx);
  }

  void _handlePinchUpdate(double scale) {
    final bandIndex = _pinchingBandIndex;
    final startQ = _pinchStartQ;
    if (!_isAndroidPinchPlatform ||
        !widget.isInteractive ||
        bandIndex == null ||
        startQ == null ||
        !scale.isFinite ||
        scale <= 0.0) {
      return;
    }
    final nextQTenths = computeMvaveEqPinchQTenths(
      startQ: startQ,
      scale: scale,
    );
    if (nextQTenths != _lastPinchSentQTenths) {
      _lastPinchSentQTenths = nextQTenths;
      widget.onBandQChanged?.call(bandIndex, nextQTenths);
    }
  }

  void _handlePinchEnd() {
    _pinchStartQ = null;
    _lastPinchSentQTenths = null;
    if (mounted && _pinchingBandIndex != null) {
      setState(() => _pinchingBandIndex = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final bands = decodeMvaveEqBands(widget.eqBlock);
    final curveData = computeMvaveEqCurve(
      widget.eqBlock,
      selectedBandIndex: widget.selectedBandIndex,
      sampleRate: widget.sampleRate,
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : 400.0;
        _lastSize = Size(width, widget.height);

        return Container(
          key: const ValueKey<String>('mvave_eq_graph'),
          width: double.infinity,
          height: widget.height,
          decoration: BoxDecoration(
            color: const Color(0xFF0C0F16),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: widget.eqEnabled
                  ? scheme.primary.withValues(alpha: 0.4)
                  : scheme.outlineVariant.withValues(alpha: 0.38),
            ),
          ),
          child: Stack(
            children: <Widget>[
              Positioned.fill(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(9),
                  child: MouseRegion(
                    cursor: _cursorForState(),
                    onHover: _isDesktopScrollPlatform ? _handleHover : null,
                    onExit: _isDesktopScrollPlatform ? _handleHoverExit : null,
                    child: Listener(
                      behavior: HitTestBehavior.opaque,
                      onPointerSignal: _handlePointerSignal,
                      child: RawGestureDetector(
                        behavior: HitTestBehavior.opaque,
                        gestures: <Type, GestureRecognizerFactory>{
                          _EqGraphGestureRecognizer:
                              GestureRecognizerFactoryWithHandlers<
                                  _EqGraphGestureRecognizer>(
                            () => _EqGraphGestureRecognizer(),
                            (instance) {
                              instance
                                ..hitTestBand = _hitTestNode
                                ..enablePinch = _isAndroidPinchPlatform
                                ..canPinchQ = _canPinchSelectedBandQ
                                ..enableTrackpadPanZoom =
                                    _isDesktopScrollPlatform
                                ..hitTestTrackpadQBand = _hitTestTrackpadQBand
                                ..onTrackpadPanZoomStart =
                                    _handleTrackpadPanZoomStart
                                ..onTrackpadPanZoomUpdate =
                                    _handleTrackpadPanZoomUpdate
                                ..onTrackpadPanZoomEnd =
                                    _handleTrackpadPanZoomEnd
                                ..onNodeDown = (bandIndex, pos) {
                                  _pendingSelectedBandIndex = bandIndex;
                                  setState(
                                    () => _draggingBandIndex = bandIndex,
                                  );
                                  widget.onBandSelected(bandIndex);
                                }
                                ..onNodeMove = (bandIndex, pos) {
                                  _applyDragPosition(bandIndex, pos);
                                }
                                ..onNodeUp = (bandIndex) {
                                  if (mounted &&
                                      _draggingBandIndex == bandIndex) {
                                    setState(() => _draggingBandIndex = null);
                                  }
                                }
                                ..onNodeDragCanceled = () {
                                  if (mounted && _draggingBandIndex != null) {
                                    setState(() => _draggingBandIndex = null);
                                  }
                                }
                                ..onPinchStart = _handlePinchStart
                                ..onPinchUpdate = _handlePinchUpdate
                                ..onPinchEnd = _handlePinchEnd;
                            },
                          ),
                        },
                        child: RepaintBoundary(
                          child: CustomPaint(
                            key: const ValueKey<String>(
                              'mvave_eq_graph_canvas',
                            ),
                            size: _lastSize,
                            painter: _MvaveEqGraphPainter(
                              bands: bands,
                              curveData: curveData,
                              eqEnabled: widget.eqEnabled,
                              selectedBandIndex: widget.selectedBandIndex,
                              draggingBandIndex: _draggingBandIndex,
                              hoveredBandIndex: _isDesktopScrollPlatform
                                  ? _hoveredBandIndex
                                  : null,
                              pinchingBandIndex: _isAndroidPinchPlatform
                                  ? _pinchingBandIndex
                                  : null,
                              accentColor: scheme.primary,
                              gridColor:
                                  scheme.outlineVariant.withValues(alpha: 0.28),
                              zeroLineColor: scheme.onSurfaceVariant
                                  .withValues(alpha: 0.65),
                              labelColor: scheme.onSurfaceVariant
                                  .withValues(alpha: 0.85),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              if (!widget.eqEnabled)
                Positioned(
                  top: 6,
                  right: 10,
                  child: IgnorePointer(
                    child: Container(
                      key: const ValueKey<String>('mvave_eq_bypassed_badge'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xCC1A1E28),
                        borderRadius: BorderRadius.circular(5),
                        border: Border.all(
                          color: scheme.outlineVariant.withValues(alpha: 0.45),
                        ),
                      ),
                      child: Text(
                        'EQ Bypassed (eq_on=0)',
                        style: theme.textTheme.labelSmall?.copyWith(
                          fontSize: 10,
                          color: scheme.onSurfaceVariant,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

/// Custom [OneSequenceGestureRecognizer] handling single-finger node drags on
/// all platforms and two-finger pinch-to-Q on Android.
///
/// Immediately claims the pointer arena when touching one of the 9 EQ nodes so
/// parent `ScrollView`s cannot steal horizontal or vertical drags. When
/// [enablePinch] is true (Android) and a second finger touches down, any
/// single-finger Freq/Gain drag is frozen until all fingers lift so nodes never
/// jump on transition into or out of a pinch.
class _EqGraphGestureRecognizer extends OneSequenceGestureRecognizer {
  int? Function(Offset localPosition)? hitTestBand;
  bool enablePinch = false;
  bool Function()? canPinchQ;
  bool enableTrackpadPanZoom = false;
  int? Function(Offset localPosition)? hitTestTrackpadQBand;
  void Function(int bandIndex)? onTrackpadPanZoomStart;
  void Function(int bandIndex, PointerPanZoomUpdateEvent event)?
      onTrackpadPanZoomUpdate;
  VoidCallback? onTrackpadPanZoomEnd;
  void Function(int bandIndex, Offset localPosition)? onNodeDown;
  void Function(int bandIndex, Offset localPosition)? onNodeMove;
  void Function(int bandIndex)? onNodeUp;
  VoidCallback? onNodeDragCanceled;
  VoidCallback? onPinchStart;
  ValueChanged<double>? onPinchUpdate;
  VoidCallback? onPinchEnd;

  final Map<int, Offset> _pointers = <int, Offset>{};
  int? _activeDragPointer;
  int? _activeBandIndex;
  int? _trackpadPanZoomPointer;
  int? _trackpadPanZoomBandIndex;
  bool _isPinching = false;
  bool _pinchLockedUntilAllUp = false;
  int? _pinchPointerA;
  int? _pinchPointerB;
  double _pinchStartDistance = 0.0;

  @override
  void addAllowedPointerPanZoom(PointerPanZoomStartEvent event) {
    if (!enableTrackpadPanZoom ||
        _trackpadPanZoomPointer != null ||
        _activeDragPointer != null) {
      return;
    }
    final bandIndex = hitTestTrackpadQBand?.call(event.localPosition);
    if (bandIndex == null) {
      return;
    }
    _trackpadPanZoomPointer = event.pointer;
    _trackpadPanZoomBandIndex = bandIndex;
    startTrackingPointer(event.pointer, event.transform);
    resolve(GestureDisposition.accepted);
    onTrackpadPanZoomStart?.call(bandIndex);
  }

  @override
  void addAllowedPointer(PointerDownEvent event) {
    if (_trackpadPanZoomPointer != null) {
      return;
    }
    if (enablePinch) {
      if (_pointers.isEmpty) {
        final bandIndex = hitTestBand?.call(event.localPosition);
        if (bandIndex != null) {
          _pointers[event.pointer] = event.localPosition;
          _activeDragPointer = event.pointer;
          _activeBandIndex = bandIndex;
          startTrackingPointer(event.pointer, event.transform);
          resolve(GestureDisposition.accepted);
          onNodeDown?.call(bandIndex, event.localPosition);
        } else if (canPinchQ?.call() == true) {
          // Track unresolved so a 1-finger vertical drag still lets a parent
          // scrollable scroll, while a 2nd finger down can claim the arena.
          _pointers[event.pointer] = event.localPosition;
          startTrackingPointer(event.pointer, event.transform);
        }
        return;
      }

      // Second (or subsequent) finger down while at least one pointer is active.
      _pointers[event.pointer] = event.localPosition;
      startTrackingPointer(event.pointer, event.transform);

      // Freeze single-finger Freq/Gain dragging until all fingers lift.
      _pinchLockedUntilAllUp = true;
      if (_activeBandIndex != null) {
        _activeDragPointer = null;
        _activeBandIndex = null;
        onNodeDragCanceled?.call();
      }

      if (!_isPinching && _pointers.length == 2 && canPinchQ?.call() == true) {
        final ids = _pointers.keys.toList(growable: false);
        _pinchPointerA = ids[0];
        _pinchPointerB = ids[1];
        _pinchStartDistance =
            (_pointers[_pinchPointerA!]! - _pointers[_pinchPointerB!]!)
                .distance;
        _isPinching = true;
        resolve(GestureDisposition.accepted);
        onPinchStart?.call();
      }
      return;
    }

    final bandIndex = hitTestBand?.call(event.localPosition);
    if (bandIndex == null || _activeDragPointer != null) {
      return;
    }
    _pointers[event.pointer] = event.localPosition;
    _activeDragPointer = event.pointer;
    _activeBandIndex = bandIndex;
    startTrackingPointer(event.pointer, event.transform);
    resolve(GestureDisposition.accepted);
    onNodeDown?.call(bandIndex, event.localPosition);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event.pointer == _trackpadPanZoomPointer) {
      final bandIndex = _trackpadPanZoomBandIndex;
      if (event is PointerPanZoomUpdateEvent && bandIndex != null) {
        onTrackpadPanZoomUpdate?.call(bandIndex, event);
      } else if (event is PointerPanZoomEndEvent ||
          event is PointerCancelEvent) {
        stopTrackingPointer(event.pointer);
        _trackpadPanZoomPointer = null;
        _trackpadPanZoomBandIndex = null;
        onTrackpadPanZoomEnd?.call();
      }
      return;
    }

    if (!_pointers.containsKey(event.pointer)) return;

    if (event is PointerMoveEvent) {
      _pointers[event.pointer] = event.localPosition;

      if (_isPinching) {
        final pA = _pinchPointerA;
        final pB = _pinchPointerB;
        if (pA != null &&
            pB != null &&
            _pointers.containsKey(pA) &&
            _pointers.containsKey(pB)) {
          final currentDist = (_pointers[pA]! - _pointers[pB]!).distance;
          if (_pinchStartDistance < 1.0) {
            if (currentDist >= 1.0) {
              _pinchStartDistance = currentDist;
            }
          } else if (currentDist > 0.0) {
            onPinchUpdate?.call(currentDist / _pinchStartDistance);
          }
        }
        return;
      }

      if (!_pinchLockedUntilAllUp &&
          event.pointer == _activeDragPointer &&
          _activeBandIndex != null) {
        onNodeMove?.call(_activeBandIndex!, event.localPosition);
      }
      return;
    }

    if (event is PointerUpEvent || event is PointerCancelEvent) {
      _removePointer(event.pointer);
    }
  }

  @override
  void rejectGesture(int pointer) {
    if (pointer == _trackpadPanZoomPointer) {
      _trackpadPanZoomPointer = null;
      _trackpadPanZoomBandIndex = null;
      onTrackpadPanZoomEnd?.call();
    }
    _removePointer(pointer, fromReject: true);
    super.rejectGesture(pointer);
  }

  void _removePointer(int pointer, {bool fromReject = false}) {
    if (!_pointers.containsKey(pointer)) return;
    _pointers.remove(pointer);
    if (!fromReject) {
      stopTrackingPointer(pointer);
    }

    if (_isPinching &&
        (pointer == _pinchPointerA ||
            pointer == _pinchPointerB ||
            _pointers.length < 2)) {
      _isPinching = false;
      _pinchPointerA = null;
      _pinchPointerB = null;
      _pinchStartDistance = 0.0;
      onPinchEnd?.call();
    }

    if (pointer == _activeDragPointer) {
      final endedBand = _activeBandIndex;
      _activeDragPointer = null;
      _activeBandIndex = null;
      if (endedBand != null) {
        onNodeUp?.call(endedBand);
      }
    }

    if (_pointers.isEmpty) {
      _pinchLockedUntilAllUp = false;
    }
  }

  @override
  void didStopTrackingLastPointer(int pointer) {
    if (_trackpadPanZoomPointer != null) {
      _trackpadPanZoomPointer = null;
      _trackpadPanZoomBandIndex = null;
      onTrackpadPanZoomEnd?.call();
    }
    if (_isPinching) {
      _isPinching = false;
      _pinchPointerA = null;
      _pinchPointerB = null;
      _pinchStartDistance = 0.0;
      onPinchEnd?.call();
    }
    if (_activeBandIndex != null) {
      final endedBand = _activeBandIndex!;
      _activeDragPointer = null;
      _activeBandIndex = null;
      onNodeUp?.call(endedBand);
    }
    _pointers.clear();
    _pinchLockedUntilAllUp = false;
  }

  @override
  String get debugDescription => 'mvave_eq_graph_gesture';
}

class _MvaveEqGraphPainter extends CustomPainter {
  _MvaveEqGraphPainter({
    required this.bands,
    required this.curveData,
    required this.eqEnabled,
    required this.selectedBandIndex,
    required this.draggingBandIndex,
    required this.hoveredBandIndex,
    required this.pinchingBandIndex,
    required this.accentColor,
    required this.gridColor,
    required this.zeroLineColor,
    required this.labelColor,
  });

  final List<MvaveEqBand> bands;
  final MvaveEqCurveData curveData;
  final bool eqEnabled;
  final int selectedBandIndex;
  final int? draggingBandIndex;
  final int? hoveredBandIndex;
  final int? pinchingBandIndex;
  final Color accentColor;
  final Color gridColor;
  final Color zeroLineColor;
  final Color labelColor;

  static const List<double> _dbTicks = <double>[12, 6, 0, -6, -12];
  static const List<double> _freqTicks = <double>[
    50,
    100,
    250,
    500,
    1000,
    2000,
    4000,
    8000,
    16000,
  ];

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 60 || size.height <= 48) {
      return;
    }

    final plotRect = MvaveEqGraph.plotRectForSize(size);
    final gridPaint = Paint()
      ..color = gridColor
      ..strokeWidth = 0.85
      ..style = PaintingStyle.stroke;
    final zeroPaint = Paint()
      ..color = zeroLineColor
      ..strokeWidth = 1.35
      ..style = PaintingStyle.stroke;

    final labelStyle = TextStyle(
      color: labelColor,
      fontSize: 9.5,
      height: 1.0,
      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
    );

    // Horizontal dB gridlines & labels
    for (final db in _dbTicks) {
      final y = MvaveEqGraph.dbToY(db, plotRect);
      final isZero = db == 0.0;
      canvas.drawLine(
        Offset(plotRect.left, y),
        Offset(plotRect.right, y),
        isZero ? zeroPaint : gridPaint,
      );
      final text = db > 0 ? '+${db.round()}' : '${db.round()}';
      _paintText(
        canvas,
        text,
        style: isZero
            ? labelStyle.copyWith(fontWeight: FontWeight.w700)
            : labelStyle,
        anchor: Offset(plotRect.left - 5, y),
        alignRight: true,
        centerVertically: true,
      );
    }

    // Vertical log-frequency gridlines & labels
    for (final hz in _freqTicks) {
      final x = MvaveEqGraph.freqToX(hz, plotRect);
      canvas.drawLine(
        Offset(x, plotRect.top),
        Offset(x, plotRect.bottom),
        gridPaint,
      );
      final label = hz >= 1000 ? '${(hz / 1000).round()}k' : '${hz.round()}';
      _paintText(
        canvas,
        label,
        style: labelStyle,
        anchor: Offset(x, plotRect.bottom + 5),
        alignCenter: true,
      );
    }

    final zeroY = MvaveEqGraph.dbToY(0.0, plotRect);

    canvas.save();
    canvas.clipRect(plotRect.inflate(14.0));

    // Selected-band subtle highlight curve
    final selectedPts = curveData.selectedBandPoints;
    if (selectedPts != null && selectedPts.length >= 2) {
      final bandColor =
          mvaveEqBandColors[selectedBandIndex % mvaveEqBandColors.length];
      final selStroke = Path();
      final selFill = Path();
      for (int i = 0; i < selectedPts.length; i++) {
        final x = MvaveEqGraph.freqToX(selectedPts[i].frequencyHz, plotRect);
        final y = MvaveEqGraph.dbToY(selectedPts[i].magnitudeDb, plotRect);
        if (i == 0) {
          selStroke.moveTo(x, y);
          selFill.moveTo(x, zeroY);
          selFill.lineTo(x, y);
        } else {
          selStroke.lineTo(x, y);
          selFill.lineTo(x, y);
        }
      }
      selFill.lineTo(
        MvaveEqGraph.freqToX(selectedPts.last.frequencyHz, plotRect),
        zeroY,
      );
      selFill.close();

      canvas.drawPath(
        selFill,
        Paint()
          ..color = bandColor.withValues(alpha: eqEnabled ? 0.16 : 0.08)
          ..style = PaintingStyle.fill,
      );
      canvas.drawPath(
        selStroke,
        Paint()
          ..color = bandColor.withValues(alpha: eqEnabled ? 0.65 : 0.3)
          ..strokeWidth = 1.4
          ..style = PaintingStyle.stroke,
      );
    }

    // Composite total EQ response curve (enabled bands only)
    final compPts = curveData.compositePoints;
    if (compPts.length >= 2) {
      final compStroke = Path();
      final compFill = Path();
      for (int i = 0; i < compPts.length; i++) {
        final x = MvaveEqGraph.freqToX(compPts[i].frequencyHz, plotRect);
        final y = MvaveEqGraph.dbToY(compPts[i].magnitudeDb, plotRect);
        if (i == 0) {
          compStroke.moveTo(x, y);
          compFill.moveTo(x, zeroY);
          compFill.lineTo(x, y);
        } else {
          compStroke.lineTo(x, y);
          compFill.lineTo(x, y);
        }
      }
      compFill.lineTo(
        MvaveEqGraph.freqToX(compPts.last.frequencyHz, plotRect),
        zeroY,
      );
      compFill.close();

      canvas.drawPath(
        compFill,
        Paint()
          ..color = accentColor.withValues(alpha: eqEnabled ? 0.14 : 0.05)
          ..style = PaintingStyle.fill,
      );
      canvas.drawPath(
        compStroke,
        Paint()
          ..color = eqEnabled
              ? const Color(0xFFE2E8F0)
              : const Color(0xFF94A3B8).withValues(alpha: 0.45)
          ..strokeWidth = eqEnabled ? 2.1 : 1.5
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round
          ..style = PaintingStyle.stroke,
      );
    }

    // Draw non-selected nodes first, selected node on top.
    for (int pass = 0; pass < 2; pass++) {
      for (final band in bands) {
        final isSelected = band.index == selectedBandIndex;
        if ((pass == 0 && isSelected) || (pass == 1 && !isSelected)) {
          continue;
        }
        final center = MvaveEqGraph.nodePosition(band, plotRect);
        final color = mvaveEqBandColors[band.index % mvaveEqBandColors.length];
        final isDragging = draggingBandIndex == band.index;
        final isPinching = pinchingBandIndex == band.index;
        final isHovered = hoveredBandIndex == band.index;
        final isActive = isDragging || isPinching;
        final alpha = band.enabled ? (eqEnabled ? 1.0 : 0.65) : 0.35;

        if (isHovered && !isActive && !isSelected) {
          canvas.drawCircle(
            center,
            12.5,
            Paint()
              ..color = color.withValues(alpha: band.enabled ? 0.16 : 0.08)
              ..style = PaintingStyle.fill,
          );
          canvas.drawCircle(
            center,
            10.5,
            Paint()
              ..color = color.withValues(alpha: band.enabled ? 0.72 : 0.38)
              ..strokeWidth = 1.5
              ..style = PaintingStyle.stroke,
          );
        }

        if (isSelected) {
          canvas.drawCircle(
            center,
            isActive ? 18.0 : (isHovered ? 17.0 : 15.0),
            Paint()
              ..color = color.withValues(
                alpha: band.enabled ? (isHovered ? 0.30 : 0.25) : 0.14,
              )
              ..style = PaintingStyle.fill,
          );
          canvas.drawCircle(
            center,
            isActive ? 12.5 : (isHovered ? 12.0 : 11.0),
            Paint()
              ..color = Colors.white.withValues(alpha: alpha)
              ..strokeWidth = 2.0
              ..style = PaintingStyle.stroke,
          );
        }

        final nodeRadius = isSelected ? 8.5 : 7.0;
        canvas.drawCircle(
          center,
          nodeRadius,
          Paint()
            ..color = color.withValues(alpha: alpha)
            ..style = PaintingStyle.fill,
        );
        canvas.drawCircle(
          center,
          nodeRadius,
          Paint()
            ..color = const Color(0xFF0C0F16).withValues(alpha: 0.85)
            ..strokeWidth = 1.4
            ..style = PaintingStyle.stroke,
        );

        _paintText(
          canvas,
          '${band.bandNumber}',
          style: TextStyle(
            color: const Color(0xFF0C0F16).withValues(alpha: alpha),
            fontSize: isSelected ? 9.5 : 8.5,
            fontWeight: FontWeight.w800,
            height: 1.0,
          ),
          anchor: center,
          alignCenter: true,
          centerVertically: true,
        );
      }
    }

    canvas.restore();
  }

  static void _paintText(
    Canvas canvas,
    String text, {
    required TextStyle style,
    required Offset anchor,
    bool alignRight = false,
    bool alignCenter = false,
    bool centerVertically = false,
  }) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    final dx = alignRight
        ? anchor.dx - painter.width
        : alignCenter
            ? anchor.dx - painter.width * 0.5
            : anchor.dx;
    final dy = centerVertically ? anchor.dy - painter.height * 0.5 : anchor.dy;
    painter.paint(canvas, Offset(dx, dy));
  }

  @override
  bool shouldRepaint(covariant _MvaveEqGraphPainter oldDelegate) {
    return oldDelegate.eqEnabled != eqEnabled ||
        oldDelegate.selectedBandIndex != selectedBandIndex ||
        oldDelegate.draggingBandIndex != draggingBandIndex ||
        oldDelegate.hoveredBandIndex != hoveredBandIndex ||
        oldDelegate.pinchingBandIndex != pinchingBandIndex ||
        oldDelegate.bands != bands ||
        oldDelegate.curveData != curveData ||
        oldDelegate.accentColor != accentColor;
  }
}

