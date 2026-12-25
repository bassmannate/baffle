import 'package:flutter/material.dart';

import '../../models/device_profile.dart';
import '../../models/ir_slot.dart';

/// Studio row widget representing a single dial slot (`01`..`11`) inside the
/// reorderable SonicIR slot list.
class SlotTile extends StatelessWidget {
  const SlotTile({
    super.key,
    required this.index,
    required this.slot,
    required this.profile,
    required this.isBusy,
    required this.onAssignWav,
    required this.onRename,
    required this.onClear,
    this.isSelected = false,
    this.onSelect,
  });

  final int index;
  final IrSlot slot;
  final DeviceProfile profile;
  final bool isBusy;
  final VoidCallback onAssignWav;
  final VoidCallback onRename;
  final VoidCallback onClear;
  final bool isSelected;
  final VoidCallback? onSelect;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final statusStyle = _statusBadgeStyle(slot, scheme);
    final targetFile = slot.targetFileName(profile);

    final String subtitleText;
    if (slot.status == SlotStatus.corrupt) {
      subtitleText =
          '${slot.existingDriveFileName ?? ''} · ${slot.errorMessage ?? 'Corrupt WAV'}';
    } else if (slot.status == SlotStatus.pendingConvert) {
      final srcName = slot.sourceFilePath != null
          ? IrSlot.extractBaseName(slot.sourceFilePath!)
          : '';
      subtitleText = 'Target: $targetFile  ←  $srcName';
    } else if (slot.status == SlotStatus.renamed) {
      subtitleText =
          'Target: $targetFile  (was ${slot.existingDriveFileName ?? ''})';
    } else if (slot.status == SlotStatus.onPedal) {
      final sizeKb = slot.existingFileSizeBytes != null
          ? ' · ${slot.existingFileSizeBytes} B'
          : '';
      subtitleText = 'Drive file: ${slot.existingDriveFileName ?? targetFile}$sizeKb';
    } else {
      subtitleText = 'Drop or assign a WAV file for dial position ${slot.formattedSlotNumber}';
    }

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 3),
      decoration: BoxDecoration(
        color: slot.status == SlotStatus.corrupt
            ? scheme.errorContainer.withValues(alpha: 0.22)
            : isSelected
                ? const Color(0xFF212736)
                : slot.isEmpty
                    ? const Color(0xFF151820)
                    : const Color(0xFF1B1F29),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          width: isSelected ? 1.4 : 1.0,
          color: slot.status == SlotStatus.corrupt
              ? scheme.error.withValues(alpha: isSelected ? 0.85 : 0.5)
              : isSelected
                  ? scheme.secondary.withValues(alpha: 0.72)
                  : slot.status == SlotStatus.pendingConvert
                      ? scheme.primary.withValues(alpha: 0.45)
                      : scheme.outlineVariant.withValues(alpha: 0.3),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
          children: <Widget>[
            // Selectable slot badge + IR name + subtitle (tap to inspect
            // waveform; double-tap or edit icon to rename active slot)
            Expanded(
              child: InkWell(
                onTap: onSelect,
                onDoubleTap: (!isBusy && slot.isActive) ? onRename : null,
                borderRadius: BorderRadius.circular(8),
                child: Row(
                  children: <Widget>[
                    // Two-digit slot badge (01–11)
                    Container(
                      width: 40,
                      height: 34,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: slot.isActive
                            ? scheme.primary.withValues(alpha: 0.18)
                            : const Color(0xFF232834),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: isSelected
                              ? scheme.secondary.withValues(alpha: 0.7)
                              : slot.isActive
                                  ? scheme.primary.withValues(alpha: 0.5)
                                  : scheme.outlineVariant.withValues(alpha: 0.35),
                        ),
                      ),
                      child: Text(
                        slot.formattedSlotNumber,
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: slot.isActive
                              ? scheme.primary
                              : scheme.onSurfaceVariant,
                          fontFeatures: const <FontFeature>[
                            FontFeature.tabularFigures(),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),

                    // Clean IR name + subtitle
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Text(
                              slot.isEmpty
                                  ? 'Empty Slot ${slot.formattedSlotNumber}'
                                  : slot.displayName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodyLarge?.copyWith(
                                fontWeight: slot.isEmpty
                                    ? FontWeight.w400
                                    : FontWeight.w600,
                                color: slot.isEmpty
                                    ? scheme.onSurfaceVariant
                                        .withValues(alpha: 0.7)
                                    : scheme.onSurface,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              subtitleText,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: slot.status == SlotStatus.corrupt
                                    ? scheme.error
                                    : scheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 10),

            // Status pill
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: statusStyle.backgroundColor,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: statusStyle.borderColor),
              ),
              child: Text(
                statusStyle.label,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: statusStyle.foregroundColor,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const SizedBox(width: 8),

            // Assign / Replace WAV
            IconButton(
              key: ValueKey<String>('assign_slot_${slot.slotNumber}'),
              tooltip: slot.isEmpty ? 'Assign WAV file' : 'Replace WAV file',
              visualDensity: VisualDensity.compact,
              style: IconButton.styleFrom(
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
              padding: const EdgeInsets.all(6),
              onPressed: isBusy ? null : onAssignWav,
              icon: const Icon(Icons.audio_file_outlined, size: 19),
            ),

            // Rename IR
            IconButton(
              key: ValueKey<String>('rename_slot_${slot.slotNumber}'),
              tooltip: 'Rename IR',
              visualDensity: VisualDensity.compact,
              style: IconButton.styleFrom(
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
              padding: const EdgeInsets.all(6),
              onPressed: (!isBusy && slot.isActive) ? onRename : null,
              icon: const Icon(Icons.edit_outlined, size: 19),
            ),

            // Clear slot
            IconButton(
              key: ValueKey<String>('clear_slot_${slot.slotNumber}'),
              tooltip: 'Clear slot',
              visualDensity: VisualDensity.compact,
              style: IconButton.styleFrom(
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
              padding: const EdgeInsets.all(6),
              onPressed: (!isBusy && !slot.isEmpty) ? onClear : null,
              icon: const Icon(Icons.close, size: 19),
            ),

            // Drag handle for ReorderableListView
            ReorderableDragStartListener(
              index: index,
              enabled: !isBusy,
              child: Padding(
                key: ValueKey<String>('drag_handle_${slot.slotNumber}'),
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                child: Icon(
                  Icons.drag_handle,
                  color: isBusy
                      ? scheme.onSurfaceVariant.withValues(alpha: 0.3)
                      : scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  static _StatusPillStyle _statusBadgeStyle(IrSlot slot, ColorScheme scheme) {
    switch (slot.status) {
      case SlotStatus.onPedal:
        return const _StatusPillStyle(
          label: 'On Pedal',
          backgroundColor: Color(0x2622C55E),
          borderColor: Color(0x6622C55E),
          foregroundColor: Color(0xFF6EE7B7),
        );
      case SlotStatus.pendingConvert:
        return const _StatusPillStyle(
          label: 'Ready',
          backgroundColor: Color(0x2638BDF8),
          borderColor: Color(0x6638BDF8),
          foregroundColor: Color(0xFF7DD3FC),
        );
      case SlotStatus.renamed:
        return const _StatusPillStyle(
          label: 'Renamed',
          backgroundColor: Color(0x26F59E0B),
          borderColor: Color(0x66F59E0B),
          foregroundColor: Color(0xFFFCD34D),
        );
      case SlotStatus.corrupt:
        final isZeroByte = slot.existingFileSizeBytes == 0;
        return _StatusPillStyle(
          label: isZeroByte ? 'Corrupt 0B' : 'Corrupt',
          backgroundColor: scheme.error.withValues(alpha: 0.18),
          borderColor: scheme.error.withValues(alpha: 0.6),
          foregroundColor: scheme.error,
        );
      case SlotStatus.empty:
        return _StatusPillStyle(
          label: 'Empty',
          backgroundColor: const Color(0xFF222733),
          borderColor: scheme.outlineVariant.withValues(alpha: 0.4),
          foregroundColor: scheme.onSurfaceVariant,
        );
    }
  }
}

class _StatusPillStyle {
  const _StatusPillStyle({
    required this.label,
    required this.backgroundColor,
    required this.borderColor,
    required this.foregroundColor,
  });

  final String label;
  final Color backgroundColor;
  final Color borderColor;
  final Color foregroundColor;
}

