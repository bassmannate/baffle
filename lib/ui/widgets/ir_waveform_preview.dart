import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../dsp/waveform_preview.dart';
import '../../models/ir_slot.dart';

/// Waveform view mode when both unshaped raw source samples and live
/// DSP/tone-shaped output samples are available in memory.
enum WaveformDisplayMode {
  /// Processed output reflecting active DSP normalization, fade, and Tone Shaping.
  shaped,

  /// Decoded mono source samples before DSP conversion and Tone Shaping.
  raw,
}

/// Zero-dependency Impulse Response waveform inspector built with
/// [CustomPainter]. Supports both a desktop side-inspector card (`compact: false`)
/// and a collapsible compact bottom strip (`compact: true`) for narrow viewports.
class IrWaveformPreview extends StatelessWidget {
  const IrWaveformPreview({
    super.key,
    required this.slot,
    this.shapedPreview,
    this.rawPreview,
    this.displayMode = WaveformDisplayMode.shaped,
    this.onDisplayModeChanged,
    this.isLoading = false,
    this.unavailableReason,
    this.sourceSummary,
    this.toneShapingActive = false,
    this.compact = false,
    this.isExpanded = true,
    this.onToggleExpanded,
  });

  /// Currently selected dial slot being inspected.
  final IrSlot slot;

  /// Primary waveform preview (either live DSP/tone-shaped output for pending
  /// imports, or the decoded on-pedal WAV for drive slots).
  final WaveformPreviewData? shapedPreview;

  /// Optional unshaped raw source waveform when source audio is available in
  /// memory (enables the `Shaped` / `Raw` toggle).
  final WaveformPreviewData? rawPreview;

  /// Active toggle selection when [hasRawComparison] is `true`.
  final WaveformDisplayMode displayMode;

  /// Callback invoked when the user switches between `Shaped` and `Raw`.
  final ValueChanged<WaveformDisplayMode>? onDisplayModeChanged;

  /// True while asynchronously reading/decoding WAV samples for [slot].
  final bool isLoading;

  /// Human-readable reason when a populated/corrupt slot cannot be decoded.
  final String? unavailableReason;

  /// Optional concise source format note (e.g. `48.0 kHz · 24-bit · 2 ch`).
  final String? sourceSummary;

  /// Whether Tone Shaping currently has active non-bypassed stages.
  final bool toneShapingActive;

  /// Renders a compact bottom strip layout suitable for narrow viewports.
  final bool compact;

  /// Controls body visibility when [compact] is `true`.
  final bool isExpanded;

  /// Toggles [isExpanded] when [compact] is `true`.
  final VoidCallback? onToggleExpanded;

  bool get hasRawComparison =>
      rawPreview != null &&
      !rawPreview!.isEmpty &&
      shapedPreview != null &&
      !shapedPreview!.isEmpty;

  WaveformPreviewData? get _activePreview {
    if (hasRawComparison) {
      return displayMode == WaveformDisplayMode.raw
          ? rawPreview
          : shapedPreview;
    }
    return shapedPreview ?? rawPreview;
  }

  String _buildSlotTitle() {
    if (slot.isEmpty) {
      return 'Slot ${slot.formattedSlotNumber} · Empty Slot';
    }
    final name = slot.displayName.trim().isNotEmpty
        ? slot.displayName.trim()
        : 'IR_${slot.formattedSlotNumber}';
    return 'Slot ${slot.formattedSlotNumber} · $name';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final activePreview = _activePreview;
    final showingRaw =
        hasRawComparison && displayMode == WaveformDisplayMode.raw;

    final cardBg = isDark
        ? const Color(0xFF141821)
        : scheme.surfaceContainerLow;
    final plotBg = isDark
        ? const Color(0xFF0E1118)
        : scheme.surfaceContainerLowest;
    final borderColor = scheme.outlineVariant.withValues(alpha: 0.38);

    final waveColor = showingRaw
        ? scheme.secondary
        : (toneShapingActive || !hasRawComparison
            ? scheme.primary
            : scheme.secondary);

    if (compact) {
      return Container(
        key: const ValueKey<String>('ir_waveform_preview_card'),
        width: double.infinity,
        decoration: BoxDecoration(
          color: cardBg,
          border: Border(top: BorderSide(color: borderColor)),
        ),
        padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(Icons.waves, size: 16, color: scheme.primary),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    _buildSlotTitle(),
                    key: const ValueKey<String>('ir_waveform_slot_title'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
                if (hasRawComparison && isExpanded) ...<Widget>[
                  const SizedBox(width: 6),
                  _buildModeToggle(theme, scheme),
                ],
                if (onToggleExpanded != null)
                  IconButton(
                    key: const ValueKey<String>(
                      'ir_waveform_collapse_button',
                    ),
                    tooltip: isExpanded
                        ? 'Collapse waveform preview'
                        : 'Expand waveform preview',
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints.tightFor(
                      width: 28,
                      height: 28,
                    ),
                    padding: EdgeInsets.zero,
                    onPressed: onToggleExpanded,
                    icon: Icon(
                      isExpanded ? Icons.expand_more : Icons.expand_less,
                      size: 18,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
            if (isExpanded) ...<Widget>[
              const SizedBox(height: 6),
              SizedBox(
                height: 76,
                child: _buildCanvasOrEmptyState(
                  theme: theme,
                  scheme: scheme,
                  isDark: isDark,
                  plotBg: plotBg,
                  waveColor: waveColor,
                  preview: activePreview,
                ),
              ),
              const SizedBox(height: 5),
              _buildFooterMetadata(
                theme: theme,
                scheme: scheme,
                preview: activePreview,
                showingRaw: showingRaw,
              ),
            ] else if (activePreview != null && !activePreview.isEmpty) ...<Widget>[
              const SizedBox(height: 2),
              Text(
                activePreview.stats.formatSummary(),
                key: const ValueKey<String>('ir_waveform_metadata'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  fontFeatures: const <FontFeature>[
                    FontFeature.tabularFigures(),
                  ],
                ),
              ),
            ],
          ],
        ),
      );
    }

    // Wide desktop side inspector panel (non-scrolling responsive layout that
    // flexes canvas height cleanly to fit any available vertical space).
    return LayoutBuilder(
      builder: (context, constraints) {
        final availableH = constraints.maxHeight;
        final isMinimal = availableH.isFinite && availableH < 115;
        final isTight = availableH.isFinite && availableH < 210;
        final isVeryTight = availableH.isFinite && availableH < 155;
        final showSourceLine =
            !isTight && sourceSummary != null && sourceSummary!.isNotEmpty;

        return Container(
          key: const ValueKey<String>('ir_waveform_preview_card'),
          decoration: BoxDecoration(
            color: cardBg,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: borderColor),
          ),
          padding: EdgeInsets.all(isVeryTight ? 8 : 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Icon(Icons.waves, size: 17, color: scheme.primary),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      'IR WAVEFORM PREVIEW',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: scheme.onSurfaceVariant,
                        letterSpacing: 0.7,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  if (hasRawComparison)
                    _buildModeToggle(theme, scheme)
                  else if (activePreview != null && !activePreview.isEmpty)
                    _buildSourcePill(
                      theme: theme,
                      scheme: scheme,
                      label: 'Pedal WAV',
                    ),
                ],
              ),
              SizedBox(height: isVeryTight ? 3 : 8),
              Text(
                _buildSlotTitle(),
                key: const ValueKey<String>('ir_waveform_slot_title'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: scheme.onSurface,
                ),
              ),
              if (!isMinimal) ...<Widget>[
                SizedBox(height: isVeryTight ? 5 : 10),
                Flexible(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 140.0),
                    child: SizedBox(
                      height: 140.0,
                      child: _buildCanvasOrEmptyState(
                        theme: theme,
                        scheme: scheme,
                        isDark: isDark,
                        plotBg: plotBg,
                        waveColor: waveColor,
                        preview: activePreview,
                        compactEmpty: isTight,
                      ),
                    ),
                  ),
                ),
              ],
              SizedBox(height: isVeryTight ? 4 : 10),
              _buildFooterMetadata(
                theme: theme,
                scheme: scheme,
                preview: activePreview,
                showingRaw: showingRaw,
              ),
              if (showSourceLine) ...<Widget>[
                const SizedBox(height: 4),
                Text(
                  sourceSummary!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant.withValues(alpha: 0.85),
                    fontFeatures: const <FontFeature>[
                      FontFeature.tabularFigures(),
                    ],
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _buildModeToggle(ThemeData theme, ColorScheme scheme) {
    final isShaped = displayMode == WaveformDisplayMode.shaped;
    return Container(
      key: const ValueKey<String>('ir_waveform_mode_toggle'),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: scheme.outlineVariant.withValues(alpha: 0.45),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          _ModeChipButton(
            key: const ValueKey<String>('ir_waveform_mode_shaped'),
            label: 'Shaped',
            selected: isShaped,
            activeColor: scheme.primary,
            onTap: onDisplayModeChanged == null
                ? null
                : () => onDisplayModeChanged!(WaveformDisplayMode.shaped),
          ),
          _ModeChipButton(
            key: const ValueKey<String>('ir_waveform_mode_raw'),
            label: 'Raw',
            selected: !isShaped,
            activeColor: scheme.secondary,
            onTap: onDisplayModeChanged == null
                ? null
                : () => onDisplayModeChanged!(WaveformDisplayMode.raw),
          ),
        ],
      ),
    );
  }

  Widget _buildSourcePill({
    required ThemeData theme,
    required ColorScheme scheme,
    required String label,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: scheme.primary.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: scheme.primary.withValues(alpha: 0.4)),
      ),
      child: Text(
        label,
        style: theme.textTheme.labelSmall?.copyWith(
          color: scheme.primary,
          fontSize: 10,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }

  Widget _buildCanvasOrEmptyState({
    required ThemeData theme,
    required ColorScheme scheme,
    required bool isDark,
    required Color plotBg,
    required Color waveColor,
    required WaveformPreviewData? preview,
    bool compactEmpty = false,
  }) {
    final border = Border.all(
      color: scheme.outlineVariant.withValues(alpha: 0.35),
    );

    if (isLoading) {
      return Container(
        key: const ValueKey<String>('ir_waveform_loading_state'),
        decoration: BoxDecoration(
          color: plotBg,
          borderRadius: BorderRadius.circular(8),
          border: border,
        ),
        alignment: Alignment.center,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              Icons.waves,
              size: 16,
              color: scheme.primary.withValues(alpha: 0.75),
            ),
            if (!compactEmpty) ...<Widget>[
              const SizedBox(height: 4),
              Text(
                'Decoding waveform...',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ),
      );
    }

    if (preview == null || preview.isEmpty) {
      final isCorrupt = slot.status == SlotStatus.corrupt ||
          unavailableReason != null;
      final headline = slot.isEmpty
          ? 'No IR loaded in Slot ${slot.formattedSlotNumber}'
          : 'Waveform preview unavailable';
      final detail = slot.isEmpty
          ? 'Select a populated slot or import a WAV to inspect its envelope.'
          : (unavailableReason ??
              slot.errorMessage ??
              'Could not decode audio samples from this WAV.');

      return Container(
        key: const ValueKey<String>('ir_waveform_empty_state'),
        decoration: BoxDecoration(
          color: plotBg,
          borderRadius: BorderRadius.circular(8),
          border: border,
        ),
        alignment: Alignment.center,
        padding: EdgeInsets.symmetric(
          horizontal: 10,
          vertical: (compact || compactEmpty) ? 4 : 8,
        ),
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 260),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                if (!compactEmpty) ...<Widget>[
                  Icon(
                    isCorrupt ? Icons.broken_image_outlined : Icons.graphic_eq,
                    size: compact ? 18 : 22,
                    color: isCorrupt
                        ? scheme.error.withValues(alpha: 0.85)
                        : scheme.onSurfaceVariant.withValues(alpha: 0.65),
                  ),
                  const SizedBox(height: 4),
                ],
                Text(
                  headline,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: isCorrupt ? scheme.error : scheme.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (!compact && !compactEmpty) ...<Widget>[
                  const SizedBox(height: 3),
                  Text(
                    detail,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant.withValues(alpha: 0.78),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      );
    }

    return Container(
      decoration: BoxDecoration(
        color: plotBg,
        borderRadius: BorderRadius.circular(8),
        border: border,
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(7),
        child: RepaintBoundary(
          child: CustomPaint(
            key: const ValueKey<String>('ir_waveform_canvas'),
            painter: IrWaveformPainter(
              preview: preview,
              waveColor: waveColor,
              axisColor: scheme.onSurfaceVariant.withValues(
                alpha: isDark ? 0.42 : 0.36,
              ),
              guideColor: scheme.outlineVariant.withValues(
                alpha: isDark ? 0.24 : 0.3,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildFooterMetadata({
    required ThemeData theme,
    required ColorScheme scheme,
    required WaveformPreviewData? preview,
    required bool showingRaw,
  }) {
    if (preview == null || preview.isEmpty) {
      return Text(
        slot.isEmpty
            ? 'Tap any dial slot to inspect its IR waveform'
            : (unavailableReason ?? 'No decodable audio samples'),
        key: const ValueKey<String>('ir_waveform_metadata'),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.labelSmall?.copyWith(
          color: scheme.onSurfaceVariant.withValues(alpha: 0.78),
        ),
      );
    }

    final prefix = hasRawComparison
        ? (showingRaw
            ? 'Raw · '
            : (toneShapingActive ? 'Shaped (EQ) · ' : 'Shaped · '))
        : '';

    return Text(
      '$prefix${preview.stats.formatSummary()}',
      key: const ValueKey<String>('ir_waveform_metadata'),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: theme.textTheme.labelSmall?.copyWith(
        color: scheme.onSurface,
        fontWeight: FontWeight.w600,
        fontFeatures: const <FontFeature>[
          FontFeature.tabularFigures(),
        ],
      ),
    );
  }
}

class _ModeChipButton extends StatelessWidget {
  const _ModeChipButton({
    super.key,
    required this.label,
    required this.selected,
    required this.activeColor,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final Color activeColor;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(5),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: selected ? activeColor.withValues(alpha: 0.22) : null,
          borderRadius: BorderRadius.circular(5),
        ),
        child: Text(
          label,
          style: theme.textTheme.labelSmall?.copyWith(
            fontSize: 10.5,
            fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            color: selected ? activeColor : scheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}

/// [CustomPainter] rendering min/max waveform envelope bars around a center
/// zero-axis line.
class IrWaveformPainter extends CustomPainter {
  IrWaveformPainter({
    required this.preview,
    required this.waveColor,
    required this.axisColor,
    required this.guideColor,
  });

  final WaveformPreviewData preview;
  final Color waveColor;
  final Color axisColor;
  final Color guideColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 4 || size.height <= 4) {
      return;
    }

    const hPad = 8.0;
    const vPad = 8.0;
    final plotRect = Rect.fromLTRB(
      hPad,
      vPad,
      size.width - hPad,
      size.height - vPad,
    );
    if (plotRect.width <= 1 || plotRect.height <= 1) {
      return;
    }

    final midY = plotRect.center.dy;
    final halfH = plotRect.height * 0.5;

    // Subtle ±0.5 amplitude reference guides
    final guidePaint = Paint()
      ..color = guideColor
      ..strokeWidth = 0.75;
    canvas.drawLine(
      Offset(plotRect.left, midY - halfH * 0.5),
      Offset(plotRect.right, midY - halfH * 0.5),
      guidePaint,
    );
    canvas.drawLine(
      Offset(plotRect.left, midY + halfH * 0.5),
      Offset(plotRect.right, midY + halfH * 0.5),
      guidePaint,
    );

    // Center zero-axis line
    final axisPaint = Paint()
      ..color = axisColor
      ..strokeWidth = 1.0;
    canvas.drawLine(
      Offset(plotRect.left, midY),
      Offset(plotRect.right, midY),
      axisPaint,
    );

    final buckets = preview.buckets;
    if (buckets.isEmpty) {
      return;
    }

    final count = buckets.length;
    final step = plotRect.width / count;
    final barStrokeWidth = math.max(1.2, math.min(2.6, step * 0.82));

    final wavePaint = Paint()
      ..color = waveColor
      ..strokeWidth = barStrokeWidth
      ..strokeCap = StrokeCap.round
      ..isAntiAlias = true;

    canvas.save();
    canvas.clipRect(plotRect.inflate(1.0));

    for (int i = 0; i < count; i++) {
      final bucket = buckets[i];
      final x = plotRect.left + (i + 0.5) * step;
      final clampedMax = bucket.max.clamp(-1.0, 1.0);
      final clampedMin = bucket.min.clamp(-1.0, 1.0);
      double topY = midY - clampedMax * halfH;
      double bottomY = midY - clampedMin * halfH;

      // Ensure narrow/silent buckets remain subtly visible at the sample height.
      if ((bottomY - topY).abs() < 1.2) {
        final avgY = (topY + bottomY) * 0.5;
        topY = avgY - 0.6;
        bottomY = avgY + 0.6;
      }

      canvas.drawLine(Offset(x, topY), Offset(x, bottomY), wavePaint);
    }

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant IrWaveformPainter oldDelegate) {
    return !identical(preview, oldDelegate.preview) ||
        waveColor != oldDelegate.waveColor ||
        axisColor != oldDelegate.axisColor ||
        guideColor != oldDelegate.guideColor;
  }
}
