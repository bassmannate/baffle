import 'package:flutter/material.dart';

import '../dsp/biquad_filter.dart';
import '../models/device_profile.dart';
import '../models/ir_slot.dart';
import '../services/rig_bank_service.dart';

/// Result returned when the user chooses to load a saved Rig Bank from
/// [RigBankDialog].
class RigBankLoadSelection {
  const RigBankLoadSelection({
    required this.loadedBank,
    this.syncImmediately = false,
  });

  final LoadedRigBank loadedBank;
  final bool syncImmediately;
}

/// Dialog for saving, loading, renaming, and deleting local 11-slot Rig Banks.
class RigBankDialog extends StatefulWidget {
  const RigBankDialog({
    super.key,
    required this.rigBankService,
    required this.currentSlots,
    required this.activeProfile,
    this.currentToneShaping = ToneShapingSettings.bypassed,
    this.activeDrivePath,
  });

  final RigBankService rigBankService;
  final List<IrSlot> currentSlots;
  final DeviceProfile activeProfile;
  final ToneShapingSettings currentToneShaping;
  final String? activeDrivePath;

  @override
  State<RigBankDialog> createState() => _RigBankDialogState();
}

class _RigBankDialogState extends State<RigBankDialog> {
  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _notesController = TextEditingController();

  List<RigBank> _banks = const <RigBank>[];
  bool _isLoading = true;
  bool _isMutating = false;
  String? _errorMessage;
  String? _statusMessage;

  bool get _hasConnectedDrive =>
      widget.activeDrivePath != null &&
      widget.activeDrivePath!.trim().isNotEmpty;

  int get _activeSlotCount =>
      widget.currentSlots.where((s) => s.isActive).length;

  @override
  void initState() {
    super.initState();
    _loadBankList();
  }

  @override
  void dispose() {
    _nameController.dispose();
    _notesController.dispose();
    super.dispose();
  }

  Future<void> _loadBankList() async {
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });
    try {
      final banks = await widget.rigBankService.listBanks();
      if (!mounted) return;
      setState(() {
        _banks = banks;
        _isLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isLoading = false;
        _errorMessage = 'Could not read saved Rig Banks: $e';
      });
    }
  }

  Future<void> _saveCurrentBank() async {
    final name = _nameController.text.trim();
    if (name.isEmpty) {
      setState(() {
        _errorMessage = 'Enter a name for the Rig Bank before saving.';
      });
      return;
    }

    setState(() {
      _isMutating = true;
      _errorMessage = null;
      _statusMessage = null;
    });

    try {
      final saved = await widget.rigBankService.saveBank(
        name: name,
        notes: _notesController.text.trim(),
        slots: widget.currentSlots,
        profile: widget.activeProfile,
        toneShaping: widget.currentToneShaping,
        activeDrivePath: widget.activeDrivePath,
      );
      final banks = await widget.rigBankService.listBanks();
      if (!mounted) return;
      _nameController.clear();
      _notesController.clear();
      setState(() {
        _banks = banks;
        _isMutating = false;
        _statusMessage =
            'Saved Rig Bank "${saved.name}" (${saved.occupiedSlotCount}/${widget.activeProfile.slotCount} slots).';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isMutating = false;
        _errorMessage = 'Failed to save Rig Bank: $e';
      });
    }
  }

  Future<void> _loadBank(RigBank bank, {bool syncImmediately = false}) async {
    setState(() {
      _isMutating = true;
      _errorMessage = null;
    });
    try {
      final loaded = await widget.rigBankService.loadBank(bank.id);
      if (!mounted) return;
      Navigator.of(context).pop(
        RigBankLoadSelection(
          loadedBank: loaded,
          syncImmediately: syncImmediately,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isMutating = false;
        _errorMessage = 'Failed to load Rig Bank "${bank.name}": $e';
      });
    }
  }

  Future<void> _renameBank(RigBank bank) async {
    final updated = await showDialog<_RenameBankResult>(
      context: context,
      builder: (dialogContext) => _RenameBankDialog(bank: bank),
    );
    if (!mounted || updated == null) {
      return;
    }

    setState(() {
      _isMutating = true;
      _errorMessage = null;
      _statusMessage = null;
    });

    try {
      final renamed = await widget.rigBankService.renameBank(
        bank.id,
        updated.name,
        notes: updated.notes,
      );
      final banks = await widget.rigBankService.listBanks();
      if (!mounted) return;
      setState(() {
        _banks = banks;
        _isMutating = false;
        _statusMessage = 'Renamed Rig Bank to "${renamed.name}".';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isMutating = false;
        _errorMessage = 'Failed to rename Rig Bank: $e';
      });
    }
  }

  Future<void> _deleteBank(RigBank bank) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete Rig Bank?'),
        content: Text(
          'Permanently delete "${bank.name}" and its ${bank.occupiedSlotCount} stored WAV file(s)?',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const ValueKey<String>('confirm_delete_bank_button'),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(dialogContext).colorScheme.error,
              foregroundColor: Theme.of(dialogContext).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );

    if (!mounted || confirmed != true) {
      return;
    }

    setState(() {
      _isMutating = true;
      _errorMessage = null;
      _statusMessage = null;
    });

    try {
      await widget.rigBankService.deleteBank(bank.id);
      final banks = await widget.rigBankService.listBanks();
      if (!mounted) return;
      setState(() {
        _banks = banks;
        _isMutating = false;
        _statusMessage = 'Deleted Rig Bank "${bank.name}".';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isMutating = false;
        _errorMessage = 'Failed to delete Rig Bank: $e';
      });
    }
  }

  static String _formatTimestamp(DateTime dt) {
    final local = dt.toLocal();
    return '${local.year.toString().padLeft(4, '0')}-'
        '${local.month.toString().padLeft(2, '0')}-'
        '${local.day.toString().padLeft(2, '0')} '
        '${local.hour.toString().padLeft(2, '0')}:'
        '${local.minute.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return Dialog(
      key: const ValueKey<String>('rig_bank_dialog'),
      backgroundColor: const Color(0xFF171B24),
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720, maxHeight: 680),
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
                      Icons.library_music_outlined,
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
                          'Rig Banks & Local IR Presets',
                          style: theme.textTheme.titleLarge?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          'Save portable 11-slot arrangements with copied WAV files.',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: 'Close',
                    onPressed:
                        _isMutating ? null : () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const SizedBox(height: 14),

              // Save Current Arrangement Card
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(14),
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
                    Row(
                      children: <Widget>[
                        Text(
                          'Save Current Arrangement',
                          style: theme.textTheme.labelLarge?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const Spacer(),
                        Text(
                          '$_activeSlotCount / ${widget.activeProfile.slotCount} active slots',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: scheme.primary,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Expanded(
                          flex: 2,
                          child: TextField(
                            key: const ValueKey<String>('rig_bank_name_field'),
                            controller: _nameController,
                            enabled: !_isMutating,
                            style: theme.textTheme.bodySmall,
                            decoration: const InputDecoration(
                              isDense: true,
                              labelText: 'Rig Bank Name',
                              hintText: 'e.g., Live Metal 4x12',
                              border: OutlineInputBorder(),
                            ),
                            onSubmitted: (_) => _saveCurrentBank(),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          flex: 2,
                          child: TextField(
                            key: const ValueKey<String>('rig_bank_notes_field'),
                            controller: _notesController,
                            enabled: !_isMutating,
                            style: theme.textTheme.bodySmall,
                            decoration: const InputDecoration(
                              isDense: true,
                              labelText: 'Notes (optional)',
                              hintText: 'Amp/tuning notes...',
                              border: OutlineInputBorder(),
                            ),
                            onSubmitted: (_) => _saveCurrentBank(),
                          ),
                        ),
                        const SizedBox(width: 10),
                        FilledButton.icon(
                          key: const ValueKey<String>('save_rig_bank_button'),
                          onPressed: _isMutating ? null : _saveCurrentBank,
                          icon: const Icon(Icons.save_outlined, size: 17),
                          label: const Text('Save Bank'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),

              if (_errorMessage != null) ...<Widget>[
                const SizedBox(height: 10),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.error.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: scheme.error.withValues(alpha: 0.5),
                    ),
                  ),
                  child: Text(
                    _errorMessage!,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.error,
                    ),
                  ),
                ),
              ],

              if (_statusMessage != null) ...<Widget>[
                const SizedBox(height: 10),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0x1F22C55E),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: const Color(0x6622C55E)),
                  ),
                  child: Text(
                    _statusMessage!,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: const Color(0xFFBBF7D0),
                    ),
                  ),
                ),
              ],

              const SizedBox(height: 14),
              Row(
                children: <Widget>[
                  Text(
                    'Saved Rig Banks (${_banks.length})',
                    style: theme.textTheme.labelLarge?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const Spacer(),
                  if (_isMutating)
                    const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                ],
              ),
              const SizedBox(height: 8),

              // Saved banks list
              Flexible(
                child: _isLoading
                    ? const Center(
                        child: Padding(
                          padding: EdgeInsets.all(24),
                          child: CircularProgressIndicator(),
                        ),
                      )
                    : _banks.isEmpty
                        ? Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(28),
                            decoration: BoxDecoration(
                              color: const Color(0xFF12151D),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: scheme.outlineVariant
                                    .withValues(alpha: 0.3),
                              ),
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: <Widget>[
                                Icon(
                                  Icons.folder_special_outlined,
                                  size: 32,
                                  color: scheme.onSurfaceVariant,
                                ),
                                const SizedBox(height: 8),
                                Text(
                                  'No Rig Banks saved yet.',
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  'Name your current 11-slot setup above and click Save Bank.',
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: scheme.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          )
                        : ListView.separated(
                            shrinkWrap: true,
                            itemCount: _banks.length,
                            separatorBuilder: (_, __) =>
                                const SizedBox(height: 8),
                            itemBuilder: (context, index) {
                              final bank = _banks[index];
                              return Container(
                                key: ValueKey<String>('bank_tile_${bank.id}'),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 14,
                                  vertical: 10,
                                ),
                                decoration: BoxDecoration(
                                  color: const Color(0xFF1B1F29),
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(
                                    color: scheme.outlineVariant
                                        .withValues(alpha: 0.35),
                                  ),
                                ),
                                child: Row(
                                  children: <Widget>[
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: <Widget>[
                                          Wrap(
                                            spacing: 8,
                                            runSpacing: 4,
                                            crossAxisAlignment:
                                                WrapCrossAlignment.center,
                                            children: <Widget>[
                                              Text(
                                                bank.name,
                                                style: theme
                                                    .textTheme.bodyLarge
                                                    ?.copyWith(
                                                  fontWeight: FontWeight.w700,
                                                ),
                                              ),
                                              Container(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                  horizontal: 8,
                                                  vertical: 2,
                                                ),
                                                decoration: BoxDecoration(
                                                  color: scheme.primary
                                                      .withValues(alpha: 0.16),
                                                  borderRadius:
                                                      BorderRadius.circular(
                                                    999,
                                                  ),
                                                ),
                                                child: Text(
                                                  '${bank.occupiedSlotCount}/${bank.totalSlotCount} slots',
                                                  style: theme
                                                      .textTheme.labelSmall
                                                      ?.copyWith(
                                                    color: scheme.primary,
                                                    fontWeight: FontWeight.w700,
                                                  ),
                                                ),
                                              ),
                                              if (!bank.toneShaping.isBypassed)
                                                Container(
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                    horizontal: 8,
                                                    vertical: 2,
                                                  ),
                                                  decoration: BoxDecoration(
                                                    color: scheme.secondary
                                                        .withValues(
                                                      alpha: 0.16,
                                                    ),
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                      999,
                                                    ),
                                                  ),
                                                  child: Text(
                                                    'EQ/Filter',
                                                    style: theme
                                                        .textTheme.labelSmall
                                                        ?.copyWith(
                                                      color: scheme.secondary,
                                                      fontWeight:
                                                          FontWeight.w700,
                                                    ),
                                                  ),
                                                ),
                                            ],
                                          ),
                                          if (bank.notes.isNotEmpty) ...<Widget>[
                                            const SizedBox(height: 3),
                                            Text(
                                              bank.notes,
                                              maxLines: 2,
                                              overflow: TextOverflow.ellipsis,
                                              style: theme.textTheme.bodySmall
                                                  ?.copyWith(
                                                color: scheme.onSurface,
                                              ),
                                            ),
                                          ],
                                          const SizedBox(height: 3),
                                          Text(
                                            'Updated ${_formatTimestamp(bank.updatedAt)} · id: ${bank.id}',
                                            style: theme.textTheme.labelSmall
                                                ?.copyWith(
                                              color: scheme.onSurfaceVariant,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Wrap(
                                      spacing: 6,
                                      runSpacing: 6,
                                      crossAxisAlignment:
                                          WrapCrossAlignment.center,
                                      children: <Widget>[
                                        OutlinedButton(
                                          key: ValueKey<String>(
                                            'load_bank_${bank.id}',
                                          ),
                                          onPressed: _isMutating
                                              ? null
                                              : () => _loadBank(bank),
                                          child: const Text('Load'),
                                        ),
                                        if (_hasConnectedDrive)
                                          FilledButton.tonal(
                                            key: ValueKey<String>(
                                              'load_sync_bank_${bank.id}',
                                            ),
                                            onPressed: _isMutating
                                                ? null
                                                : () => _loadBank(
                                                      bank,
                                                      syncImmediately: true,
                                                    ),
                                            child: const Text('Load & Sync'),
                                          ),
                                        IconButton(
                                          key: ValueKey<String>(
                                            'rename_bank_${bank.id}',
                                          ),
                                          tooltip: 'Rename Rig Bank',
                                          onPressed: _isMutating
                                              ? null
                                              : () => _renameBank(bank),
                                          icon: const Icon(
                                            Icons.edit_outlined,
                                            size: 19,
                                          ),
                                        ),
                                        IconButton(
                                          key: ValueKey<String>(
                                            'delete_bank_${bank.id}',
                                          ),
                                          tooltip: 'Delete Rig Bank',
                                          onPressed: _isMutating
                                              ? null
                                              : () => _deleteBank(bank),
                                          icon: Icon(
                                            Icons.delete_outline,
                                            size: 19,
                                            color: scheme.error,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              );
                            },
                          ),
              ),
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed:
                      _isMutating ? null : () => Navigator.of(context).pop(),
                  child: const Text('Close'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RenameBankResult {
  const _RenameBankResult({required this.name, required this.notes});

  final String name;
  final String notes;
}

class _RenameBankDialog extends StatefulWidget {
  const _RenameBankDialog({required this.bank});

  final RigBank bank;

  @override
  State<_RenameBankDialog> createState() => _RenameBankDialogState();
}

class _RenameBankDialogState extends State<_RenameBankDialog> {
  late final TextEditingController _nameController;
  late final TextEditingController _notesController;

  @override
  void initState() {
    super.initState();
    _nameController = TextEditingController(text: widget.bank.name);
    _notesController = TextEditingController(text: widget.bank.notes);
  }

  @override
  void dispose() {
    _nameController.dispose();
    _notesController.dispose();
    super.dispose();
  }

  void _submit() {
    final trimmed = _nameController.text.trim();
    if (trimmed.isEmpty) {
      return;
    }
    Navigator.of(context).pop(
      _RenameBankResult(
        name: trimmed,
        notes: _notesController.text.trim(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Rename Rig Bank'),
      content: SizedBox(
        width: 380,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            TextField(
              key: const ValueKey<String>('rename_bank_name_field'),
              controller: _nameController,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: 'Rig Bank Name',
                border: OutlineInputBorder(),
              ),
              onSubmitted: (_) => _submit(),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey<String>('rename_bank_notes_field'),
              controller: _notesController,
              decoration: const InputDecoration(
                labelText: 'Notes',
                border: OutlineInputBorder(),
              ),
              onSubmitted: (_) => _submit(),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: const ValueKey<String>('rename_bank_save_button'),
          onPressed: _submit,
          child: const Text('Save'),
        ),
      ],
    );
  }
}

