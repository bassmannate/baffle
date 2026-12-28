import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../midi/mvave_eq_model.dart';
import '../../midi/mvave_preset_codec.dart';
import 'mvave_eq_graph.dart';

/// Complete M-Vave IR Box 9-band parametric EQ editor featuring:
/// - Interactive 2D frequency-response graph with 9 color-coordinated nodes
/// - 9 color-coordinated band selector chips directly below the graph
/// - Selected-band enable/bypass toggle and Frequency / Gain / Q sliders
/// - Global `eq_on` switch, Live RAM Preview switch, Revert, and Save EQ to Slot
class MvaveEqEditor extends StatelessWidget {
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

  static double _freqToNorm(int freqHz) {
    final minLog = math.log(MvaveEqLimits.minFreqHz);
    final span = math.log(MvaveEqLimits.maxFreqHz) - minLog;
    final clamped =
        freqHz.clamp(MvaveEqLimits.minFreqHz, MvaveEqLimits.maxFreqHz);
    return ((math.log(clamped) - minLog) / span).clamp(0.0, 1.0);
  }

  static int _normToFreq(double norm) {
    final t = norm.clamp(0.0, 1.0);
    final hz = MvaveEqLimits.minFreqHz *
        math.exp(t * math.log(MvaveEqLimits.maxFreqHz / MvaveEqLimits.minFreqHz));
    return hz.round().clamp(MvaveEqLimits.minFreqHz, MvaveEqLimits.maxFreqHz);
  }

  static double _qToNorm(int qTenths) {
    final minLog = math.log(MvaveEqLimits.minQTenths);
    final span = math.log(MvaveEqLimits.maxQTenths) - minLog;
    final clamped =
        qTenths.clamp(MvaveEqLimits.minQTenths, MvaveEqLimits.maxQTenths);
    return ((math.log(clamped) - minLog) / span).clamp(0.0, 1.0);
  }

  static int _normToQ(double norm) {
    final t = norm.clamp(0.0, 1.0);
    final q = MvaveEqLimits.minQTenths *
        math.exp(t * math.log(MvaveEqLimits.maxQTenths / MvaveEqLimits.minQTenths));
    return q.round().clamp(MvaveEqLimits.minQTenths, MvaveEqLimits.maxQTenths);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final bands = decodeMvaveEqBands(eqBlock);
    final safeIdx = selectedBandIndex.clamp(0, bands.length - 1);
    final selectedBand = bands[safeIdx];
    final selectedColor = mvaveEqBandColors[safeIdx % mvaveEqBandColors.length];
    final eqEnabled = eqOnRaw != 0;
    final canEdit = hasVerifiedBackup && !isBusy;

    return Container(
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
                  if (hasUnsavedChanges)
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
                    toggleKey: const ValueKey<String>('mvave_eq_global_switch'),
                    label: 'EQ On',
                    value: eqEnabled,
                    onChanged: canEdit ? onGlobalEqEnabledChanged : null,
                  ),
                  _CompactToggle(
                    toggleKey:
                        const ValueKey<String>('mvave_eq_live_preview_switch'),
                    label: 'Live Preview',
                    value: livePreviewEnabled,
                    onChanged: canEdit ? onLivePreviewChanged : null,
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            hasVerifiedBackup
                ? (livePreviewEnabled
                    ? 'Live Preview updates pedal RAM (Refresh 2 / eq_on Refresh 1). Click Save EQ to persist to flash.'
                    : 'Live Preview off — edits stay local until you click Save EQ to Slot.')
                : 'Read-only preview — create a verified 32-slot backup to unlock live EQ editing and Save.',
            style: theme.textTheme.labelSmall?.copyWith(
              color: hasVerifiedBackup
                  ? scheme.onSurfaceVariant
                  : const Color(0xFFFDE68A),
              fontSize: 10.5,
            ),
          ),
          const SizedBox(height: 8),

          // Interactive 2D Frequency Response Graph
          MvaveEqGraph(
            eqBlock: eqBlock,
            eqEnabled: eqEnabled,
            selectedBandIndex: safeIdx,
            isInteractive: canEdit,
            onBandSelected: onSelectedBandChanged,
            onBandDragged: (idx, freqHz, gainTenthsDb) {
              if (!canEdit) return;
              final band = bands[idx];
              onBandChanged(
                band.copyWith(
                  frequencyHz: freqHz,
                  gainTenthsDb: band.supportsGain ? gainTenthsDb : 0,
                ),
              );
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
                  chipKey: ValueKey<String>('mvave_eq_band_chip_${band.index}'),
                  band: band,
                  color: mvaveEqBandColors[band.index % mvaveEqBandColors.length],
                  isSelected: band.index == safeIdx,
                  onTap: () => onSelectedBandChanged(band.index),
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
                      toggleKey:
                          const ValueKey<String>('mvave_eq_band_enable_switch'),
                      label: selectedBand.enabled ? 'Enabled' : 'Bypassed',
                      value: selectedBand.enabled,
                      onChanged: canEdit
                          ? (enabled) => onBandChanged(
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
                  valueKey: const ValueKey<String>('mvave_eq_freq_value'),
                  sliderKey: const ValueKey<String>('mvave_eq_freq_slider'),
                  valueText: selectedBand.formatFrequency(),
                  value: _freqToNorm(selectedBand.frequencyHz),
                  activeColor: selectedColor,
                  onChanged: canEdit
                      ? (norm) => onBandChanged(
                            selectedBand.copyWith(
                              frequencyHz: _normToFreq(norm),
                            ),
                          )
                      : null,
                ),

                // Gain Slider (linear -12.0..+12.0 dB; disabled for HPF/LPF)
                _LabeledEqSlider(
                  label: 'Gain',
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
                  onChanged: (canEdit && selectedBand.supportsGain)
                      ? (v) => onBandChanged(
                            selectedBand.copyWith(gainTenthsDb: v.round()),
                          )
                      : null,
                ),

                // Q Slider (log-feel 0.1..16.0; enabled for Peak 1–5 only)
                _LabeledEqSlider(
                  label: 'Q',
                  valueKey: const ValueKey<String>('mvave_eq_q_value'),
                  sliderKey: const ValueKey<String>('mvave_eq_q_slider'),
                  valueText: selectedBand.supportsQ
                      ? selectedBand.formatQ()
                      : 'Fixed (${selectedBand.type == MvaveEqBandType.highPass || selectedBand.type == MvaveEqBandType.lowPass ? 'Filter' : 'Shelf'})',
                  value: selectedBand.supportsQ
                      ? _qToNorm(selectedBand.qTenths)
                      : 0.5,
                  activeColor: selectedColor,
                  onChanged: (canEdit && selectedBand.supportsQ)
                      ? (norm) => onBandChanged(
                            selectedBand.copyWith(qTenths: _normToQ(norm)),
                          )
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
                onPressed: (hasVerifiedBackup && hasUnsavedChanges && !isBusy)
                    ? onRevert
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
                onPressed: (hasVerifiedBackup && hasUnsavedChanges && !isBusy)
                    ? onSave
                    : null,
                icon: const Icon(Icons.save_outlined, size: 16),
                label: Text(isSaving ? 'Saving & Verifying...' : 'Save EQ to Slot'),
              ),
            ],
          ),
        ],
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

class _LabeledEqSlider extends StatelessWidget {
  const _LabeledEqSlider({
    required this.label,
    required this.valueKey,
    required this.sliderKey,
    required this.valueText,
    required this.value,
    required this.activeColor,
    required this.onChanged,
    this.min = 0.0,
    this.max = 1.0,
    this.divisions,
  });

  final String label;
  final Key valueKey;
  final Key sliderKey;
  final String valueText;
  final double value;
  final Color activeColor;
  final ValueChanged<double>? onChanged;
  final double min;
  final double max;
  final int? divisions;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final enabled = onChanged != null;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Row(
          children: <Widget>[
            Text(
              label,
              style: theme.textTheme.labelSmall?.copyWith(
                color: scheme.onSurfaceVariant,
                fontWeight: FontWeight.w600,
              ),
            ),
            const Spacer(),
            Text(
              valueText,
              key: valueKey,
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
          child: SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 3,
              activeTrackColor: activeColor,
              thumbColor: activeColor,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 13),
            ),
            child: Slider(
              key: sliderKey,
              value: value.clamp(min, max),
              min: min,
              max: max,
              divisions: divisions,
              onChanged: onChanged,
            ),
          ),
        ),
      ],
    );
  }
}

