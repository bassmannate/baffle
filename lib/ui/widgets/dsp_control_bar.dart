import 'package:flutter/material.dart';

import '../../dsp/ir_processor.dart';

/// Studio control bar for configuring batch DSP conversion options and
/// importing multiple local WAV files into the 11-slot list.
class DspControlBar extends StatelessWidget {
  const DspControlBar({
    super.key,
    required this.options,
    required this.fadeOutEnabled,
    required this.fadeOutSamples,
    required this.isBusy,
    required this.onOptionsChanged,
    required this.onFadeOutEnabledChanged,
    required this.onFadeOutSamplesChanged,
    required this.onBatchImport,
    this.isDesktop = true,
    this.onImportFolder,
  });

  final IrProcessingOptions options;
  final bool fadeOutEnabled;
  final int fadeOutSamples;
  final bool isBusy;
  final ValueChanged<IrProcessingOptions> onOptionsChanged;
  final ValueChanged<bool> onFadeOutEnabledChanged;
  final ValueChanged<int> onFadeOutSamplesChanged;
  final VoidCallback onBatchImport;
  final bool isDesktop;
  final VoidCallback? onImportFolder;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isRms = options.normalizationMode == NormalizationMode.rms;
    final isOff = options.normalizationMode == NormalizationMode.none;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFF171A21),
        border: Border(
          bottom: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.35)),
        ),
      ),
      child: Wrap(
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
              Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    'Normalize',
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 8),
                  SegmentedButton<NormalizationMode>(
                    key: const ValueKey<String>('normalization_mode_selector'),
                    showSelectedIcon: false,
                    style: ButtonStyle(
                      visualDensity: VisualDensity.compact,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      padding: WidgetStateProperty.all(
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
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
                    selected: <NormalizationMode>{options.normalizationMode},
                    onSelectionChanged: isBusy
                        ? null
                        : (selection) {
                            onOptionsChanged(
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
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      isRms ? 'RMS Target' : 'Peak Ceiling',
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(width: 4),
                    SizedBox(
                      width: 140,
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
                                key: const ValueKey<String>('rms_level_slider'),
                                value: options.targetRmsDbFs.clamp(-24.0, -10.0),
                                min: -24.0,
                                max: -10.0,
                                divisions: 28,
                                onChanged: isBusy
                                    ? null
                                    : (value) => onOptionsChanged(
                                          options.copyWith(
                                            targetRmsDbFs: value,
                                          ),
                                        ),
                              )
                            : Slider(
                                key: const ValueKey<String>('peak_ceiling_slider'),
                                value: options.targetPeakDbFs.clamp(-6.0, 0.0),
                                min: -6.0,
                                max: 0.0,
                                divisions: 24,
                                onChanged: isBusy
                                    ? null
                                    : (value) => onOptionsChanged(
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
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      'Safety Peak',
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(width: 4),
                    SizedBox(
                      width: 100,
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
                          key: const ValueKey<String>('rms_safety_peak_slider'),
                          value: options.targetPeakDbFs.clamp(-6.0, 0.0),
                          min: -6.0,
                          max: 0.0,
                          divisions: 24,
                          onChanged: isBusy
                              ? null
                              : (value) => onOptionsChanged(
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
              Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    'Cosine Fade',
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Transform.scale(
                    scale: 0.82,
                    child: Switch(
                      key: const ValueKey<String>('cosine_fade_switch'),
                      value: fadeOutEnabled,
                      onChanged: isBusy ? null : onFadeOutEnabledChanged,
                    ),
                  ),
                  if (fadeOutEnabled) ...<Widget>[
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
                          key: const ValueKey<String>('cosine_fade_slider'),
                          value: fadeOutSamples.clamp(16, 128).toDouble(),
                          min: 16,
                          max: 128,
                          divisions: 14,
                          onChanged: isBusy
                              ? null
                              : (value) =>
                                  onFadeOutSamplesChanged(value.round()),
                        ),
                      ),
                    ),
                    Text(
                      '$fadeOutSamples smp',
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
            ],
          ),

          // WAV import action buttons (desktop: Add WAVs... & Import Folder...;
          // Android: Batch Import WAVs via SAF)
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
                    onPressed: isBusy ? null : onBatchImport,
                    icon: const Icon(Icons.playlist_add, size: 18),
                    label: Text(
                      isDesktop ? 'Add WAVs...' : 'Batch Import WAVs',
                    ),
                  ),
                  if (isDesktop && onImportFolder != null)
                    OutlinedButton.icon(
                      key: const ValueKey<String>('import_folder_button'),
                      onPressed: isBusy ? null : onImportFolder,
                      icon: const Icon(
                        Icons.drive_folder_upload_outlined,
                        size: 18,
                      ),
                      label: const Text('Import Folder...'),
                    ),
                ],
              ),
              if (isDesktop) ...<Widget>[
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
    );
  }
}

