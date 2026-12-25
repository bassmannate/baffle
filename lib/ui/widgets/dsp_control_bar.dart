import 'package:flutter/material.dart';

import '../../dsp/biquad_filter.dart';
import '../../dsp/ir_processor.dart';
import 'biquad_curve_view.dart';

/// Studio control bar for configuring batch DSP conversion options (including
/// collapsible companion HPF / LPF / 3-band EQ tone shaping) and importing
/// local WAV files into the slot list.
class DspControlBar extends StatefulWidget {
  const DspControlBar({
    super.key,
    required this.options,
    required this.fadeOutEnabled,
    required this.fadeOutSamples,
    required this.isBusy,
    required this.onOptionsChanged,
    required this.onFadeOutEnabledChanged,
    required this.onFadeOutSamplesChanged,
    this.onBatchImport,
    this.showImportActions = true,
    this.isDesktop = true,
    this.onImportFolder,
    this.targetSampleRate,
  });

  final IrProcessingOptions options;
  final bool fadeOutEnabled;
  final int fadeOutSamples;
  final bool isBusy;
  final ValueChanged<IrProcessingOptions> onOptionsChanged;
  final ValueChanged<bool> onFadeOutEnabledChanged;
  final ValueChanged<int> onFadeOutSamplesChanged;
  final VoidCallback? onBatchImport;
  final bool showImportActions;
  final bool isDesktop;
  final VoidCallback? onImportFolder;
  final int? targetSampleRate;

  @override
  State<DspControlBar> createState() => _DspControlBarState();
}

class _DspControlBarState extends State<DspControlBar> {
  bool _tonePanelExpanded = false;

  void _updateToneShaping(ToneShapingSettings nextTone) {
    widget.onOptionsChanged(
      widget.options.copyWith(toneShaping: nextTone),
    );
  }

  static String _formatGainDb(double db) {
    final normalized = db.abs() < 0.05 ? 0.0 : db;
    final sign = normalized > 0 ? '+' : '';
    return '$sign${normalized.toStringAsFixed(1)} dB';
  }

  static String _formatHz(double hz) {
    if (hz >= 1000.0) {
      final khz = hz / 1000.0;
      return khz == khz.roundToDouble()
          ? '${khz.toStringAsFixed(0)} kHz'
          : '${khz.toStringAsFixed(2).replaceFirst(RegExp(r'0$'), '')} kHz';
    }
    return '${hz.round()} Hz';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final options = widget.options;
    final tone = options.toneShaping;
    final toneActive = !tone.isBypassed;
    final isRms = options.normalizationMode == NormalizationMode.rms;
    final isOff = options.normalizationMode == NormalizationMode.none;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFF171A21),
        border: Border(
          bottom: BorderSide(
            color: scheme.outlineVariant.withValues(alpha: 0.35),
          ),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Wrap(
            spacing: 18,
            runSpacing: 10,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: <Widget>[
              Wrap(
                spacing: 16,
                runSpacing: 10,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  // Normalization Mode Selector (Peak vs RMS vs Off)
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      Text(
                        'Normalize',
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: scheme.onSurfaceVariant,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      SegmentedButton<NormalizationMode>(
                        key: const ValueKey<String>(
                          'normalization_mode_selector',
                        ),
                        showSelectedIcon: false,
                        style: ButtonStyle(
                          visualDensity: VisualDensity.compact,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          padding: WidgetStateProperty.all(
                            const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                          ),
                        ),
                        segments: const <ButtonSegment<NormalizationMode>>[
                          ButtonSegment<NormalizationMode>(
                            value: NormalizationMode.peak,
                            label: Text('Peak'),
                          ),
                          ButtonSegment<NormalizationMode>(
                            value: NormalizationMode.rms,
                            label: Text('RMS'),
                          ),
                          ButtonSegment<NormalizationMode>(
                            value: NormalizationMode.none,
                            label: Text('Off'),
                          ),
                        ],
                        selected: <NormalizationMode>{
                          options.normalizationMode,
                        },
                        onSelectionChanged: widget.isBusy
                            ? null
                            : (selection) {
                                widget.onOptionsChanged(
                                  options.copyWith(
                                    normalizationMode: selection.first,
                                  ),
                                );
                              },
                      ),
                    ],
                  ),

                  // Target Ceiling / RMS Level Slider
                  if (!isOff)
                    Wrap(
                      spacing: 4,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        Text(
                          isRms ? 'RMS Target' : 'Peak Ceiling',
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: scheme.onSurfaceVariant,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        SizedBox(
                          width: 128,
                          child: SliderTheme(
                            data: SliderTheme.of(context).copyWith(
                              trackHeight: 3,
                              thumbShape: const RoundSliderThumbShape(
                                enabledThumbRadius: 7,
                              ),
                              overlayShape: const RoundSliderOverlayShape(
                                overlayRadius: 14,
                              ),
                            ),
                            child: isRms
                                ? Slider(
                                    key: const ValueKey<String>(
                                      'rms_level_slider',
                                    ),
                                    value:
                                        options.targetRmsDbFs.clamp(-24.0, -10.0),
                                    min: -24.0,
                                    max: -10.0,
                                    divisions: 28,
                                    onChanged: widget.isBusy
                                        ? null
                                        : (value) => widget.onOptionsChanged(
                                              options.copyWith(
                                                targetRmsDbFs: value,
                                              ),
                                            ),
                                  )
                                : Slider(
                                    key: const ValueKey<String>(
                                      'peak_ceiling_slider',
                                    ),
                                    value:
                                        options.targetPeakDbFs.clamp(-6.0, 0.0),
                                    min: -6.0,
                                    max: 0.0,
                                    divisions: 24,
                                    onChanged: widget.isBusy
                                        ? null
                                        : (value) => widget.onOptionsChanged(
                                              options.copyWith(
                                                targetPeakDbFs: value,
                                              ),
                                            ),
                                  ),
                          ),
                        ),
                        SizedBox(
                          width: 72,
                          child: Text(
                            isRms
                                ? '${options.targetRmsDbFs.toStringAsFixed(1)} dBFS'
                                : '${options.targetPeakDbFs.toStringAsFixed(2)} dBFS',
                            style: theme.textTheme.bodySmall?.copyWith(
                              fontFeatures: const <FontFeature>[
                                FontFeature.tabularFigures(),
                              ],
                              color: scheme.primary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),

                  // Peak safety ceiling readout/control when RMS mode is active
                  if (isRms)
                    Wrap(
                      spacing: 4,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        Text(
                          'Safety Peak',
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        SizedBox(
                          width: 96,
                          child: SliderTheme(
                            data: SliderTheme.of(context).copyWith(
                              trackHeight: 3,
                              thumbShape: const RoundSliderThumbShape(
                                enabledThumbRadius: 6,
                              ),
                              overlayShape: const RoundSliderOverlayShape(
                                overlayRadius: 12,
                              ),
                            ),
                            child: Slider(
                              key: const ValueKey<String>(
                                'rms_safety_peak_slider',
                              ),
                              value: options.targetPeakDbFs.clamp(-6.0, 0.0),
                              min: -6.0,
                              max: 0.0,
                              divisions: 24,
                              onChanged: widget.isBusy
                                  ? null
                                  : (value) => widget.onOptionsChanged(
                                        options.copyWith(targetPeakDbFs: value),
                                      ),
                            ),
                          ),
                        ),
                        Text(
                          '${options.targetPeakDbFs.toStringAsFixed(1)} dB',
                          style: theme.textTheme.bodySmall?.copyWith(
                            fontFeatures: const <FontFeature>[
                              FontFeature.tabularFigures(),
                            ],
                          ),
                        ),
                      ],
                    ),

                  // Cosine Tail Fade-Out Toggle + Length Control
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      Text(
                        'Cosine Fade',
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: scheme.onSurfaceVariant,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Transform.scale(
                        scale: 0.82,
                        child: Switch(
                          key: const ValueKey<String>('cosine_fade_switch'),
                          value: widget.fadeOutEnabled,
                          onChanged: widget.isBusy
                              ? null
                              : widget.onFadeOutEnabledChanged,
                        ),
                      ),
                      if (widget.fadeOutEnabled) ...<Widget>[
                        SizedBox(
                          width: 92,
                          child: SliderTheme(
                            data: SliderTheme.of(context).copyWith(
                              trackHeight: 3,
                              thumbShape: const RoundSliderThumbShape(
                                enabledThumbRadius: 6,
                              ),
                              overlayShape: const RoundSliderOverlayShape(
                                overlayRadius: 12,
                              ),
                            ),
                            child: Slider(
                              key: const ValueKey<String>('cosine_fade_slider'),
                              value:
                                  widget.fadeOutSamples.clamp(16, 128).toDouble(),
                              min: 16,
                              max: 128,
                              divisions: 14,
                              onChanged: widget.isBusy
                                  ? null
                                  : (value) => widget.onFadeOutSamplesChanged(
                                        value.round(),
                                      ),
                            ),
                          ),
                        ),
                        Text(
                          '${widget.fadeOutSamples} smp',
                          style: theme.textTheme.bodySmall?.copyWith(
                            fontFeatures: const <FontFeature>[
                              FontFeature.tabularFigures(),
                            ],
                          ),
                        ),
                      ] else
                        Text(
                          'Off',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),

                  // Collapsible Tone Shaping (HPF / LPF / EQ) chip toggle
                  OutlinedButton(
                    key: const ValueKey<String>('tone_shaping_toggle_button'),
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      backgroundColor: toneActive
                          ? scheme.primary.withValues(alpha: 0.14)
                          : _tonePanelExpanded
                              ? const Color(0xFF1F2430)
                              : null,
                      side: BorderSide(
                        color: toneActive
                            ? scheme.primary.withValues(alpha: 0.65)
                            : scheme.outlineVariant.withValues(alpha: 0.45),
                      ),
                    ),
                    onPressed: () {
                      setState(() {
                        _tonePanelExpanded = !_tonePanelExpanded;
                      });
                    },
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(
                          Icons.tune,
                          size: 16,
                          color: toneActive
                              ? scheme.primary
                              : scheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            'Tone Shaping (HPF / LPF / EQ)',
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelMedium?.copyWith(
                              color: toneActive
                                  ? scheme.primary
                                  : scheme.onSurface,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        if (toneActive) ...<Widget>[
                          const SizedBox(width: 6),
                          Container(
                            key: const ValueKey<String>(
                              'tone_shaping_active_badge',
                            ),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 1.5,
                            ),
                            decoration: BoxDecoration(
                              color: scheme.primary.withValues(alpha: 0.22),
                              borderRadius: BorderRadius.circular(999),
                              border: Border.all(
                                color: scheme.primary.withValues(alpha: 0.55),
                              ),
                            ),
                            child: Text(
                              'Active (${tone.activeStageCount})',
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: scheme.primary,
                                fontWeight: FontWeight.w700,
                                fontSize: 10,
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(width: 4),
                        Icon(
                          _tonePanelExpanded
                              ? Icons.expand_less
                              : Icons.expand_more,
                          size: 18,
                          color: scheme.onSurfaceVariant,
                        ),
                      ],
                    ),
                  ),
                ],
              ),

              // WAV import action buttons (desktop: Add WAVs... & Import Folder...;
              // Android: Batch Import WAVs via SAF)
              if (widget.showImportActions && widget.onBatchImport != null)
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        FilledButton.tonalIcon(
                          key: const ValueKey<String>('batch_import_button'),
                          onPressed: widget.isBusy ? null : widget.onBatchImport,
                          icon: const Icon(Icons.playlist_add, size: 18),
                          label: Text(
                            widget.isDesktop ? 'Add WAVs...' : 'Batch Import WAVs',
                          ),
                        ),
                        if (widget.isDesktop && widget.onImportFolder != null)
                          OutlinedButton.icon(
                            key: const ValueKey<String>('import_folder_button'),
                            onPressed:
                                widget.isBusy ? null : widget.onImportFolder,
                            icon: const Icon(
                              Icons.drive_folder_upload_outlined,
                              size: 18,
                            ),
                            label: const Text('Import Folder...'),
                          ),
                      ],
                    ),
                    if (widget.isDesktop) ...<Widget>[
                      const SizedBox(height: 4),
                      Text(
                        'Tip: Drop .wav files or folders anywhere on this window',
                        key: const ValueKey<String>('desktop_drop_hint'),
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant.withValues(alpha: 0.78),
                        ),
                      ),
                    ],
                  ],
                ),
            ],
          ),
          if (_tonePanelExpanded) ...<Widget>[
            const SizedBox(height: 10),
            _buildToneShapingPanel(theme, scheme, tone, toneActive),
          ],
        ],
      ),
    );
  }

  Widget _buildToneShapingPanel(
    ThemeData theme,
    ColorScheme scheme,
    ToneShapingSettings tone,
    bool toneActive,
  ) {
    final compactSliderTheme = SliderTheme.of(context).copyWith(
      trackHeight: 3,
      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
      overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final isNarrow = constraints.maxWidth < 560;
        final cardWidth = isNarrow ? constraints.maxWidth - 20 : 250.0;
        final midCardWidth = isNarrow ? constraints.maxWidth - 20 : 300.0;

        return Container(
          key: const ValueKey<String>('tone_shaping_panel'),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: const Color(0xFF12151D),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: toneActive
                  ? scheme.primary.withValues(alpha: 0.45)
                  : scheme.outlineVariant.withValues(alpha: 0.35),
            ),
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: isNarrow ? 230 : 265,
            ),
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  // Panel header + Reset / Bypass button
                  Wrap(
                    spacing: 10,
                    runSpacing: 6,
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: <Widget>[
                          Text(
                            'Pre-Baked IR Tone Shaping',
                            style: theme.textTheme.labelMedium?.copyWith(
                              fontWeight: FontWeight.w700,
                              color: scheme.onSurface,
                            ),
                          ),
                          Text(
                            toneActive
                                ? tone.describeActiveSummary()
                                : 'Bypassed (bit-exact Milestone 1–4B output)',
                            key: const ValueKey<String>('tone_shaping_summary'),
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: toneActive
                                  ? scheme.primary
                                  : scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                      OutlinedButton.icon(
                        key: const ValueKey<String>(
                          'tone_shaping_reset_button',
                        ),
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 4,
                          ),
                        ),
                        onPressed: (widget.isBusy || !toneActive)
                            ? null
                            : () => _updateToneShaping(
                                  ToneShapingSettings.bypassed,
                                ),
                        icon: const Icon(Icons.restart_alt, size: 15),
                        label: const Text('Reset / Bypass'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),

                  // Live RBJ biquad magnitude-response curve preview
                  BiquadCurveView(
                    settings: tone,
                    sampleRate:
                        (widget.targetSampleRate ??
                                widget.options.targetSampleRate)
                            .toDouble(),
                    height: isNarrow ? 88.0 : 94.0,
                  ),
                  const SizedBox(height: 10),

                  // Controls grid (responsive Wrap)
                  SliderTheme(
                    data: compactSliderTheme,
                    child: Wrap(
                      spacing: 10,
                      runSpacing: 10,
                      children: <Widget>[
                        // High-Pass Filter card
                        _ToneSectionCard(
                          width: cardWidth,
                          active: tone.hpfEnabled,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              Row(
                                children: <Widget>[
                                  Expanded(
                                    child: Text(
                                      'HPF (12 dB/oct)',
                                      style: theme.textTheme.labelSmall
                                          ?.copyWith(
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                  Text(
                                    tone.hpfEnabled
                                        ? _formatHz(tone.hpfHz)
                                        : 'Off',
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      color: tone.hpfEnabled
                                          ? scheme.primary
                                          : scheme.onSurfaceVariant,
                                      fontWeight: FontWeight.w600,
                                      fontFeatures: const <FontFeature>[
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 4),
                                  Transform.scale(
                                    scale: 0.78,
                                    child: Switch(
                                      key: const ValueKey<String>(
                                        'tone_hpf_switch',
                                      ),
                                      value: tone.hpfEnabled,
                                      onChanged: widget.isBusy
                                          ? null
                                          : (enabled) => _updateToneShaping(
                                                tone.copyWith(
                                                  hpfEnabled: enabled,
                                                ),
                                              ),
                                    ),
                                  ),
                                ],
                              ),
                              Slider(
                                key: const ValueKey<String>('tone_hpf_slider'),
                                value: tone.hpfHz.clamp(
                                  ToneShapingSettings.minHpfHz,
                                  ToneShapingSettings.maxHpfHz,
                                ),
                                min: ToneShapingSettings.minHpfHz,
                                max: ToneShapingSettings.maxHpfHz,
                                divisions: 38,
                                onChanged: (widget.isBusy || !tone.hpfEnabled)
                                    ? null
                                    : (hz) => _updateToneShaping(
                                          tone.copyWith(hpfHz: hz),
                                        ),
                              ),
                            ],
                          ),
                        ),

                        // Low-Pass Filter card
                        _ToneSectionCard(
                          width: cardWidth,
                          active: tone.lpfEnabled,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              Row(
                                children: <Widget>[
                                  Expanded(
                                    child: Text(
                                      'LPF (12 dB/oct)',
                                      style: theme.textTheme.labelSmall
                                          ?.copyWith(
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                  Text(
                                    tone.lpfEnabled
                                        ? _formatHz(tone.lpfHz)
                                        : 'Off',
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      color: tone.lpfEnabled
                                          ? scheme.primary
                                          : scheme.onSurfaceVariant,
                                      fontWeight: FontWeight.w600,
                                      fontFeatures: const <FontFeature>[
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 4),
                                  Transform.scale(
                                    scale: 0.78,
                                    child: Switch(
                                      key: const ValueKey<String>(
                                        'tone_lpf_switch',
                                      ),
                                      value: tone.lpfEnabled,
                                      onChanged: widget.isBusy
                                          ? null
                                          : (enabled) => _updateToneShaping(
                                                tone.copyWith(
                                                  lpfEnabled: enabled,
                                                ),
                                              ),
                                    ),
                                  ),
                                ],
                              ),
                              Slider(
                                key: const ValueKey<String>('tone_lpf_slider'),
                                value: tone.lpfHz.clamp(
                                  ToneShapingSettings.minLpfHz,
                                  ToneShapingSettings.maxLpfHz,
                                ),
                                min: ToneShapingSettings.minLpfHz,
                                max: ToneShapingSettings.maxLpfHz,
                                divisions: 64,
                                onChanged: (widget.isBusy || !tone.lpfEnabled)
                                    ? null
                                    : (hz) => _updateToneShaping(
                                          tone.copyWith(lpfHz: hz),
                                        ),
                              ),
                            ],
                          ),
                        ),

                        // Low Shelf & High Shelf EQ card
                        _ToneSectionCard(
                          width: cardWidth,
                          active: tone.lowShelfGainDb.abs() >
                                  ToneShapingSettings.gainBypassEpsilon ||
                              tone.highShelfGainDb.abs() >
                                  ToneShapingSettings.gainBypassEpsilon,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              _LabeledSliderRow(
                                label:
                                    'Low (${tone.lowShelfHz.round()} Hz)',
                                valueText: _formatGainDb(tone.lowShelfGainDb),
                                active: tone.lowShelfGainDb.abs() >
                                    ToneShapingSettings.gainBypassEpsilon,
                                slider: Slider(
                                  key: const ValueKey<String>(
                                    'tone_low_shelf_slider',
                                  ),
                                  value: tone.lowShelfGainDb.clamp(
                                    ToneShapingSettings.minGainDb,
                                    ToneShapingSettings.maxGainDb,
                                  ),
                                  min: ToneShapingSettings.minGainDb,
                                  max: ToneShapingSettings.maxGainDb,
                                  divisions: 48,
                                  onChanged: widget.isBusy
                                      ? null
                                      : (db) => _updateToneShaping(
                                            tone.copyWith(lowShelfGainDb: db),
                                          ),
                                ),
                              ),
                              _LabeledSliderRow(
                                label:
                                    'High (${_formatHz(tone.highShelfHz)})',
                                valueText: _formatGainDb(tone.highShelfGainDb),
                                active: tone.highShelfGainDb.abs() >
                                    ToneShapingSettings.gainBypassEpsilon,
                                slider: Slider(
                                  key: const ValueKey<String>(
                                    'tone_high_shelf_slider',
                                  ),
                                  value: tone.highShelfGainDb.clamp(
                                    ToneShapingSettings.minGainDb,
                                    ToneShapingSettings.maxGainDb,
                                  ),
                                  min: ToneShapingSettings.minGainDb,
                                  max: ToneShapingSettings.maxGainDb,
                                  divisions: 48,
                                  onChanged: widget.isBusy
                                      ? null
                                      : (db) => _updateToneShaping(
                                            tone.copyWith(highShelfGainDb: db),
                                          ),
                                ),
                              ),
                            ],
                          ),
                        ),

                        // Parametric Mid Peaking EQ card (Gain + Hz + Q)
                        _ToneSectionCard(
                          width: midCardWidth,
                          active: tone.midGainDb.abs() >
                              ToneShapingSettings.gainBypassEpsilon,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              _LabeledSliderRow(
                                label: 'Mid Gain',
                                valueText: _formatGainDb(tone.midGainDb),
                                active: tone.midGainDb.abs() >
                                    ToneShapingSettings.gainBypassEpsilon,
                                slider: Slider(
                                  key: const ValueKey<String>(
                                    'tone_mid_gain_slider',
                                  ),
                                  value: tone.midGainDb.clamp(
                                    ToneShapingSettings.minGainDb,
                                    ToneShapingSettings.maxGainDb,
                                  ),
                                  min: ToneShapingSettings.minGainDb,
                                  max: ToneShapingSettings.maxGainDb,
                                  divisions: 48,
                                  onChanged: widget.isBusy
                                      ? null
                                      : (db) => _updateToneShaping(
                                            tone.copyWith(midGainDb: db),
                                          ),
                                ),
                              ),
                              _LabeledSliderRow(
                                label: 'Mid Freq',
                                valueText: _formatHz(tone.midHz),
                                active: tone.midGainDb.abs() >
                                    ToneShapingSettings.gainBypassEpsilon,
                                slider: Slider(
                                  key: const ValueKey<String>(
                                    'tone_mid_freq_slider',
                                  ),
                                  value: tone.midHz.clamp(
                                    ToneShapingSettings.minMidHz,
                                    ToneShapingSettings.maxMidHz,
                                  ),
                                  min: ToneShapingSettings.minMidHz,
                                  max: ToneShapingSettings.maxMidHz,
                                  divisions: 75,
                                  onChanged: widget.isBusy
                                      ? null
                                      : (hz) => _updateToneShaping(
                                            tone.copyWith(midHz: hz),
                                          ),
                                ),
                              ),
                              _LabeledSliderRow(
                                label: 'Mid Q',
                                valueText: 'Q ${tone.midQ.toStringAsFixed(1)}',
                                active: tone.midGainDb.abs() >
                                    ToneShapingSettings.gainBypassEpsilon,
                                slider: Slider(
                                  key: const ValueKey<String>(
                                    'tone_mid_q_slider',
                                  ),
                                  value: tone.midQ.clamp(
                                    ToneShapingSettings.minMidQ,
                                    ToneShapingSettings.maxMidQ,
                                  ),
                                  min: ToneShapingSettings.minMidQ,
                                  max: ToneShapingSettings.maxMidQ,
                                  divisions: 35,
                                  onChanged: widget.isBusy
                                      ? null
                                      : (q) => _updateToneShaping(
                                            tone.copyWith(midQ: q),
                                          ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _ToneSectionCard extends StatelessWidget {
  const _ToneSectionCard({
    required this.width,
    required this.active,
    required this.child,
  });

  final double width;
  final bool active;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: width > 0 ? width : null,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: const Color(0xFF181C26),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: active
              ? scheme.primary.withValues(alpha: 0.45)
              : scheme.outlineVariant.withValues(alpha: 0.3),
        ),
      ),
      child: child,
    );
  }
}

class _LabeledSliderRow extends StatelessWidget {
  const _LabeledSliderRow({
    required this.label,
    required this.valueText,
    required this.active,
    required this.slider,
  });

  final String label;
  final String valueText;
  final bool active;
  final Widget slider;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            Text(
              valueText,
              style: theme.textTheme.labelSmall?.copyWith(
                color: active ? scheme.primary : scheme.onSurfaceVariant,
                fontWeight: FontWeight.w600,
                fontFeatures: const <FontFeature>[
                  FontFeature.tabularFigures(),
                ],
              ),
            ),
          ],
        ),
        SizedBox(height: 26, child: slider),
      ],
    );
  }
}
