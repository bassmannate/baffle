import 'package:flutter/material.dart';

import '../services/device_connection_coordinator.dart';

/// Modal dialog displayed when two or more compatible hardware devices are
/// detected simultaneously (SonicIR + M-Vave, 2+ M-Vave MIDI endpoints, or
/// 2+ SonicIR candidate drives).
///
/// Pops with the selected [DetectedDeviceCandidate], or `null` when dismissed.
class DeviceConflictDialog extends StatelessWidget {
  const DeviceConflictDialog({
    super.key,
    required this.candidates,
    this.activeDeviceId,
  });

  final List<DetectedDeviceCandidate> candidates;
  final String? activeDeviceId;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return AlertDialog(
      key: const ValueKey<String>('device_conflict_dialog'),
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      icon: Icon(Icons.device_hub, color: scheme.primary, size: 30),
      title: const Text('Multiple Devices Detected'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480, maxHeight: 420),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(
                'Baffle found ${candidates.length} compatible devices. Choose '
                'which device to connect:',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 12),
              for (int i = 0; i < candidates.length; i++) ...<Widget>[
                if (i > 0) const SizedBox(height: 8),
                _CandidateCard(
                  candidate: candidates[i],
                  isActive: candidates[i].id == activeDeviceId,
                ),
              ],
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          key: const ValueKey<String>('conflict_decide_later_button'),
          onPressed: () => Navigator.of(context).pop(null),
          child: const Text('Decide Later'),
        ),
      ],
    );
  }
}

class _CandidateCard extends StatelessWidget {
  const _CandidateCard({
    required this.candidate,
    required this.isActive,
  });

  final DetectedDeviceCandidate candidate;
  final bool isActive;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isSonicIr = candidate.family == DetectedDeviceFamily.sonicIr;
    final accent = isSonicIr ? scheme.primary : scheme.secondary;
    final badgeText = isSonicIr ? 'SonicIR · USB Drive' : 'M-Vave · USB-MIDI';
    final iconData = isSonicIr ? Icons.usb : Icons.piano_outlined;

    return Container(
      key: ValueKey<String>('conflict_candidate_${candidate.id}'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFF141821),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: isActive
              ? const Color(0xFF4ADE80).withValues(alpha: 0.7)
              : scheme.outlineVariant.withValues(alpha: 0.45),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: accent.withValues(alpha: 0.45)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Icon(iconData, size: 12, color: accent),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text(
                        badgeText,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: accent,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (isActive)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFF4ADE80).withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    'Connected',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: const Color(0xFF4ADE80),
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            candidate.displayLabel,
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            candidate.endpoint,
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
              fontFamily: 'monospace',
            ),
          ),
          const SizedBox(height: 2),
          Text(
            candidate.detail,
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 10),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton(
              key: ValueKey<String>('conflict_connect_${candidate.id}'),
              onPressed: () => Navigator.of(context).pop(candidate),
              child: Text(isActive ? 'Keep Connected' : 'Connect'),
            ),
          ),
        ],
      ),
    );
  }
}

