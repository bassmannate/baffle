import 'package:flutter/material.dart';

import '../services/usb_drive_service.dart';
import 'sync_preview_dialog.dart';

/// User selection returned by [SonicIrRestorePickerDialog].
class SonicIrRestoreSelection {
  const SonicIrRestoreSelection({
    required this.backupSet,
    this.singleSlotNumber,
  });

  final SonicIrBackupSet backupSet;

  /// `null` restores the full backup set; `1..11` restores only that slot.
  final int? singleSlotNumber;
}

/// Lists discovered `_baffle_backup/` snapshots (newest first) and lets the
/// user choose between restoring the full backup set or a single `01`–`11` slot.
class SonicIrRestorePickerDialog extends StatefulWidget {
  const SonicIrRestorePickerDialog({
    super.key,
    required this.backups,
    required this.driveLabel,
  });

  final List<SonicIrBackupSet> backups;
  final String driveLabel;

  @override
  State<SonicIrRestorePickerDialog> createState() =>
      _SonicIrRestorePickerDialogState();
}

class _SonicIrRestorePickerDialogState
    extends State<SonicIrRestorePickerDialog> {
  int _selectedBackupIndex = 0;
  int? _selectedSingleSlot;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    if (widget.backups.isEmpty) {
      return AlertDialog(
        key: const ValueKey<String>('sonicir_restore_picker_dialog'),
        backgroundColor: const Color(0xFF171B24),
        icon: Icon(
          Icons.inventory_2_outlined,
          color: scheme.onSurfaceVariant,
          size: 32,
        ),
        title: const Text('No Backups Found'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Text(
            'No backup WAV files were found in _baffle_backup/ on '
            '"${widget.driveLabel}".\n\n'
            'Backups are created automatically whenever Baffle replaces, '
            'clears, or archives WAV files during Sync to Pedal.',
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
        actions: <Widget>[
          FilledButton(
            key: const ValueKey<String>('sonicir_restore_empty_close_button'),
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Close'),
          ),
        ],
      );
    }

    final selectedBackup =
        widget.backups[_selectedBackupIndex.clamp(0, widget.backups.length - 1)];
    final slotFiles = selectedBackup.slotFiles;

    return Dialog(
      key: const ValueKey<String>('sonicir_restore_picker_dialog'),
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
              Row(
                children: <Widget>[
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: scheme.primary.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Icon(
                      Icons.restore,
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
                          'Restore from _baffle_backup/',
                          style: theme.textTheme.titleLarge?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          'Select a backup snapshot (newest first) for ${widget.driveLabel}.',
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
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        'AVAILABLE BACKUPS (${widget.backups.length})',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                          letterSpacing: 0.7,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 6),
                      for (int i = 0; i < widget.backups.length; i++) ...<Widget>[
                        _BackupOptionTile(
                          key: ValueKey<String>('sonicir_backup_item_$i'),
                          backup: widget.backups[i],
                          isSelected: i == _selectedBackupIndex,
                          onTap: () {
                            setState(() {
                              _selectedBackupIndex = i;
                              _selectedSingleSlot = null;
                            });
                          },
                        ),
                        const SizedBox(height: 6),
                      ],
                      const SizedBox(height: 10),
                      Text(
                        'RESTORE SCOPE',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                          letterSpacing: 0.7,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: <Widget>[
                          ChoiceChip(
                            key: const ValueKey<String>(
                              'sonicir_restore_scope_full',
                            ),
                            label: Text(
                              'Full Backup Set (${selectedBackup.files.length} '
                              '${selectedBackup.files.length == 1 ? 'file' : 'files'})',
                            ),
                            selected: _selectedSingleSlot == null,
                            onSelected: (_) {
                              setState(() => _selectedSingleSlot = null);
                            },
                          ),
                          for (final slotFile in slotFiles)
                            ChoiceChip(
                              key: ValueKey<String>(
                                'sonicir_restore_slot_chip_${slotFile.slotNumber}',
                              ),
                              label: Text(
                                'Slot ${slotFile.formattedSlotNumber}: '
                                '${slotFile.originalFileName}',
                                overflow: TextOverflow.ellipsis,
                              ),
                              selected:
                                  _selectedSingleSlot == slotFile.slotNumber,
                              onSelected: (_) {
                                setState(
                                  () => _selectedSingleSlot =
                                      slotFile.slotNumber,
                                );
                              },
                            ),
                        ],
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
                    key: const ValueKey<String>('sonicir_restore_picker_cancel'),
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('Cancel'),
                  ),
                  const SizedBox(width: 10),
                  FilledButton.icon(
                    key: const ValueKey<String>('sonicir_restore_picker_next'),
                    onPressed: () => Navigator.of(context).pop(
                      SonicIrRestoreSelection(
                        backupSet: selectedBackup,
                        singleSlotNumber: _selectedSingleSlot,
                      ),
                    ),
                    icon: const Icon(Icons.fact_check_outlined, size: 18),
                    label: const Text('Preview Restore...'),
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

class _BackupOptionTile extends StatelessWidget {
  const _BackupOptionTile({
    super.key,
    required this.backup,
    required this.isSelected,
    required this.onTap,
  });

  final SonicIrBackupSet backup;
  final bool isSelected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Material(
      color: isSelected
          ? scheme.primary.withValues(alpha: 0.14)
          : const Color(0xFF12151D),
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: isSelected
                  ? scheme.primary.withValues(alpha: 0.75)
                  : scheme.outlineVariant.withValues(alpha: 0.35),
            ),
          ),
          child: Row(
            children: <Widget>[
              Icon(
                isSelected ? Icons.radio_button_checked : Icons.radio_button_off,
                size: 18,
                color: isSelected ? scheme.primary : scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      backup.displayLabel,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${backup.slotSummary} · ${backup.locationLabel}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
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
  }
}

/// Dry-run confirmation dialog presented before restoring SonicIR files from
/// `_baffle_backup/` byte-for-byte.
class SonicIrRestoreConfirmDialog extends StatelessWidget {
  const SonicIrRestoreConfirmDialog({
    super.key,
    required this.preview,
  });

  final SonicIrRestorePreview preview;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final targetDisplay =
        (preview.driveDisplayLabel != null &&
                preview.driveDisplayLabel!.isNotEmpty)
            ? '${preview.driveDisplayLabel} (${preview.drivePath})'
            : preview.drivePath;
    final scopeLabel = preview.isSingleSlot
        ? 'Single Slot ${preview.singleSlotNumber!.toString().padLeft(2, '0')}'
        : 'Full Backup Set (${preview.filesToRestore.length} '
            '${preview.filesToRestore.length == 1 ? 'file' : 'files'})';

    return Dialog(
      key: const ValueKey<String>('sonicir_restore_confirm_dialog'),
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
              Row(
                children: <Widget>[
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: const Color(0x2638BDF8),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Icon(
                      Icons.restore,
                      color: Color(0xFF38BDF8),
                      size: 22,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          'Confirm Restore from Backup',
                          style: theme.textTheme.titleLarge?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          'Copies backup WAV bytes verbatim without DSP or altering _baffle_backup/.',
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
                    _RestoreMetaRow(label: 'Target Path', value: targetDisplay),
                    _RestoreMetaRow(
                      label: 'Backup',
                      value:
                          '${preview.backupSet.displayLabel} (${preview.backupSet.locationLabel})',
                    ),
                    _RestoreMetaRow(label: 'Scope', value: scopeLabel),
                    const _RestoreMetaRow(
                      label: 'Copy Mode',
                      value:
                          'Byte-for-byte verbatim (no DSP, resampling, or normalization)',
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      _RestoreSectionHeader(
                        icon: Icons.upload_file_outlined,
                        color: const Color(0xFF38BDF8),
                        title:
                            'Files to Restore (${preview.filesToRestore.length})',
                      ),
                      const SizedBox(height: 6),
                      for (final file in preview.filesToRestore)
                        Container(
                          margin: const EdgeInsets.only(bottom: 5),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 7,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xFF1B1F29),
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: const Color(0xFF38BDF8)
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
                                  color:
                                      scheme.primary.withValues(alpha: 0.16),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(
                                  file.formattedSlotNumber ?? '—',
                                  style: theme.textTheme.labelMedium?.copyWith(
                                    color: scheme.primary,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  file.originalFileName,
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              Text(
                                SyncPreviewDialog.formatBytes(file.byteSize),
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                  fontFeatures: const <FontFeature>[
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      const SizedBox(height: 12),
                      _RestoreSectionHeader(
                        icon: Icons.warning_amber_rounded,
                        color: const Color(0xFFFBBF24),
                        title:
                            'Drive Files Overwritten / Removed (${preview.overwrittenOrRemovedRootFiles.length})',
                      ),
                      const SizedBox(height: 6),
                      if (preview.overwrittenOrRemovedRootFiles.isEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: Text(
                            'No existing root slot WAVs conflict with this restore.',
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
                            children: preview.overwrittenOrRemovedRootFiles
                                .map(
                                  (name) => Padding(
                                    padding:
                                        const EdgeInsets.symmetric(vertical: 2),
                                    child: Text(
                                      name,
                                      style:
                                          theme.textTheme.bodySmall?.copyWith(
                                        color: const Color(0xFFFDE68A),
                                      ),
                                    ),
                                  ),
                                )
                                .toList(),
                          ),
                        ),
                        const SizedBox(height: 12),
                      ],
                      _RestoreSectionHeader(
                        icon: Icons.cleaning_services_outlined,
                        color: preview.willDeleteIndexFiles
                            ? scheme.primary
                            : scheme.onSurfaceVariant,
                        title: 'Pedal Index Cache',
                      ),
                      const SizedBox(height: 6),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: preview.willDeleteIndexFiles
                              ? scheme.primary.withValues(alpha: 0.12)
                              : const Color(0xFF12151D),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: preview.willDeleteIndexFiles
                                ? scheme.primary.withValues(alpha: 0.4)
                                : scheme.outlineVariant.withValues(alpha: 0.35),
                          ),
                        ),
                        child: Text(
                          preview.willDeleteIndexFiles
                              ? 'Will remove ${preview.indexFilesToDelete.join(', ')} so ${preview.profile.name} rebuilds its index on reboot. _baffle_backup/ will remain untouched.'
                              : 'No FILELIST index file detected on drive (clean). _baffle_backup/ will remain untouched.',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: preview.willDeleteIndexFiles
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
                    key:
                        const ValueKey<String>('sonicir_restore_confirm_cancel'),
                    onPressed: () => Navigator.of(context).pop(false),
                    child: const Text('Cancel'),
                  ),
                  const SizedBox(width: 10),
                  FilledButton.icon(
                    key:
                        const ValueKey<String>('sonicir_restore_confirm_button'),
                    onPressed: () => Navigator.of(context).pop(true),
                    icon: const Icon(Icons.restore, size: 18),
                    label: const Text('Confirm Restore'),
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

class _RestoreMetaRow extends StatelessWidget {
  const _RestoreMetaRow({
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
            width: 96,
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

class _RestoreSectionHeader extends StatelessWidget {
  const _RestoreSectionHeader({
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
        Expanded(
          child: Text(
            title,
            style: Theme.of(context).textTheme.labelLarge?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
          ),
        ),
      ],
    );
  }
}

