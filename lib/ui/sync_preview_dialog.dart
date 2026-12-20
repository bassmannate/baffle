import 'package:flutter/material.dart';

import '../services/usb_drive_service.dart';

/// Pre-sync confirmation dialog summarizing every write, rename, slot clear,
/// `_baffle_backup/` archive, and index-file removal (`FILELIST`) before
/// mutating a desktop USB drive or Android SAF volume.
///
/// Returns `true` if the user confirms sync, or `false`/`null` on cancel.
class SyncPreviewDialog extends StatelessWidget {
  const SyncPreviewDialog({
    super.key,
    required this.plan,
  });

  final SyncPreviewPlan plan;

  static String formatBytes(int bytes) {
    final digits = bytes.toString();
    final buffer = StringBuffer();
    for (int i = 0; i < digits.length; i++) {
      if (i > 0 && (digits.length - i) % 3 == 0) {
        buffer.write(',');
      }
      buffer.write(digits[i]);
    }
    return '${buffer.toString()} B';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final profile = plan.profile;
    final targetDisplay =
        (plan.driveDisplayLabel != null && plan.driveDisplayLabel!.isNotEmpty)
            ? '${plan.driveDisplayLabel} (${plan.drivePath})'
            : plan.drivePath;

    return Dialog(
      key: const ValueKey<String>('sync_preview_dialog'),
      backgroundColor: const Color(0xFF171B24),
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 580, maxHeight: 640),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              // Header
              Row(
                children: <Widget>[
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: scheme.primary.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Icon(
                      Icons.fact_check_outlined,
                      color: scheme.primary,
                      size: 22,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          'Confirm Sync to Pedal',
                          style: theme.textTheme.titleLarge?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          'Review planned drive changes before writing files.',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),

              // Target & Profile metadata card
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: const Color(0xFF12151D),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: scheme.outlineVariant.withValues(alpha: 0.35),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    _MetaRow(
                      label: 'Target Path',
                      value: targetDisplay,
                    ),
                    _MetaRow(
                      label: 'Device Profile',
                      value:
                          '${profile.name} (${profile.sampleRate} Hz / ${profile.bitDepth}-bit Mono / ${profile.sampleLength} samples · ${formatBytes(profile.expectedWavByteSize)})',
                    ),
                    if (!plan.toneShaping.isBypassed && plan.convertCount > 0)
                      _MetaRow(
                        label: 'Tone Shaping',
                        value: plan.toneShaping.describeActiveSummary(),
                      ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: <Widget>[
                        _CountChip(
                          label: '${plan.slotsToWrite.length} to write',
                          color: const Color(0xFF38BDF8),
                        ),
                        _CountChip(
                          label: '${plan.slotsToClear.length} to clear',
                          color: plan.slotsToClear.isNotEmpty
                              ? const Color(0xFFF87171)
                              : scheme.onSurfaceVariant,
                        ),
                        _CountChip(
                          label: '${plan.filesToBackup.length} to backup',
                          color: plan.filesToBackup.isNotEmpty
                              ? const Color(0xFFFBBF24)
                              : scheme.onSurfaceVariant,
                        ),
                        if (plan.unchangedSlotCount > 0)
                          _CountChip(
                            label: '${plan.unchangedSlotCount} unchanged',
                            color: const Color(0xFF4ADE80),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),

              // Scrollable detail sections
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      // Slots to write / rename
                      if (plan.slotsToWrite.isNotEmpty) ...<Widget>[
                        _SectionHeader(
                          icon: Icons.upload_file_outlined,
                          color: const Color(0xFF38BDF8),
                          title:
                              'Slots to Write (${plan.slotsToWrite.length})',
                        ),
                        const SizedBox(height: 6),
                        ...plan.slotsToWrite.map(
                          (item) => _WriteItemTile(item: item),
                        ),
                        const SizedBox(height: 12),
                      ],

                      // Slots to clear / remove
                      if (plan.slotsToClear.isNotEmpty) ...<Widget>[
                        _SectionHeader(
                          icon: Icons.delete_sweep_outlined,
                          color: const Color(0xFFF87171),
                          title:
                              'Slots to Remove / Clear (${plan.slotsToClear.length})',
                        ),
                        const SizedBox(height: 6),
                        ...plan.slotsToClear.map(
                          (item) => _ClearItemTile(item: item),
                        ),
                        const SizedBox(height: 12),
                      ],

                      // Files archived to _baffle_backup/
                      _SectionHeader(
                        icon: Icons.inventory_2_outlined,
                        color: const Color(0xFFFBBF24),
                        title:
                            'Archive to _baffle_backup/ (${plan.filesToBackup.length})',
                      ),
                      const SizedBox(height: 6),
                      if (plan.filesToBackup.isEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: Text(
                            'No existing or unprefixed root WAVs need archiving.',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        )
                      else ...<Widget>[
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: const Color(0x1AF59E0B),
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: const Color(0x55F59E0B),
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: plan.filesToBackup
                                .map(
                                  (name) => Padding(
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 2,
                                    ),
                                    child: Row(
                                      children: <Widget>[
                                        const Icon(
                                          Icons.archive_outlined,
                                          size: 14,
                                          color: Color(0xFFFBBF24),
                                        ),
                                        const SizedBox(width: 8),
                                        Expanded(
                                          child: Text(
                                            name,
                                            style: theme.textTheme.bodySmall
                                                ?.copyWith(
                                              color: const Color(0xFFFDE68A),
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                )
                                .toList(),
                          ),
                        ),
                        const SizedBox(height: 12),
                      ],

                      // Index cache file removal notice
                      _SectionHeader(
                        icon: Icons.cleaning_services_outlined,
                        color: plan.willDeleteIndexFiles
                            ? scheme.primary
                            : scheme.onSurfaceVariant,
                        title: 'Pedal Index Cache',
                      ),
                      const SizedBox(height: 6),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: plan.willDeleteIndexFiles
                              ? scheme.primary.withValues(alpha: 0.12)
                              : const Color(0xFF12151D),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: plan.willDeleteIndexFiles
                                ? scheme.primary.withValues(alpha: 0.4)
                                : scheme.outlineVariant.withValues(alpha: 0.35),
                          ),
                        ),
                        child: Text(
                          plan.willDeleteIndexFiles
                              ? 'Will delete ${plan.indexFilesToDelete.join(', ')} so ${profile.name} rebuilds its slot index on reboot.'
                              : profile.indexFilesToDelete.isNotEmpty
                                  ? 'No ${profile.indexFilesToDelete.join('/')} index file detected on drive (clean).'
                                  : 'No index cache cleanup required for ${profile.name}.',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: plan.willDeleteIndexFiles
                                ? scheme.onSurface
                                : scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),

              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: <Widget>[
                  TextButton(
                    key: const ValueKey<String>('sync_preview_cancel_button'),
                    onPressed: () => Navigator.of(context).pop(false),
                    child: const Text('Cancel'),
                  ),
                  const SizedBox(width: 10),
                  FilledButton.icon(
                    key: const ValueKey<String>('sync_preview_confirm_button'),
                    onPressed: () => Navigator.of(context).pop(true),
                    icon: const Icon(Icons.sync, size: 18),
                    label: const Text('Confirm Sync'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MetaRow extends StatelessWidget {
  const _MetaRow({
    required this.label,
    required this.value,
  });

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: 104,
            child: Text(
              label,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: theme.textTheme.bodySmall?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _CountChip extends StatelessWidget {
  const _CountChip({
    required this.label,
    required this.color,
  });

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.45)),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: color,
              fontWeight: FontWeight.w700,
            ),
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({
    required this.icon,
    required this.color,
    required this.title,
  });

  final IconData icon;
  final Color color;
  final String title;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: <Widget>[
        Icon(icon, size: 16, color: color),
        const SizedBox(width: 6),
        Text(
          title,
          style: Theme.of(context).textTheme.labelLarge?.copyWith(
                fontWeight: FontWeight.w700,
              ),
        ),
      ],
    );
  }
}

class _WriteItemTile extends StatelessWidget {
  const _WriteItemTile({required this.item});

  final SyncPreviewSlotWrite item;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isConvert = item.kind == SyncWriteKind.convertAndWrite;
    final detail = isConvert
        ? 'Convert & Write · ${SyncPreviewDialog.formatBytes(item.targetByteSize)} · ${item.sampleLength} samples'
            '${item.sourceFileName != null ? ' (from ${item.sourceFileName})' : ''}'
        : 'Rename / Reorder · ${SyncPreviewDialog.formatBytes(item.targetByteSize)} · ${item.sampleLength} samples'
            '${item.previousFileName != null ? ' (was ${item.previousFileName})' : ''}';

    return Container(
      margin: const EdgeInsets.only(bottom: 5),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: const Color(0xFF1B1F29),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: (isConvert
                  ? const Color(0xFF38BDF8)
                  : const Color(0xFFF59E0B))
              .withValues(alpha: 0.35),
        ),
      ),
      child: Row(
        children: <Widget>[
          Container(
            width: 32,
            height: 24,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: scheme.primary.withValues(alpha: 0.16),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Text(
              item.formattedSlotNumber,
              style: theme.textTheme.labelMedium?.copyWith(
                color: scheme.primary,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  item.targetFileName,
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  detail,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ClearItemTile extends StatelessWidget {
  const _ClearItemTile({required this.item});

  final SyncPreviewSlotClear item;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final reason = item.isCorrupt
        ? 'Corrupt WAV — archived to _baffle_backup/'
        : item.willArchiveToBackup
            ? 'Slot cleared — archived to _baffle_backup/'
            : 'Vacated (moved to another slot)';

    return Container(
      margin: const EdgeInsets.only(bottom: 5),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: scheme.errorContainer.withValues(alpha: 0.18),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: scheme.error.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: <Widget>[
          Container(
            width: 32,
            height: 24,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: scheme.error.withValues(alpha: 0.18),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Text(
              item.formattedSlotNumber,
              style: theme.textTheme.labelMedium?.copyWith(
                color: scheme.error,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  item.existingFileName,
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  reason,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

