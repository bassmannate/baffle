import 'package:flutter/material.dart';

import '../dsp/ir_processor.dart';
import '../midi/mvave_eq_model.dart';
import '../midi/mvave_preset_codec.dart';
import '../services/mvave_backup_service.dart';

/// Dry-run confirmation dialog presented before writing a staged IR to a
/// single M-Vave IR Box slot and saving it to flash.
class MvaveWriteConfirmDialog extends StatelessWidget {
  const MvaveWriteConfirmDialog({
    super.key,
    required this.wireSlot,
    required this.isAlreadyActive,
    required this.currentPreset,
    required this.targetName,
    required this.cabOnRawOverride,
    required this.sourceFileName,
    required this.sourceSampleRate,
    required this.sourceBitDepth,
    required this.sourceChannels,
    required this.wasResampled,
    required this.peakDbFsText,
    required this.options,
    required this.backupReceipt,
  });

  final int wireSlot;
  final bool isAlreadyActive;
  final MvavePresetBlock currentPreset;
  final String targetName;
  final int? cabOnRawOverride;
  final String sourceFileName;
  final int sourceSampleRate;
  final int sourceBitDepth;
  final int sourceChannels;
  final bool wasResampled;
  final String peakDbFsText;
  final IrProcessingOptions options;
  final MvaveBackupReceipt backupReceipt;

  static String _hexByte(int value) =>
      '0x${(value & 0xFF).toRadixString(16).toUpperCase().padLeft(2, '0')}';

  static String _formatKhz(int hz) {
    final khz = hz / 1000.0;
    if ((khz - khz.roundToDouble()).abs() < 0.01) {
      return '${khz.round()} kHz';
    }
    return '${khz.toStringAsFixed(1)} kHz';
  }

  static String _formatUtc(DateTime dt) {
    final u = dt.toUtc();
    return '${u.year.toString().padLeft(4, '0')}-'
        '${u.month.toString().padLeft(2, '0')}-'
        '${u.day.toString().padLeft(2, '0')} '
        '${u.hour.toString().padLeft(2, '0')}:'
        '${u.minute.toString().padLeft(2, '0')}:'
        '${u.second.toString().padLeft(2, '0')} UTC';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final slotLabel = formatDisplaySlot(wireSlot);
    final oldName = currentPreset.name;
    final nameChanged = oldName != targetName;
    final resampleSummary = wasResampled
        ? '${_formatKhz(sourceSampleRate)} -> ${_formatKhz(MvavePresetLayout.irSampleRate)}'
        : '${_formatKhz(sourceSampleRate)} native';
    final normSummary = switch (options.normalizationMode) {
      NormalizationMode.none => 'Off',
      NormalizationMode.peak =>
        'Peak ${options.targetPeakDbFs.toStringAsFixed(1)} dBFS',
      NormalizationMode.rms =>
        'RMS ${options.targetRmsDbFs.toStringAsFixed(1)} dBFS '
            '(cap ${options.targetPeakDbFs.toStringAsFixed(1)} dBFS)',
    };
    final fadeSummary = options.fadeOutSamples > 0
        ? '${options.fadeOutSamples} smp cosine fade'
        : 'Fade off';
    final toneSummary = options.toneShaping.isBypassed
        ? 'Flat / bypass'
        : options.toneShaping.describeActiveSummary();

    final cabSummary = cabOnRawOverride != null
        ? '${_hexByte(currentPreset.cabOnRaw)} -> ${_hexByte(cabOnRawOverride!)} (opt-in)'
        : '${_hexByte(currentPreset.cabOnRaw)} (preserved)';

    final steps = <String>[
      if (!isAlreadyActive) 'Activate Slot $slotLabel',
      'Write RAM (24 B header + 6,164 B CAB+IR in 173 B chunks)',
      'Refresh(1)',
      'Save to flash (0xF0000000 + $wireSlot)',
      'Read-back verify (raw flash 0x70000000 window + name table)',
    ];

    return AlertDialog(
      key: const ValueKey<String>('mvave_write_confirm_dialog'),
      backgroundColor: const Color(0xFF1A1E28),
      title: Row(
        children: <Widget>[
          Icon(Icons.upload_file_outlined, color: scheme.primary, size: 22),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'Confirm Write to Slot $slotLabel',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              _DialogSection(
                title: 'TARGET & VERIFIED BACKUP',
                children: <Widget>[
                  _DiffRow(label: 'Target Slot', value: 'Slot $slotLabel (wire $wireSlot)'),
                  _DiffRow(
                    label: 'Name',
                    value: nameChanged
                        ? '"$oldName" -> "$targetName"'
                        : 'Unchanged ("$oldName")',
                    highlight: nameChanged,
                  ),
                  _DiffRow(
                    label: 'Backup Timestamp',
                    value: _formatUtc(backupReceipt.createdAt),
                  ),
                  _DiffRow(
                    label: 'Backup Path',
                    value: backupReceipt.backupDirectoryPath,
                    wrapValue: true,
                  ),
                ],
              ),
              const SizedBox(height: 10),
              _DialogSection(
                title: 'STAGED IR & DSP SUMMARY',
                children: <Widget>[
                  _DiffRow(
                    label: 'Source WAV',
                    value: sourceFileName,
                    wrapValue: true,
                  ),
                  _DiffRow(
                    label: 'Input Format',
                    value: '$sourceBitDepth-bit · ${sourceChannels}ch · $resampleSummary',
                  ),
                  _DiffRow(
                    label: 'Output Format',
                    value: '44.1 kHz / 24-bit Mono · 2,048 smp / 46.4 ms',
                  ),
                  _DiffRow(label: 'Peak Level', value: peakDbFsText),
                  _DiffRow(label: 'Normalize / Fade', value: '$normSummary · $fadeSummary'),
                  _DiffRow(
                    label: 'Tone Shaping',
                    value: toneSummary,
                    highlight: !options.toneShaping.isBypassed,
                    wrapValue: true,
                  ),
                ],
              ),
              const SizedBox(height: 10),
              _DialogSection(
                title: 'PRESERVED BYTES (VERBATIM)',
                children: <Widget>[
                  _DiffRow(
                    label: 'volume (0x2B)',
                    value: '${currentPreset.volume} (${_hexByte(currentPreset.volume)})',
                  ),
                  _DiffRow(
                    label: 'cab_on (0x11)',
                    value: cabSummary,
                    highlight: cabOnRawOverride != null,
                  ),
                  _DiffRow(
                    label: 'eq_on (0x12)',
                    value: '${_hexByte(currentPreset.eqOnRaw)} (preserved)',
                  ),
                  const _DiffRow(
                    label: 'EQ Block',
                    value: '40 B at 0x1C00–0x1C27 (preserved)',
                  ),
                  const _DiffRow(
                    label: 'Padding Regions',
                    value: '0x182C–0x1BFF & 0x1C28–0x1FFF (preserved)',
                  ),
                ],
              ),
              const SizedBox(height: 10),
              _DialogSection(
                title: 'OPERATION STEPS',
                children: <Widget>[
                  for (int i = 0; i < steps.length; i++)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2),
                      child: Text(
                        '${i + 1}. ${steps[i]}',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurface,
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          key: const ValueKey<String>('mvave_write_cancel_button'),
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton.icon(
          key: const ValueKey<String>('mvave_write_confirm_button'),
          onPressed: () => Navigator.of(context).pop(true),
          icon: const Icon(Icons.verified_outlined, size: 17),
          label: const Text('Write & Verify'),
        ),
      ],
    );
  }
}

/// Dry-run confirmation dialog presented before restoring a **single** slot
/// from a verified 32-slot local backup.
class MvaveRestoreConfirmDialog extends StatelessWidget {
  const MvaveRestoreConfirmDialog({
    super.key,
    required this.wireSlot,
    required this.isAlreadyActive,
    required this.currentPreset,
    required this.backupSlot,
  });

  final int wireSlot;
  final bool isAlreadyActive;
  final MvavePresetBlock currentPreset;
  final LoadedMvaveBackupSlot backupSlot;

  static String _hexByte(int value) =>
      '0x${(value & 0xFF).toRadixString(16).toUpperCase().padLeft(2, '0')}';

  static bool _bytesEqual(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static String _formatUtc(DateTime dt) {
    final u = dt.toUtc();
    return '${u.year.toString().padLeft(4, '0')}-'
        '${u.month.toString().padLeft(2, '0')}-'
        '${u.day.toString().padLeft(2, '0')} '
        '${u.hour.toString().padLeft(2, '0')}:'
        '${u.minute.toString().padLeft(2, '0')}:'
        '${u.second.toString().padLeft(2, '0')} UTC';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final slotLabel = formatDisplaySlot(wireSlot);
    final target = backupSlot.preset;
    final irDiffers = !_bytesEqual(currentPreset.irPcmBytes, target.irPcmBytes);
    final eqDiffers = !_bytesEqual(currentPreset.eqBytes, target.eqBytes);

    final steps = <String>[
      if (!isAlreadyActive) 'Activate Slot $slotLabel',
      if (eqDiffers)
        'Write RAM (header + CAB+IR + 40 B EQ block)'
      else
        'Write RAM (24 B header + 6,164 B CAB+IR)',
      if (eqDiffers) 'Refresh(1) + Refresh(2)' else 'Refresh(1) only',
      'Save to flash (0xF0000000 + $wireSlot)',
      'Read-back verify (byte-for-byte including cab_on=${_hexByte(target.cabOnRaw)})',
    ];

    return AlertDialog(
      key: const ValueKey<String>('mvave_restore_confirm_dialog'),
      backgroundColor: const Color(0xFF1A1E28),
      title: Row(
        children: <Widget>[
          const Icon(Icons.restore_outlined, color: Color(0xFF38BDF8), size: 22),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'Restore Slot $slotLabel from Backup?',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              _DialogSection(
                title: 'BACKUP SOURCE',
                children: <Widget>[
                  _DiffRow(label: 'Slot File', value: backupSlot.fileName),
                  _DiffRow(label: 'CRC32', value: backupSlot.crc32),
                  _DiffRow(
                    label: 'Backup Timestamp',
                    value: _formatUtc(backupSlot.backupCreatedAt),
                  ),
                  _DiffRow(
                    label: 'Backup Path',
                    value: backupSlot.backupDirectoryPath,
                    wrapValue: true,
                  ),
                ],
              ),
              const SizedBox(height: 10),
              _DialogSection(
                title: 'CURRENT PEDAL VS BACKUP',
                children: <Widget>[
                  _DiffRow(
                    label: 'Name',
                    value: currentPreset.name == target.name
                        ? 'Unchanged ("${target.name}")'
                        : '"${currentPreset.name}" -> "${target.name}"',
                    highlight: currentPreset.name != target.name,
                  ),
                  _DiffRow(
                    label: 'volume (0x2B)',
                    value: currentPreset.volume == target.volume
                        ? '${target.volume} (unchanged)'
                        : '${currentPreset.volume} -> ${target.volume}',
                    highlight: currentPreset.volume != target.volume,
                  ),
                  _DiffRow(
                    label: 'cab_on (0x11)',
                    value: currentPreset.cabOnRaw == target.cabOnRaw
                        ? '${_hexByte(target.cabOnRaw)} (unchanged)'
                        : '${_hexByte(currentPreset.cabOnRaw)} -> ${_hexByte(target.cabOnRaw)}',
                    highlight: currentPreset.cabOnRaw != target.cabOnRaw,
                  ),
                  _DiffRow(
                    label: 'eq_on (0x12)',
                    value: currentPreset.eqOnRaw == target.eqOnRaw
                        ? '${_hexByte(target.eqOnRaw)} (unchanged)'
                        : '${_hexByte(currentPreset.eqOnRaw)} -> ${_hexByte(target.eqOnRaw)}',
                    highlight: currentPreset.eqOnRaw != target.eqOnRaw,
                  ),
                  _DiffRow(
                    label: 'IR Payload',
                    value: irDiffers ? 'Differs (will restore 6,144 B)' : 'Matches backup',
                    highlight: irDiffers,
                  ),
                  _DiffRow(
                    label: '40 B EQ Block',
                    value: eqDiffers
                        ? 'Differs (Refresh 1 + 2)'
                        : 'Matches backup (Refresh 1 only)',
                    highlight: eqDiffers,
                  ),
                ],
              ),
              const SizedBox(height: 10),
              _DialogSection(
                title: 'OPERATION STEPS',
                children: <Widget>[
                  for (int i = 0; i < steps.length; i++)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2),
                      child: Text(
                        '${i + 1}. ${steps[i]}',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurface,
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          key: const ValueKey<String>('mvave_restore_cancel_button'),
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton.icon(
          key: const ValueKey<String>('mvave_restore_confirm_button'),
          onPressed: () => Navigator.of(context).pop(true),
          icon: const Icon(Icons.restore, size: 17),
          label: const Text('Restore & Verify'),
        ),
      ],
    );
  }
}

/// Dry-run confirmation dialog presented before persisting 9-band EQ changes
/// (`0x1C00..0x1C27` + optional `eq_on`) to a single M-Vave slot's flash.
class MvaveEqSaveConfirmDialog extends StatelessWidget {
  const MvaveEqSaveConfirmDialog({
    super.key,
    required this.wireSlot,
    required this.isAlreadyActive,
    required this.currentPreset,
    required this.nextEqBlock,
    required this.nextEqOnRaw,
    required this.backupReceipt,
  });

  final int wireSlot;
  final bool isAlreadyActive;
  final MvavePresetBlock currentPreset;
  final MvaveEqBlock nextEqBlock;
  final int nextEqOnRaw;
  final MvaveBackupReceipt backupReceipt;

  static String _hexByte(int value) =>
      '0x${(value & 0xFF).toRadixString(16).toUpperCase().padLeft(2, '0')}';

  static String _formatUtc(DateTime dt) {
    final u = dt.toUtc();
    return '${u.year.toString().padLeft(4, '0')}-'
        '${u.month.toString().padLeft(2, '0')}-'
        '${u.day.toString().padLeft(2, '0')} '
        '${u.hour.toString().padLeft(2, '0')}:'
        '${u.minute.toString().padLeft(2, '0')}:'
        '${u.second.toString().padLeft(2, '0')} UTC';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final slotLabel = formatDisplaySlot(wireSlot);
    final bandDiffs = diffMvaveEqBlocks(currentPreset.eq, nextEqBlock);
    final changedByteCount =
        countDifferingEqBytes(currentPreset.eq, nextEqBlock);
    final eqOnChanged = currentPreset.eqOnRaw != nextEqOnRaw;

    final steps = <String>[
      if (!isAlreadyActive) 'Activate Slot $slotLabel',
      'Write 40 B EQ block (0x1C00–0x1C27) & 24 B header (0x0000)',
      if (eqOnChanged)
        'Refresh(2) [EQ bands] + Refresh(1) [eq_on]'
      else
        'Refresh(2) [EQ bands]',
      'Save to flash (0xF0000000 + $wireSlot)',
      'Read-back verify (raw flash 0x70000000 window + name table)',
    ];

    return AlertDialog(
      key: const ValueKey<String>('mvave_eq_save_confirm_dialog'),
      backgroundColor: const Color(0xFF1A1E28),
      title: Row(
        children: <Widget>[
          Icon(Icons.equalizer, color: scheme.primary, size: 22),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'Save EQ to Slot $slotLabel',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              _DialogSection(
                title: 'TARGET & VERIFIED BACKUP',
                children: <Widget>[
                  _DiffRow(
                    label: 'Target Slot',
                    value: 'Slot $slotLabel (wire $wireSlot · "${currentPreset.name}")',
                  ),
                  _DiffRow(
                    label: 'Global eq_on (0x12)',
                    value: eqOnChanged
                        ? '${_hexByte(currentPreset.eqOnRaw)} -> ${_hexByte(nextEqOnRaw)}'
                        : '${_hexByte(nextEqOnRaw)} (unchanged)',
                    highlight: eqOnChanged,
                  ),
                  _DiffRow(
                    label: 'Changed EQ Bytes',
                    value: '$changedByteCount / 40 bytes in 0x1C00–0x1C27',
                    highlight: changedByteCount > 0,
                  ),
                  _DiffRow(
                    label: 'Backup Timestamp',
                    value: _formatUtc(backupReceipt.createdAt),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              _DialogSection(
                title: 'CHANGED BANDS (${bandDiffs.length})',
                children: bandDiffs.isEmpty
                    ? <Widget>[
                        Text(
                          'No per-band EQ parameter changes (global eq_on only).',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ]
                    : <Widget>[
                        for (final diff in bandDiffs)
                          _DiffRow(
                            label: diff.bandLabel,
                            value: diff.summary,
                            highlight: true,
                          ),
                      ],
              ),
              const SizedBox(height: 10),
              _DialogSection(
                title: 'PRESERVED BYTES (VERBATIM)',
                children: <Widget>[
                  _DiffRow(
                    label: 'Reserved 0x1C15',
                    value: '${_hexByte(currentPreset.eq.reservedByte)} (preserved)',
                  ),
                  _DiffRow(
                    label: 'cab_on (0x11)',
                    value: '${_hexByte(currentPreset.cabOnRaw)} (preserved)',
                  ),
                  _DiffRow(
                    label: 'volume (0x2B)',
                    value: '${currentPreset.volume} (${_hexByte(currentPreset.volume)})',
                  ),
                  const _DiffRow(
                    label: 'IR Payload',
                    value: '6,144 B at 0x002C–0x182B (untouched)',
                  ),
                  const _DiffRow(
                    label: 'Padding Regions',
                    value: '0x182C–0x1BFF & 0x1C28–0x1FFF (preserved)',
                  ),
                ],
              ),
              const SizedBox(height: 10),
              _DialogSection(
                title: 'OPERATION STEPS',
                children: <Widget>[
                  for (int i = 0; i < steps.length; i++)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2),
                      child: Text(
                        '${i + 1}. ${steps[i]}',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurface,
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          key: const ValueKey<String>('mvave_eq_save_cancel_button'),
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton.icon(
          key: const ValueKey<String>('mvave_eq_save_confirm_button'),
          onPressed: () => Navigator.of(context).pop(true),
          icon: const Icon(Icons.verified_outlined, size: 17),
          label: const Text('Save & Verify'),
        ),
      ],
    );
  }
}

class _DialogSection extends StatelessWidget {
  const _DialogSection({
    required this.title,
    required this.children,
  });

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: const Color(0xFF12151D),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: scheme.outlineVariant.withValues(alpha: 0.35),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            title,
            style: theme.textTheme.labelSmall?.copyWith(
              color: scheme.onSurfaceVariant,
              letterSpacing: 0.7,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 6),
          ...children,
        ],
      ),
    );
  }
}

class _DiffRow extends StatelessWidget {
  const _DiffRow({
    required this.label,
    required this.value,
    this.highlight = false,
    this.wrapValue = false,
  });

  final String label;
  final String value;
  final bool highlight;
  final bool wrapValue;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final valueStyle = theme.textTheme.bodySmall?.copyWith(
      fontWeight: FontWeight.w600,
      color: highlight ? scheme.primary : scheme.onSurface,
      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
    );

    if (wrapValue) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              label,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 1),
            Text(value, style: valueStyle),
          ],
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Expanded(
            flex: 4,
            child: Text(
              label,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            flex: 6,
            child: Text(
              value,
              textAlign: TextAlign.right,
              style: valueStyle,
            ),
          ),
        ],
      ),
    );
  }
}
