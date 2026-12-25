import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../dsp/waveform_preview.dart';
import '../midi/method_channel_mvave_transport.dart';
import '../midi/midi_transport.dart';
import '../midi/mvave_client.dart';
import '../midi/mvave_preset_codec.dart';
import '../midi/mvave_protocol.dart';
import '../models/ir_slot.dart';
import '../services/diagnostic_logger.dart';
import '../services/mvave_backup_service.dart';
import '../services/platform_paths.dart';
import 'widgets/ir_waveform_preview.dart';

/// Factory producing a [MvaveMidiTransport] instance (overridable in tests).
typedef MvaveTransportFactory = MvaveMidiTransport Function();

/// Factory producing a [MvaveIrBoxClient] instance (overridable in tests).
typedef MvaveClientFactory = MvaveIrBoxClient Function({
  required MvaveMidiTransport transport,
  required MvaveBackupService backupService,
  required DiagnosticLogger logger,
  required int readChunkSize,
});

/// M-Vave IR Box manager workspace exposed in **read, inspect, slot-switch,
/// and 32-slot backup mode** (Milestone 5C-2A safety gate).
///
/// Intentionally does NOT expose or call `stageIrInWorkingCopy`, `refresh`,
/// `saveActiveSlot`, or `uploadIrAndSave`; flash-mutating upload/save controls
/// remain locked until Milestone 5C-2B after verified hardware backup testing.
class MvaveManagerView extends StatefulWidget {
  const MvaveManagerView({
    super.key,
    this.transportFactory,
    this.clientFactory,
    this.backupService,
    this.backupBaseDirectoryOverride,
    this.logger,
    this.midiSupportedOverride,
  });

  final MvaveTransportFactory? transportFactory;
  final MvaveClientFactory? clientFactory;
  final MvaveBackupService? backupService;
  final Directory? backupBaseDirectoryOverride;
  final DiagnosticLogger? logger;
  final bool? midiSupportedOverride;

  @override
  State<MvaveManagerView> createState() => _MvaveManagerViewState();
}

class _MvaveManagerViewState extends State<MvaveManagerView> {
  late final DiagnosticLogger _logger;
  late final MvaveBackupService _backupService;
  late final MvaveMidiTransport _transport;
  late final MvaveIrBoxClient _client;
  StreamSubscription<String>? _disconnectSub;

  bool _isSupported = true;
  bool _isRefreshingPorts = false;
  bool _isConnecting = false;
  bool _isConnected = false;
  bool _isSwitchingSlot = false;
  bool _isInspectingSlot = false;
  bool _isBackingUp = false;
  bool _cancelBackupRequested = false;

  List<MidiPortInfo> _ports = const <MidiPortInfo>[];
  MidiPortInfo? _selectedPort;

  MvaveDeviceInfo? _deviceInfo;
  int _activeSlotIndex = 0;
  int _inspectedSlotIndex = 0;
  List<String?> _slotNames = List<String?>.filled(
    MvavePresetLayout.slotCount,
    null,
  );
  MvavePresetBlock? _inspectedPreset;
  WaveformPreviewData? _inspectedWaveform;
  String? _inspectError;
  int _inspectToken = 0;

  int _backupCompletedSlots = 0;
  int _backupTotalSlots = MvavePresetLayout.slotCount;
  String? _backupBaseDirPath;
  Duration? _lastBackupElapsed;
  MvaveBackupReceipt? _verifiedReceipt;

  String? _statusMessage;
  String? _errorMessage;

  bool get _isBusy =>
      _isConnecting || _isSwitchingSlot || _isBackingUp || _isRefreshingPorts;

  @override
  void initState() {
    super.initState();
    _logger = widget.logger ?? DiagnosticLogger.instance;
    _backupService = widget.backupService ??
        MvaveBackupService(
          baseDirectoryOverride: widget.backupBaseDirectoryOverride,
          logger: _logger,
        );
    _transport = widget.transportFactory?.call() ??
        MethodChannelMvaveTransport(logger: _logger);

    final chunkSize = _transport is MethodChannelMvaveTransport
        ? _transport.readChunkSize
        : MethodChannelMvaveTransport.defaultReadChunkSize;

    _client = widget.clientFactory?.call(
          transport: _transport,
          backupService: _backupService,
          logger: _logger,
          readChunkSize: chunkSize,
        ) ??
        MvaveIrBoxClient(
          transport: _transport,
          backupService: _backupService,
          logger: _logger,
          readChunkSize: chunkSize,
        );

    if (_transport is MethodChannelMvaveTransport) {
      _disconnectSub = _transport.onDisconnected.listen(_onUnexpectedDisconnect);
    }

    unawaited(_initialize());
  }

  @override
  void dispose() {
    _disconnectSub?.cancel();
    _disconnectSub = null;
    if (_transport is MethodChannelMvaveTransport) {
      unawaited(_transport.dispose());
    } else if (_transport.isOpen) {
      unawaited(_transport.close());
    }
    super.dispose();
  }

  Future<void> _initialize() async {
    await _resolveBackupBaseDir();
    await _refreshPorts();
  }

  Future<void> _resolveBackupBaseDir() async {
    try {
      final dir = await PlatformPaths.resolveMvaveBackupsDirectory(
        baseDirectoryOverride: widget.backupBaseDirectoryOverride,
      );
      if (!mounted) return;
      setState(() => _backupBaseDirPath = dir.path);
    } catch (_) {
      // Keep null if path resolution fails unexpectedly.
    }
  }

  void _onUnexpectedDisconnect(String reason) {
    if (!mounted) return;
    _inspectToken++;
    _client.clearSessionBackupReceipt();
    setState(() {
      _isConnected = false;
      _isConnecting = false;
      _isSwitchingSlot = false;
      _isInspectingSlot = false;
      _isBackingUp = false;
      _cancelBackupRequested = false;
      _deviceInfo = null;
      _inspectedPreset = null;
      _inspectedWaveform = null;
      _inspectError = null;
      _errorMessage = 'M-Vave IR Box disconnected: $reason';
      _statusMessage = null;
    });
  }

  Future<void> _refreshPorts() async {
    if (_isRefreshingPorts || _isConnecting || _isBackingUp) {
      return;
    }
    setState(() {
      _isRefreshingPorts = true;
      _errorMessage = null;
    });

    try {
      bool supported;
      if (widget.midiSupportedOverride != null) {
        supported = widget.midiSupportedOverride!;
      } else if (_transport is MethodChannelMvaveTransport) {
        supported = await _transport.isSupported();
      } else {
        supported = true;
      }

      if (!mounted) return;
      if (!supported) {
        setState(() {
          _isSupported = false;
          _ports = const <MidiPortInfo>[];
          _selectedPort = null;
        });
        return;
      }

      final inputs = await _transport.listInputPorts();
      final outputs = await _transport.listOutputPorts();
      final outputIds = outputs.map((p) => p.id).toSet();
      final bidir = inputs.where((p) => outputIds.contains(p.id)).toList();
      final prioritized = MvavePortMatcher.prioritizePorts(bidir);

      MidiPortInfo? nextSelection;
      if (_selectedPort != null &&
          prioritized.any((p) => p.id == _selectedPort!.id)) {
        nextSelection =
            prioritized.firstWhere((p) => p.id == _selectedPort!.id);
      } else {
        nextSelection = MvavePortMatcher.findRecommendedPort(prioritized) ??
            (prioritized.isNotEmpty ? prioritized.first : null);
      }

      if (!mounted) return;
      setState(() {
        _isSupported = true;
        _ports = prioritized;
        _selectedPort = nextSelection;
      });
    } on MvaveMidiBridgeException catch (e) {
      if (!mounted) return;
      setState(() => _errorMessage = e.message);
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorMessage = 'Failed to enumerate MIDI ports: $e');
    } finally {
      if (mounted) {
        setState(() => _isRefreshingPorts = false);
      }
    }
  }

  Future<void> _connect() async {
    final port = _selectedPort;
    if (port == null || _isConnecting || _isConnected) {
      return;
    }

    setState(() {
      _isConnecting = true;
      _errorMessage = null;
      _statusMessage = null;
      _lastBackupElapsed = null;
    });

    try {
      await _transport.open(inputPort: port, outputPort: port);
      final info = await _client.queryDevice();
      final active = await _client.readActiveSlot();
      final names = await _client.readNameTable();
      final existingReceipt = await _backupService.findLatestVerifiedBackup(
        deviceName: info.name,
      );

      if (!mounted) return;
      setState(() {
        _isConnected = true;
        _deviceInfo = info;
        _activeSlotIndex = active.wireIndex;
        _inspectedSlotIndex = active.wireIndex;
        _slotNames = names;
        _verifiedReceipt = existingReceipt;
        _inspectedPreset = null;
        _inspectedWaveform = null;
        _inspectError = null;
        _statusMessage = 'Connected to ${info.name} on ${port.name}.';
      });

      await _inspectSlot(active.wireIndex);
    } on MvaveMidiBridgeException catch (e) {
      await _safeCloseTransport();
      if (!mounted) return;
      setState(() {
        _isConnected = false;
        _errorMessage = e.message;
      });
    } catch (e) {
      await _safeCloseTransport();
      if (!mounted) return;
      setState(() {
        _isConnected = false;
        _errorMessage = 'Failed to connect to M-Vave IR Box: $e';
      });
    } finally {
      if (mounted) {
        setState(() => _isConnecting = false);
      }
    }
  }

  Future<void> _disconnect() async {
    _inspectToken++;
    _cancelBackupRequested = true;
    await _safeCloseTransport();
    _client.clearSessionBackupReceipt();
    if (!mounted) return;
    setState(() {
      _isConnected = false;
      _isSwitchingSlot = false;
      _isInspectingSlot = false;
      _isBackingUp = false;
      _cancelBackupRequested = false;
      _deviceInfo = null;
      _inspectedPreset = null;
      _inspectedWaveform = null;
      _inspectError = null;
      _statusMessage = 'Disconnected from M-Vave IR Box.';
    });
  }

  Future<void> _safeCloseTransport() async {
    try {
      await _transport.close();
    } catch (_) {
      // Best-effort cleanup.
    }
  }

  Future<void> _inspectSlot(int wireSlot) async {
    if (!_isConnected || _isBackingUp) {
      return;
    }
    final token = ++_inspectToken;
    setState(() {
      _inspectedSlotIndex = wireSlot;
      _isInspectingSlot = true;
      _inspectError = null;
      _errorMessage = null;
    });

    try {
      final raw = await _client.readRawFlashSlot(wireSlot);
      if (!mounted || token != _inspectToken) return;
      final block = MvavePresetBlock.parse(raw, validateMagic: true);
      final samples = block.extractIrSamplesNormalized();
      final preview = WaveformPreview.build(
        samples,
        sampleRate: MvavePresetLayout.irSampleRate,
      );
      setState(() {
        _inspectedPreset = block;
        _inspectedWaveform = preview;
        _isInspectingSlot = false;
      });
    } on MvaveMidiBridgeException catch (e) {
      if (!mounted || token != _inspectToken) return;
      setState(() {
        _inspectedPreset = null;
        _inspectedWaveform = null;
        _inspectError = e.message;
        _isInspectingSlot = false;
      });
    } catch (e) {
      if (!mounted || token != _inspectToken) return;
      setState(() {
        _inspectedPreset = null;
        _inspectedWaveform = null;
        _inspectError = 'Could not read slot ${formatDisplaySlot(wireSlot)}: $e';
        _isInspectingSlot = false;
      });
    }
  }

  Future<void> _activateInspectedSlot() async {
    if (!_isConnected || _isBusy) {
      return;
    }
    final targetSlot = _inspectedSlotIndex;
    setState(() {
      _isSwitchingSlot = true;
      _errorMessage = null;
    });

    try {
      await _client.selectSlot(targetSlot, verifyReadback: true);
      if (!mounted) return;
      setState(() {
        _activeSlotIndex = targetSlot;
        _statusMessage =
            'Switched live pedal to Slot ${formatDisplaySlot(targetSlot)} '
            '(saved flash unchanged).';
      });
    } on MvaveMidiBridgeException catch (e) {
      if (!mounted) return;
      setState(() => _errorMessage = e.message);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMessage =
            'Failed to activate Slot ${formatDisplaySlot(targetSlot)}: $e';
      });
    } finally {
      if (mounted) {
        setState(() => _isSwitchingSlot = false);
      }
    }
  }

  Future<void> _runBackup() async {
    if (!_isConnected || _isBusy) {
      return;
    }
    setState(() {
      _isBackingUp = true;
      _cancelBackupRequested = false;
      _backupCompletedSlots = 0;
      _backupTotalSlots = MvavePresetLayout.slotCount;
      _lastBackupElapsed = null;
      _errorMessage = null;
      _statusMessage = null;
    });

    final stopwatch = Stopwatch()..start();
    try {
      final receipt = await _client.createVerifiedBackup(
        backupService: _backupService,
        useRawFlash: true,
        onProgress: (completed, total) {
          if (!mounted) return;
          setState(() {
            _backupCompletedSlots = completed;
            _backupTotalSlots = total;
          });
        },
        isCancelled: () => _cancelBackupRequested,
      );
      stopwatch.stop();
      if (!mounted) return;
      setState(() {
        _verifiedReceipt = receipt;
        _lastBackupElapsed = stopwatch.elapsed;
        _statusMessage =
            'Verified 32-slot backup saved (${_formatElapsed(stopwatch.elapsed)}).';
      });
    } on MvaveBackupCancelledException {
      stopwatch.stop();
      if (!mounted) return;
      setState(() {
        _statusMessage =
            'Backup cancelled after $_backupCompletedSlots/$_backupTotalSlots slots '
            '(no partial backup written).';
      });
    } on MvaveMidiBridgeException catch (e) {
      stopwatch.stop();
      if (!mounted) return;
      setState(() => _errorMessage = e.message);
    } catch (e) {
      stopwatch.stop();
      if (!mounted) return;
      setState(() => _errorMessage = '32-slot backup failed: $e');
    } finally {
      if (mounted) {
        setState(() {
          _isBackingUp = false;
          _cancelBackupRequested = false;
        });
      }
    }
  }

  void _cancelBackup() {
    if (!_isBackingUp) return;
    setState(() => _cancelBackupRequested = true);
  }

  static String _formatCabOnRaw(int raw) {
    return switch (raw) {
      1 => 'On (1)',
      0 => 'Off (0)',
      0xFF => 'Factory (0xFF)',
      _ => 'Raw (0x${raw.toRadixString(16).toUpperCase().padLeft(2, '0')})',
    };
  }

  static String _formatEqOnRaw(int raw) {
    return switch (raw) {
      1 => 'On (1)',
      0 => 'Off (0)',
      _ => 'Raw (0x${raw.toRadixString(16).toUpperCase().padLeft(2, '0')})',
    };
  }

  static String _formatElapsed(Duration duration) {
    if (duration.inMilliseconds < 1000) {
      return '${duration.inMilliseconds} ms';
    }
    return '${(duration.inMilliseconds / 1000.0).toStringAsFixed(1)} s';
  }

  String _displayNameForSlot(int wireSlot) {
    final name = _slotNames[wireSlot];
    if (name == null || name.trim().isEmpty) {
      return '(Empty)';
    }
    return name.trim();
  }

  IrSlot _buildInspectedIrSlot() {
    final block = _inspectedPreset;
    final name = block != null && block.name.isNotEmpty
        ? block.name
        : _displayNameForSlot(_inspectedSlotIndex);
    return IrSlot(
      slotNumber: _inspectedSlotIndex + 1,
      displayName: name,
      status: _inspectError != null ? SlotStatus.corrupt : SlotStatus.onPedal,
      errorMessage: _inspectError,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return LayoutBuilder(
      builder: (context, constraints) {
        final isWide = constraints.maxWidth >= 900;

        if (!_isConnected) {
          return ListView(
            padding: const EdgeInsets.all(16),
            children: <Widget>[
              _buildConnectionBar(theme, scheme),
              const SizedBox(height: 12),
              _buildFeedbackBanners(theme, scheme),
              if (!_isSupported)
                _buildNoticeCard(
                  key: const ValueKey<String>('mvave_unsupported_banner'),
                  icon: Icons.usb_off,
                  color: scheme.error,
                  title: 'USB-MIDI unavailable on this platform',
                  detail:
                      'Connect from Linux (ALSA RawMIDI), Windows (WinMM), or '
                      'an Android device supporting android.software.midi.',
                )
              else if (_ports.isEmpty && !_isRefreshingPorts)
                _buildNoticeCard(
                  key: const ValueKey<String>('mvave_no_ports_banner'),
                  icon: Icons.cable_outlined,
                  color: const Color(0xFFFBBF24),
                  title: 'No bidirectional USB-MIDI ports found',
                  detail:
                      'Connect your M-Vave IR Box over USB (it enumerates as '
                      '"SINCO" on Linux or "USB-Midi" on Windows), close any '
                      'other MIDI software, and click Refresh Ports.',
                )
              else
                _buildNoticeCard(
                  key: const ValueKey<String>('mvave_safety_gate_banner'),
                  icon: Icons.shield_outlined,
                  color: scheme.primary,
                  title: '5C-2A Read & Backup Mode',
                  detail:
                      'Read & backup active — IR upload/save unlocks in 5C-2B '
                      'after backup verification.',
                ),
            ],
          );
        }

        final connectionBar = _buildConnectionBar(theme, scheme);
        final summaryCard = _buildDeviceSummaryCard(theme, scheme);
        final feedback = _buildFeedbackBanners(theme, scheme);

        if (isWide) {
          return Column(
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    connectionBar,
                    const SizedBox(height: 10),
                    feedback,
                    summaryCard,
                  ],
                ),
              ),
              const SizedBox(height: 10),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      Expanded(
                        child: _buildSlotListContainer(theme, scheme),
                      ),
                      const SizedBox(width: 14),
                      SizedBox(
                        width: 360,
                        child: SingleChildScrollView(
                          child: _buildInspectorPanel(
                            theme,
                            scheme,
                            compact: false,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          );
        }

        // Narrow phone layout (< 900 px): single scrollable view, zero overflows.
        return CustomScrollView(
          slivers: <Widget>[
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
              sliver: SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    connectionBar,
                    const SizedBox(height: 10),
                    feedback,
                    summaryCard,
                    const SizedBox(height: 10),
                    _buildInspectorPanel(theme, scheme, compact: true),
                    const SizedBox(height: 12),
                    Text(
                      'PRESET SLOTS (01–32)',
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: scheme.onSurfaceVariant,
                        letterSpacing: 0.7,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 6),
                  ],
                ),
              ),
            ),
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
              sliver: SliverList.builder(
                itemCount: MvavePresetLayout.slotCount,
                itemBuilder: (context, index) =>
                    _buildSlotRow(theme, scheme, index),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildConnectionBar(ThemeData theme, ColorScheme scheme) {
    return Container(
      key: const ValueKey<String>('mvave_connection_bar'),
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFF141821),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: scheme.outlineVariant.withValues(alpha: 0.4),
        ),
      ),
      child: Wrap(
        spacing: 10,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                Icons.piano_outlined,
                size: 18,
                color: _isConnected ? const Color(0xFF4ADE80) : scheme.primary,
              ),
              const SizedBox(width: 8),
              Text(
                'USB-MIDI Port',
                style: theme.textTheme.labelLarge?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
          ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 180, maxWidth: 340),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              decoration: BoxDecoration(
                color: const Color(0xFF1D222D),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: scheme.outlineVariant.withValues(alpha: 0.45),
                ),
              ),
              child: DropdownButtonHideUnderline(
                child: DropdownButton<MidiPortInfo>(
                  key: const ValueKey<String>('mvave_port_dropdown'),
                  value: _selectedPort,
                  isExpanded: true,
                  isDense: true,
                  hint: Text(
                    _isRefreshingPorts
                        ? 'Scanning MIDI ports...'
                        : 'No MIDI ports found',
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  items: _ports.map((port) {
                    final isRecommended =
                        MvavePortMatcher.isLikelyMvavePortName(port.name);
                    return DropdownMenuItem<MidiPortInfo>(
                      value: port,
                      child: Text(
                        isRecommended ? '${port.name} ★' : port.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall,
                      ),
                    );
                  }).toList(),
                  onChanged: (_isConnected || _isBusy)
                      ? null
                      : (port) => setState(() => _selectedPort = port),
                ),
              ),
            ),
          ),
          OutlinedButton.icon(
            key: const ValueKey<String>('mvave_refresh_ports_button'),
            onPressed: (_isConnected || _isBusy) ? null : _refreshPorts,
            icon: const Icon(Icons.refresh, size: 17),
            label: const Text('Refresh Ports'),
          ),
          FilledButton.icon(
            key: const ValueKey<String>('mvave_connect_button'),
            onPressed: _isBusy
                ? null
                : (_isConnected
                    ? _disconnect
                    : (_selectedPort != null ? _connect : null)),
            icon: Icon(
              _isConnected ? Icons.link_off : Icons.usb,
              size: 17,
            ),
            label: Text(
              _isConnecting
                  ? 'Connecting...'
                  : (_isConnected ? 'Disconnect' : 'Connect'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFeedbackBanners(ThemeData theme, ColorScheme scheme) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        if (_errorMessage != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: _buildDismissableBanner(
              key: const ValueKey<String>('mvave_error_banner'),
              icon: Icons.error_outline,
              color: scheme.error,
              message: _errorMessage!,
              onDismiss: () => setState(() => _errorMessage = null),
            ),
          ),
        if (_statusMessage != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: _buildDismissableBanner(
              key: const ValueKey<String>('mvave_status_banner'),
              icon: Icons.info_outline,
              color: scheme.secondary,
              message: _statusMessage!,
              onDismiss: () => setState(() => _statusMessage = null),
            ),
          ),
      ],
    );
  }

  Widget _buildDismissableBanner({
    required Key key,
    required IconData icon,
    required Color color,
    required String message,
    required VoidCallback onDismiss,
  }) {
    return Container(
      key: key,
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.5)),
      ),
      child: Row(
        children: <Widget>[
          Icon(icon, color: color, size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: color,
                  ),
            ),
          ),
          IconButton(
            tooltip: 'Dismiss',
            visualDensity: VisualDensity.compact,
            onPressed: onDismiss,
            icon: Icon(Icons.close, size: 16, color: color),
          ),
        ],
      ),
    );
  }

  Widget _buildNoticeCard({
    required Key key,
    required IconData icon,
    required Color color,
    required String title,
    required String detail,
  }) {
    final theme = Theme.of(context);
    return Container(
      key: key,
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(icon, color: color, size: 22),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  title,
                  style: theme.textTheme.titleSmall?.copyWith(
                    color: color,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  detail,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDeviceSummaryCard(ThemeData theme, ColorScheme scheme) {
    final deviceName = _deviceInfo?.name ?? 'M-Vave IR Box';
    final activeLabel = formatDisplaySlot(_activeSlotIndex);
    final receipt = _verifiedReceipt;
    final progress = _backupTotalSlots > 0
        ? _backupCompletedSlots / _backupTotalSlots
        : 0.0;

    return Container(
      key: const ValueKey<String>('mvave_device_summary_card'),
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFF141821),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: scheme.outlineVariant.withValues(alpha: 0.4),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Wrap(
            spacing: 10,
            runSpacing: 8,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  Text(
                    deviceName,
                    key: const ValueKey<String>('mvave_device_name'),
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  Container(
                    key: const ValueKey<String>('mvave_active_slot_badge'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.primary.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(
                        color: scheme.primary.withValues(alpha: 0.45),
                      ),
                    ),
                    child: Text(
                      'Active: Slot $activeLabel',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.primary,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  if (receipt != null && receipt.isValid)
                    Container(
                      key: const ValueKey<String>('mvave_backup_receipt_badge'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0x2622C55E),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(color: const Color(0x8022C55E)),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          const Icon(
                            Icons.verified_outlined,
                            size: 13,
                            color: Color(0xFF4ADE80),
                          ),
                          const SizedBox(width: 4),
                          Text(
                            '32 slots · CRC32 verified',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: const Color(0xFF4ADE80),
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: <Widget>[
                  if (_isBackingUp)
                    OutlinedButton.icon(
                      key: const ValueKey<String>('mvave_cancel_backup_button'),
                      onPressed: _cancelBackupRequested ? null : _cancelBackup,
                      icon: const Icon(Icons.stop_circle_outlined, size: 17),
                      label: Text(
                        _cancelBackupRequested
                            ? 'Cancelling...'
                            : 'Cancel Backup',
                      ),
                    ),
                  FilledButton.tonalIcon(
                    key: const ValueKey<String>('mvave_backup_button'),
                    onPressed: _isBusy ? null : _runBackup,
                    icon: const Icon(Icons.backup_outlined, size: 17),
                    label: Text(
                      _isBackingUp
                          ? 'Backing Up ($_backupCompletedSlots/$_backupTotalSlots)'
                          : 'Back Up All 32 Slots',
                    ),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 8),
          Container(
            key: const ValueKey<String>('mvave_safety_gate_banner'),
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: const Color(0x1FF59E0B),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: const Color(0x66F59E0B)),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                const Icon(
                  Icons.shield_outlined,
                  size: 16,
                  color: Color(0xFFFBBF24),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Read & backup active — IR upload/save unlocks in 5C-2B '
                    'after backup verification.',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: const Color(0xFFFDE68A),
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (_isBackingUp) ...<Widget>[
            const SizedBox(height: 10),
            LinearProgressIndicator(value: progress, minHeight: 5),
            const SizedBox(height: 4),
            Text(
              'Slot $_backupCompletedSlots / $_backupTotalSlots '
              '(read-only raw flash 0x70000000–0x7003FFFF)',
              key: const ValueKey<String>('mvave_backup_progress_text'),
              style: theme.textTheme.labelSmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
          if (receipt != null && receipt.isValid) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              'Verified backup: ${receipt.backupDirectoryPath}'
              '${_lastBackupElapsed != null ? ' · ${_formatElapsed(_lastBackupElapsed!)}' : ''}',
              key: const ValueKey<String>('mvave_backup_path_text'),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelSmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ] else if (_backupBaseDirPath != null) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              'Backup destination: $_backupBaseDirPath',
              maxLines: 2,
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

  Widget _buildSlotListContainer(ThemeData theme, ColorScheme scheme) {
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFF12151D),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: scheme.outlineVariant.withValues(alpha: 0.35),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
            child: Row(
              children: <Widget>[
                Text(
                  'PRESET SLOTS (01–32)',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                    letterSpacing: 0.7,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const Spacer(),
                Text(
                  'Tap to inspect (read-only)',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant.withValues(alpha: 0.8),
                  ),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: ListView.builder(
              key: const ValueKey<String>('mvave_slots_list'),
              padding: const EdgeInsets.all(8),
              itemCount: MvavePresetLayout.slotCount,
              itemBuilder: (context, index) =>
                  _buildSlotRow(theme, scheme, index),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSlotRow(ThemeData theme, ColorScheme scheme, int index) {
    final isActive = index == _activeSlotIndex;
    final isInspected = index == _inspectedSlotIndex;
    final label = formatDisplaySlot(index);
    final name = _displayNameForSlot(index);

    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Material(
        color: isInspected
            ? scheme.primary.withValues(alpha: 0.14)
            : const Color(0xFF171B24),
        borderRadius: BorderRadius.circular(8),
        child: InkWell(
          key: ValueKey<String>('mvave_slot_row_$index'),
          borderRadius: BorderRadius.circular(8),
          onTap: _isBackingUp ? null : () => _inspectSlot(index),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: isInspected
                    ? scheme.primary.withValues(alpha: 0.7)
                    : scheme.outlineVariant.withValues(alpha: 0.25),
              ),
            ),
            child: Row(
              children: <Widget>[
                Container(
                  width: 32,
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  decoration: BoxDecoration(
                    color: isActive
                        ? scheme.primary
                        : scheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    label,
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontWeight: FontWeight.w800,
                      color: isActive ? scheme.onPrimary : scheme.onSurface,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight:
                          isInspected ? FontWeight.w700 : FontWeight.w500,
                    ),
                  ),
                ),
                if (isActive)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.primary.withValues(alpha: 0.18),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      'Active',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.primary,
                        fontWeight: FontWeight.w700,
                        fontSize: 10,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildInspectorPanel(
    ThemeData theme,
    ColorScheme scheme, {
    required bool compact,
  }) {
    final slotLabel = formatDisplaySlot(_inspectedSlotIndex);
    final isAlreadyActive = _inspectedSlotIndex == _activeSlotIndex;
    final block = _inspectedPreset;

    final waveformWidget = IrWaveformPreview(
      slot: _buildInspectedIrSlot(),
      shapedPreview: _inspectedWaveform,
      isLoading: _isInspectingSlot,
      unavailableReason: _inspectError,
      sourceSummary: 'Raw flash · 44.1 kHz · 24-bit Mono · 2,048 smp',
      compact: compact,
      isExpanded: true,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        // Bound non-compact IrWaveformPreview height because it uses Flexible.
        if (compact)
          waveformWidget
        else
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 265),
            child: waveformWidget,
          ),
        const SizedBox(height: 10),
        Container(
          key: const ValueKey<String>('mvave_slot_metadata_card'),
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
            children: <Widget>[
              Text(
                'SLOT $slotLabel METADATA (READ-ONLY)',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  letterSpacing: 0.7,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 8),
              if (block != null) ...<Widget>[
                _MetadataRow(
                  label: 'Volume (0x2B)',
                  value: '${block.volume} / ${MvavePresetLayout.volumeMax}',
                ),
                _MetadataRow(
                  label: 'cab_on (0x11)',
                  value: _formatCabOnRaw(block.cabOnRaw),
                ),
                _MetadataRow(
                  label: 'eq_on (0x12)',
                  value: _formatEqOnRaw(block.eqOnRaw),
                ),
              ] else if (_isInspectingSlot)
                Text(
                  'Reading 8,192-byte preset block...',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                )
              else
                Text(
                  _inspectError ?? 'Select a slot to inspect metadata.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: _inspectError != null
                        ? scheme.error
                        : scheme.onSurfaceVariant,
                  ),
                ),
              const SizedBox(height: 12),
              Tooltip(
                message:
                    'Switches the live pedal slot without modifying saved flash.',
                child: FilledButton.icon(
                  key: const ValueKey<String>('mvave_activate_slot_button'),
                  onPressed: (_isBusy || isAlreadyActive)
                      ? null
                      : _activateInspectedSlot,
                  icon: const Icon(Icons.play_arrow_rounded, size: 18),
                  label: Text(
                    isAlreadyActive
                        ? 'Slot $slotLabel Active'
                        : (_isSwitchingSlot
                            ? 'Switching...'
                            : 'Activate Slot'),
                  ),
                ),
              ),
              const SizedBox(height: 4),
              Text(
                'Switches the live pedal slot without modifying saved flash.',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _MetadataRow extends StatelessWidget {
  const _MetadataRow({
    required this.label,
    required this.value,
  });

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2.5),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              label,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
          Text(
            value,
            style: theme.textTheme.bodySmall?.copyWith(
              fontWeight: FontWeight.w700,
              color: scheme.onSurface,
              fontFeatures: const <FontFeature>[
                FontFeature.tabularFigures(),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

