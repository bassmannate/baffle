import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../../midi/mvave_eq_model.dart';
import '../../midi/mvave_preset_codec.dart';
import 'mvave_eq_graph.dart';

/// Complete M-Vave IR Box 9-band parametric EQ editor featuring:
/// - Interactive 2D frequency-response graph with 9 color-coordinated nodes
/// - 9 color-coordinated band selector chips directly below the graph
/// - Selected-band enable/bypass toggle and Frequency / Gain / Q sliders
/// - Global `eq_on` switch, Live RAM Preview switch, Revert, and Save EQ to Slot
class MvaveEqEditor extends StatefulWidget {
  const MvaveEqEditor({
    super.key,
    required this.eqBlock,
    required this.eqOnRaw,
    required this.selectedBandIndex,
    required this.livePreviewEnabled,
    required this.hasVerifiedBackup,
    required this.hasUnsavedChanges,
    required this.isBusy,
    required this.isSaving,
    required this.onSelectedBandChanged,
    required this.onBandChanged,
    required this.onGlobalEqEnabledChanged,
    required this.onLivePreviewChanged,
    required this.onRevert,
    required this.onSave,
  });

  final MvaveEqBlock eqBlock;
  final int eqOnRaw;
  final int selectedBandIndex;
  final bool livePreviewEnabled;
  final bool hasVerifiedBackup;
  final bool hasUnsavedChanges;
  final bool isBusy;
  final bool isSaving;

  final ValueChanged<int> onSelectedBandChanged;
  final ValueChanged<MvaveEqBand> onBandChanged;
  final ValueChanged<bool> onGlobalEqEnabledChanged;
  final ValueChanged<bool> onLivePreviewChanged;
  final VoidCallback onRevert;
  final VoidCallback onSave;

  @override
  State<MvaveEqEditor> createState() => _MvaveEqEditorState();
}

class _MvaveEqEditorState extends State<MvaveEqEditor> {
  static const Duration _paneScrollDeferWindow = Duration(milliseconds: 300);
  static const double _paneScrollMoveThresholdPx = 4.0;

  ScrollPosition? _parentScrollPosition;
  PointerScrollEvent? _lastClaimedWheelEvent;
  Offset? _pendingUnclaimedWheelPos;
  double? _pendingUnclaimedWheelPixels;
  Offset? _lastParentWheelScrollPos;
  Duration? _lastParentWheelScrollTs;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextPosition = Scrollable.maybeOf(context)?.position;
    if (!identical(nextPosition, _parentScrollPosition)) {
      _parentScrollPosition?.removeListener(_onParentScrollPositionChanged);
      _parentScrollPosition = nextPosition;
      _parentScrollPosition?.addListener(_onParentScrollPositionChanged);
    }
  }

  @override
  void dispose() {
    _parentScrollPosition?.removeListener(_onParentScrollPositionChanged);
    _parentScrollPosition = null;
    super.dispose();
  }

  void _onParentScrollPositionChanged() {
    final pos = _parentScrollPosition;
    final pendingPos = _pendingUnclaimedWheelPos;
    final pendingPixels = _pendingUnclaimedWheelPixels;
    if (pos == null || pendingPos == null || pendingPixels == null) {
      return;
    }
    if ((pos.pixels - pendingPixels).abs() > 0.01) {
      _lastParentWheelScrollPos = pendingPos;
      _lastParentWheelScrollTs =
          SchedulerBinding.instance.currentSystemFrameTimeStamp;
      _pendingUnclaimedWheelPixels = pos.pixels;
    }
  }

  bool _shouldDeferWheelToPane(Offset globalPosition) {
    final lastPos = _lastParentWheelScrollPos;
    final lastTs = _lastParentWheelScrollTs;
    if (lastPos == null || lastTs == null) {
      return false;
    }
    if ((globalPosition - lastPos).distance > _paneScrollMoveThresholdPx) {
      _lastParentWheelScrollPos = null;
      _lastParentWheelScrollTs = null;
      return false;
    }
    final now = SchedulerBinding.instance.currentSystemFrameTimeStamp;
    if ((now - lastTs).abs() >= _paneScrollDeferWindow) {
      _lastParentWheelScrollPos = null;
      _lastParentWheelScrollTs = null;
      return false;
    }
    return true;
  }

  void _onWheelEventClaimed(PointerScrollEvent event) {
    _lastClaimedWheelEvent = event;
    _pendingUnclaimedWheelPos = null;
    _pendingUnclaimedWheelPixels = null;
  }

  void _onTrackpadGestureClaimed() {
    _pendingUnclaimedWheelPos = null;
    _pendingUnclaimedWheelPixels = null;
    _lastParentWheelScrollPos = null;
    _lastParentWheelScrollTs = null;
  }

  void _onOuterPointerHover(PointerHoverEvent event) {
    final lastPos = _lastParentWheelScrollPos;
    if (lastPos != null &&
        (event.position - lastPos).distance > _paneScrollMoveThresholdPx) {
      _lastParentWheelScrollPos = null;
      _lastParentWheelScrollTs = null;
    }
  }

  void _onOuterPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || event.scrollDelta.dy == 0.0) {
      return;
    }
    if (identical(event, _lastClaimedWheelEvent)) {
      _lastClaimedWheelEvent = null;
      return;
    }
    _pendingUnclaimedWheelPos = event.position;
    _pendingUnclaimedWheelPixels = _parentScrollPosition?.pixels;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final bands = decodeMvaveEqBands(widget.eqBlock);
    final safeIdx = widget.selectedBandIndex.clamp(0, bands.length - 1);
    final selectedBand = bands[safeIdx];
    final selectedColor = mvaveEqBandColors[safeIdx % mvaveEqBandColors.length];
    final eqEnabled = widget.eqOnRaw != 0;
    final canEdit = widget.hasVerifiedBackup && !widget.isBusy;

    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerHover: _onOuterPointerHover,
      onPointerSignal: _onOuterPointerSignal,
      child: Container(
        key: const ValueKey<String>('mvave_eq_editor'),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: const Color(0xFF141821),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: scheme.outlineVariant.withValues(alpha: 0.38),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            // Header
            Wrap(
              spacing: 8,
              runSpacing: 6,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    Icon(Icons.equalizer, size: 17, color: scheme.primary),
                    Text(
                      '9-BAND PARAMETRIC EQ',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onSurface,
                        letterSpacing: 0.7,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    if (widget.hasUnsavedChanges)
                      Container(
                        key: const ValueKey<String>('mvave_eq_unsaved_badge'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0x26F59E0B),
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(color: const Color(0x80F59E0B)),
                        ),
                        child: Text(
                          'Unsaved EQ',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: const Color(0xFFFBBF24),
                            fontWeight: FontWeight.w700,
                            fontSize: 10,
                          ),
                        ),
                      ),
                  ],
                ),
                Wrap(
                  spacing: 10,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    _CompactToggle(
                      toggleKey:
                          const ValueKey<String>('mvave_eq_global_switch'),
                      label: 'EQ On',
                      value: eqEnabled,
                      onChanged:
                          canEdit ? widget.onGlobalEqEnabledChanged : null,
                    ),
                    _CompactToggle(
                      toggleKey: const ValueKey<String>(
                        'mvave_eq_live_preview_switch',
                      ),
                      label: 'Live Preview',
                      value: widget.livePreviewEnabled,
                      onChanged: canEdit ? widget.onLivePreviewChanged : null,
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              widget.hasVerifiedBackup
                  ? (widget.livePreviewEnabled
                      ? 'Live Preview updates pedal RAM (Refresh 2 / eq_on Refresh 1). Click Save EQ to persist to flash.'
                      : 'Live Preview off — edits stay local until you click Save EQ to Slot.')
                  : 'Read-only preview — create a verified 32-slot backup to unlock live EQ editing and Save.',
              style: theme.textTheme.labelSmall?.copyWith(
                color: widget.hasVerifiedBackup
                    ? scheme.onSurfaceVariant
                    : const Color(0xFFFDE68A),
                fontSize: 10.5,
              ),
            ),
            const SizedBox(height: 8),

            // Interactive 2D Frequency Response Graph
            MvaveEqGraph(
              eqBlock: widget.eqBlock,
              eqEnabled: eqEnabled,
              selectedBandIndex: safeIdx,
              isInteractive: canEdit,
              shouldDeferWheelToPane: _shouldDeferWheelToPane,
              onWheelEventClaimed: _onWheelEventClaimed,
              onTrackpadGestureClaimed: _onTrackpadGestureClaimed,
              onBandSelected: widget.onSelectedBandChanged,
              onBandDragged: (idx, freqHz, gainTenthsDb) {
                if (!canEdit) return;
                final band = bands[idx];
                widget.onBandChanged(
                  band.copyWith(
                    frequencyHz: freqHz,
                    gainTenthsDb: band.supportsGain ? gainTenthsDb : 0,
                  ),
                );
              },
              onBandQChanged: (idx, qTenths) {
                if (!canEdit) return;
                final band = bands[idx];
                if (!band.supportsQ) return;
                widget.onBandChanged(band.copyWith(qTenths: qTenths));
              },
            ),
            const SizedBox(height: 8),

            // 9 Color-Coordinated Band Selector Chips
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: <Widget>[
                for (final band in bands)
                  _BandChip(
                    chipKey:
                        ValueKey<String>('mvave_eq_band_chip_${band.index}'),
                    band: band,
                    color: mvaveEqBandColors[
                        band.index % mvaveEqBandColors.length],
                    isSelected: band.index == safeIdx,
                    onTap: () => widget.onSelectedBandChanged(band.index),
                  ),
              ],
            ),
            const SizedBox(height: 10),

            // Selected-Band Controls Card
            Container(
              key: const ValueKey<String>('mvave_eq_selected_band_card'),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFF10131B),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: selectedColor.withValues(
                    alpha: selectedBand.enabled ? 0.55 : 0.28,
                  ),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Container(
                        width: 10,
                        height: 10,
                        decoration: BoxDecoration(
                          color: selectedColor.withValues(
                            alpha: selectedBand.enabled ? 1.0 : 0.35,
                          ),
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          selectedBand.displayName,
                          key: const ValueKey<String>(
                            'mvave_eq_selected_band_title',
                          ),
                          style: theme.textTheme.bodySmall?.copyWith(
                            fontWeight: FontWeight.w700,
                            color: scheme.onSurface,
                          ),
                        ),
                      ),
                      _CompactToggle(
                        toggleKey: const ValueKey<String>(
                          'mvave_eq_band_enable_switch',
                        ),
                        label: selectedBand.enabled ? 'Enabled' : 'Bypassed',
                        value: selectedBand.enabled,
                        onChanged: canEdit
                            ? (enabled) => widget.onBandChanged(
                                  selectedBand.copyWith(enabled: enabled),
                                )
                            : null,
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),

                  // Frequency Slider (log-scaled)
                  _LabeledEqSlider(
                    label: 'Frequency',
                    bandIndex: selectedBand.index,
                    valueKey: const ValueKey<String>('mvave_eq_freq_value'),
                    sliderKey: const ValueKey<String>('mvave_eq_freq_slider'),
                    valueText: selectedBand.formatFrequency(),
                    value: mvaveEqFreqToNorm(selectedBand.frequencyHz),
                    activeColor: selectedColor,
                    shouldDeferWheelToPane: _shouldDeferWheelToPane,
                    onWheelEventClaimed: _onWheelEventClaimed,
                    onTrackpadGestureClaimed: _onTrackpadGestureClaimed,
                    onChanged: canEdit
                        ? (norm) => widget.onBandChanged(
                              selectedBand.copyWith(
                                frequencyHz: mvaveEqNormToFreq(norm),
                              ),
                            )
                        : null,
                    onScrollNotches: canEdit
                        ? (notches, fine) {
                            final nextHz = stepMvaveEqFreqByNotches(
                              selectedBand.frequencyHz,
                              notches,
                              fine: fine,
                            );
                            if (nextHz != selectedBand.frequencyHz) {
                              widget.onBandChanged(
                                selectedBand.copyWith(frequencyHz: nextHz),
                              );
                            }
                          }
                        : null,
                  ),

                  // Gain Slider (linear -12.0..+12.0 dB; disabled for HPF/LPF)
                  _LabeledEqSlider(
                    label: 'Gain',
                    bandIndex: selectedBand.index,
                    valueKey: const ValueKey<String>('mvave_eq_gain_value'),
                    sliderKey: const ValueKey<String>('mvave_eq_gain_slider'),
                    valueText: selectedBand.supportsGain
                        ? selectedBand.formatGainDb()
                        : 'Fixed (Filter)',
                    value: selectedBand.supportsGain
                        ? selectedBand.gainTenthsDb.toDouble()
                        : 0.0,
                    min: MvaveEqLimits.minGainTenthsDb.toDouble(),
                    max: MvaveEqLimits.maxGainTenthsDb.toDouble(),
                    divisions: MvaveEqLimits.maxGainTenthsDb -
                        MvaveEqLimits.minGainTenthsDb,
                    activeColor: selectedColor,
                    shouldDeferWheelToPane: _shouldDeferWheelToPane,
                    onWheelEventClaimed: _onWheelEventClaimed,
                    onTrackpadGestureClaimed: _onTrackpadGestureClaimed,
                    onChanged: (canEdit && selectedBand.supportsGain)
                        ? (v) => widget.onBandChanged(
                              selectedBand.copyWith(gainTenthsDb: v.round()),
                            )
                        : null,
                    onScrollNotches: (canEdit && selectedBand.supportsGain)
                        ? (notches, fine) {
                            final nextGain = stepMvaveEqGainByNotches(
                              selectedBand.gainTenthsDb,
                              notches,
                              fine: fine,
                            );
                            if (nextGain != selectedBand.gainTenthsDb) {
                              widget.onBandChanged(
                                selectedBand.copyWith(gainTenthsDb: nextGain),
                              );
                            }
                          }
                        : null,
                  ),

                  // Q Slider (log-feel 0.1..16.0; enabled for Peak 1–5 only)
                  _LabeledEqSlider(
                    label: 'Q',
                    bandIndex: selectedBand.index,
                    valueKey: const ValueKey<String>('mvave_eq_q_value'),
                    sliderKey: const ValueKey<String>('mvave_eq_q_slider'),
                    valueText: selectedBand.supportsQ
                        ? selectedBand.formatQ()
                        : 'Fixed (${selectedBand.type == MvaveEqBandType.highPass || selectedBand.type == MvaveEqBandType.lowPass ? 'Filter' : 'Shelf'})',
                    value: selectedBand.supportsQ
                        ? mvaveEqQToNorm(selectedBand.qTenths)
                        : 0.5,
                    activeColor: selectedColor,
                    shouldDeferWheelToPane: _shouldDeferWheelToPane,
                    onWheelEventClaimed: _onWheelEventClaimed,
                    onTrackpadGestureClaimed: _onTrackpadGestureClaimed,
                    onChanged: (canEdit && selectedBand.supportsQ)
                        ? (norm) => widget.onBandChanged(
                              selectedBand.copyWith(
                                qTenths: mvaveEqNormToQ(norm),
                              ),
                            )
                        : null,
                    onScrollNotches: (canEdit && selectedBand.supportsQ)
                        ? (notches, fine) {
                            final nextQ = stepMvaveEqQByNotches(
                              selectedBand.qTenths,
                              notches,
                              fine: fine,
                            );
                            if (nextQ != selectedBand.qTenths) {
                              widget.onBandChanged(
                                selectedBand.copyWith(qTenths: nextQ),
                              );
                            }
                          }
                        : null,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),

            // Action Row
            Wrap(
              spacing: 8,
              runSpacing: 6,
              alignment: WrapAlignment.end,
              children: <Widget>[
                OutlinedButton.icon(
                  key: const ValueKey<String>('mvave_eq_revert_button'),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: (widget.hasVerifiedBackup &&
                          widget.hasUnsavedChanges &&
                          !widget.isBusy)
                      ? widget.onRevert
                      : null,
                  icon: const Icon(Icons.undo, size: 16),
                  label: const Text('Revert'),
                ),
                FilledButton.icon(
                  key: const ValueKey<String>('mvave_eq_save_button'),
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: (widget.hasVerifiedBackup &&
                          widget.hasUnsavedChanges &&
                          !widget.isBusy)
                      ? widget.onSave
                      : null,
                  icon: const Icon(Icons.save_outlined, size: 16),
                  label: Text(
                    widget.isSaving ? 'Saving & Verifying...' : 'Save EQ to Slot',
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _CompactToggle extends StatelessWidget {
  const _CompactToggle({
    required this.toggleKey,
    required this.label,
    required this.value,
    required this.onChanged,
  });

  final Key toggleKey;
  final String label;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(
          label,
          style: theme.textTheme.labelSmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(width: 4),
        SizedBox(
          height: 24,
          child: Transform.scale(
            scale: 0.78,
            child: Switch(
              key: toggleKey,
              value: value,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              onChanged: onChanged,
            ),
          ),
        ),
      ],
    );
  }
}

class _BandChip extends StatelessWidget {
  const _BandChip({
    required this.chipKey,
    required this.band,
    required this.color,
    required this.isSelected,
    required this.onTap,
  });

  final Key chipKey;
  final MvaveEqBand band;
  final Color color;
  final bool isSelected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final alpha = band.enabled ? 1.0 : 0.45;
    return Material(
      color: isSelected
          ? color.withValues(alpha: 0.18)
          : const Color(0xFF10131B),
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        key: chipKey,
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: isSelected
                  ? color.withValues(alpha: 0.9)
                  : scheme.outlineVariant.withValues(alpha: 0.3),
              width: isSelected ? 1.4 : 1.0,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  color: color.withValues(alpha: alpha),
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 5),
              Text(
                '${band.bandNumber} ${band.shortLabel}',
                style: theme.textTheme.labelSmall?.copyWith(
                  fontSize: 10.5,
                  fontWeight: isSelected ? FontWeight.w800 : FontWeight.w600,
                  color: scheme.onSurface.withValues(alpha: alpha),
                ),
              ),
              const SizedBox(width: 4),
              Text(
                band.formatFrequency(),
                style: theme.textTheme.labelSmall?.copyWith(
                  fontSize: 10,
                  color: scheme.onSurfaceVariant.withValues(alpha: alpha),
                  fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _LabeledEqSlider extends StatefulWidget {
  const _LabeledEqSlider({
    required this.label,
    required this.bandIndex,
    required this.valueKey,
    required this.sliderKey,
    required this.valueText,
    required this.value,
    required this.activeColor,
    required this.onChanged,
    this.onScrollNotches,
    this.shouldDeferWheelToPane,
    this.onWheelEventClaimed,
    this.onTrackpadGestureClaimed,
    this.min = 0.0,
    this.max = 1.0,
    this.divisions,
  });

  final String label;
  final int bandIndex;
  final Key valueKey;
  final Key sliderKey;
  final String valueText;
  final double value;
  final Color activeColor;
  final ValueChanged<double>? onChanged;
  final void Function(int signedNotches, bool fine)? onScrollNotches;
  final bool Function(Offset globalPosition)? shouldDeferWheelToPane;
  final void Function(PointerScrollEvent event)? onWheelEventClaimed;
  final VoidCallback? onTrackpadGestureClaimed;
  final double min;
  final double max;
  final int? divisions;

  @override
  State<_LabeledEqSlider> createState() => _LabeledEqSliderState();
}

class _LabeledEqSliderState extends State<_LabeledEqSlider> {
  final MvaveEqScrollAccumulator _accumulator = MvaveEqScrollAccumulator();

  bool get _isDesktopScrollPlatform =>
      defaultTargetPlatform == TargetPlatform.linux ||
      defaultTargetPlatform == TargetPlatform.windows;

  bool get _isEnabled =>
      widget.onChanged != null && widget.onScrollNotches != null;

  Duration _eventTimestamp(PointerEvent event) {
    return event.timeStamp != Duration.zero
        ? event.timeStamp
        : SchedulerBinding.instance.currentSystemFrameTimeStamp;
  }

  @override
  void didUpdateWidget(covariant _LabeledEqSlider oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.bandIndex != oldWidget.bandIndex || !_isEnabled) {
      _accumulator.reset();
    }
  }

  void _handlePointerSignal(PointerSignalEvent event) {
    if (!_isEnabled ||
        !_isDesktopScrollPlatform ||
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
    final isTrackpad = event.kind == PointerDeviceKind.trackpad;
    final timestamp = _eventTimestamp(event);
    widget.onWheelEventClaimed?.call(event);
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      if (!mounted || !_isEnabled) return;
      final notches = _accumulator.consume(
        deltaPx: effectiveDelta,
        isTrackpad: isTrackpad,
        fine: fine,
        targetKey: widget.bandIndex,
        timestamp: timestamp,
      );
      if (notches != 0) {
        widget.onScrollNotches?.call(notches, fine);
      }
    });
  }

  bool _canStartTrackpadPanZoom() => _isDesktopScrollPlatform && _isEnabled;

  void _handleTrackpadPanZoomStart() {
    _accumulator.reset();
    widget.onTrackpadGestureClaimed?.call();
  }

  void _handleTrackpadPanZoomUpdate(PointerPanZoomUpdateEvent event) {
    if (!mounted || !_isDesktopScrollPlatform || !_isEnabled) return;
    final fine = HardwareKeyboard.instance.isShiftPressed;
    // Match Flutter Scrollable: panDelta.dy < 0 scrolls down (decrease),
    // panDelta.dy > 0 scrolls up (increase).
    final effectiveDelta = resolveMvaveEqScrollDelta(
      dx: -event.panDelta.dx,
      dy: -event.panDelta.dy,
      shiftPressed: fine,
    );
    if (effectiveDelta == 0.0) return;
    final notches = _accumulator.consume(
      deltaPx: effectiveDelta,
      isTrackpad: true,
      fine: fine,
      targetKey: widget.bandIndex,
      timestamp: _eventTimestamp(event),
    );
    if (notches != 0) {
      widget.onScrollNotches?.call(notches, fine);
    }
  }

  void _handleTrackpadPanZoomEnd() {
    _accumulator.reset();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final enabled = widget.onChanged != null;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Row(
          children: <Widget>[
            Text(
              widget.label,
              style: theme.textTheme.labelSmall?.copyWith(
                color: scheme.onSurfaceVariant,
                fontWeight: FontWeight.w600,
              ),
            ),
            const Spacer(),
            Text(
              widget.valueText,
              key: widget.valueKey,
              style: theme.textTheme.labelSmall?.copyWith(
                color: enabled ? scheme.onSurface : scheme.onSurfaceVariant,
                fontWeight: FontWeight.w700,
                fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
        SizedBox(
          height: 28,
          child: Listener(
            behavior: HitTestBehavior.opaque,
            onPointerSignal: _handlePointerSignal,
            child: RawGestureDetector(
              behavior: HitTestBehavior.opaque,
              gestures: <Type, GestureRecognizerFactory>{
                _TrackpadPanZoomRecognizer:
                    GestureRecognizerFactoryWithHandlers<
                        _TrackpadPanZoomRecognizer>(
                  () => _TrackpadPanZoomRecognizer(),
                  (instance) {
                    instance
                      ..canHandleStart = _canStartTrackpadPanZoom
                      ..onPanZoomStart = _handleTrackpadPanZoomStart
                      ..onPanZoomUpdate = _handleTrackpadPanZoomUpdate
                      ..onPanZoomEnd = _handleTrackpadPanZoomEnd;
                  },
                ),
              },
              child: SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 3,
                  activeTrackColor: widget.activeColor,
                  thumbColor: widget.activeColor,
                  thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
                  overlayShape:
                      const RoundSliderOverlayShape(overlayRadius: 13),
                ),
                child: Slider(
                  key: widget.sliderKey,
                  value: widget.value.clamp(widget.min, widget.max),
                  min: widget.min,
                  max: widget.max,
                  divisions: widget.divisions,
                  onChanged: widget.onChanged,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Focused [OneSequenceGestureRecognizer] claiming desktop trackpad
/// `PointerPanZoom*` two-finger scroll gestures over enabled EQ sliders while
/// leaving pointer-down click/drag gestures untouched for [Slider].
class _TrackpadPanZoomRecognizer extends OneSequenceGestureRecognizer {
  bool Function()? canHandleStart;
  VoidCallback? onPanZoomStart;
  void Function(PointerPanZoomUpdateEvent event)? onPanZoomUpdate;
  VoidCallback? onPanZoomEnd;

  int? _activePointer;

  @override
  void addAllowedPointerPanZoom(PointerPanZoomStartEvent event) {
    if (_activePointer != null || canHandleStart?.call() != true) {
      return;
    }
    _activePointer = event.pointer;
    startTrackingPointer(event.pointer, event.transform);
    resolve(GestureDisposition.accepted);
    onPanZoomStart?.call();
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event.pointer != _activePointer) return;
    if (event is PointerPanZoomUpdateEvent) {
      onPanZoomUpdate?.call(event);
    } else if (event is PointerPanZoomEndEvent || event is PointerCancelEvent) {
      stopTrackingPointer(event.pointer);
      _activePointer = null;
      onPanZoomEnd?.call();
    }
  }

  @override
  void rejectGesture(int pointer) {
    if (pointer == _activePointer) {
      _activePointer = null;
      onPanZoomEnd?.call();
    }
    super.rejectGesture(pointer);
  }

  @override
  void didStopTrackingLastPointer(int pointer) {
    if (_activePointer != null) {
      _activePointer = null;
      onPanZoomEnd?.call();
    }
  }

  @override
  String get debugDescription => 'mvave_eq_slider_trackpad_scroll';
}

