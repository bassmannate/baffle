import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../dsp/ir_processor.dart';
import '../dsp/resampler.dart';
import '../dsp/wav_codec.dart';
import '../dsp/waveform_preview.dart';
import '../midi/method_channel_mvave_transport.dart';
import '../midi/midi_transport.dart';
import '../midi/mvave_client.dart';
import '../midi/mvave_eq_model.dart';
import '../midi/mvave_preset_codec.dart';
import '../midi/mvave_protocol.dart';
import '../midi/mvave_read_benchmark.dart';
import '../models/device_profile.dart';
import '../models/ir_slot.dart';
import '../services/desktop_picker_service.dart';
import '../services/diagnostic_logger.dart';
import '../services/file_drop_service.dart';
import '../services/mvave_backup_service.dart';
import '../services/platform_paths.dart';
import '../services/saf_bridge.dart';
import 'mvave_confirm_dialogs.dart';
import 'widgets/dsp_control_bar.dart';
import 'widgets/ir_waveform_preview.dart';
import 'widgets/mvave_ble_probe_dialog.dart';
import 'widgets/mvave_eq_editor.dart';
import 'widgets/mvave_read_benchmark_dialog.dart';

/// Factory producing a [MvaveMidiTransport] instance (overridable in tests).
typedef MvaveTransportFactory = MvaveMidiTransport Function();

/// Factory producing a [MvaveIrBoxClient] instance (overridable in tests).
typedef MvaveClientFactory = MvaveIrBoxClient Function({
  required MvaveMidiTransport transport,
  required MvaveBackupService backupService,
  required DiagnosticLogger logger,
  required int readChunkSize,
});

/// Cached local WAV staged for writing into the currently inspected M-Vave slot.
class _StagedMvaveIr {
  const _StagedMvaveIr({
    required this.sourceFilePath,
    required this.sourceFileName,
    required this.sourceAudio,
    required this.resampledSamples,
    required this.wasResampled,
    required this.rawPreview,
    required this.shapedSamples,
    required this.shapedPreview,
  });

  final String sourceFilePath;
  final String sourceFileName;
  final WavAudio sourceAudio;
  final Float64List resampledSamples;
  final bool wasResampled;
  final WaveformPreviewData rawPreview;
  final Float64List shapedSamples;
  final WaveformPreviewData shapedPreview;
}

class _EqPreviewPayload {
  const _EqPreviewPayload({
    required this.wireSlot,
    required this.eqBlock,
    required this.baselinePreset,
    this.eqOnRaw,
  });

  final int wireSlot;
  final MvaveEqBlock eqBlock;
  final MvavePresetBlock baselinePreset;
  final int? eqOnRaw;
}

/// M-Vave IR Box manager workspace with backup-gated single-slot IR writing,
/// mandatory raw-flash read-back verification, and single-slot Restore from
/// verified local backup (Milestone 5C-2B).
class MvaveManagerView extends StatefulWidget {
  const MvaveManagerView({
    super.key,
    this.transportFactory,
    this.clientFactory,
    this.backupService,
    this.backupBaseDirectoryOverride,
    this.logger,
    this.midiSupportedOverride,
    this.desktopPicker,
    this.safBridge,
    this.fileDropService,
    this.wavPickerOverride,
    this.isAndroidOverride,
    this.autoConnectPort,
    this.autoConnectRequestId = 0,
    this.externalDisconnectRequestId = 0,
    this.onConnected,
    this.onDisconnected,
    this.onAutoConnectFailed,
    this.onActivityChanged,
  });

  final MvaveTransportFactory? transportFactory;
  final MvaveClientFactory? clientFactory;
  final MvaveBackupService? backupService;
  final Directory? backupBaseDirectoryOverride;
  final DiagnosticLogger? logger;
  final bool? midiSupportedOverride;
  final DesktopPickerService? desktopPicker;
  final SafBridge? safBridge;
  final FileDropService? fileDropService;
  final Future<String?> Function()? wavPickerOverride;
  final bool? isAndroidOverride;

  /// Optional MIDI port to auto-connect (strictly read-only handshake + load).
  final MidiPortInfo? autoConnectPort;

  /// Monotonic counter incremented by the parent to request connecting
  /// [autoConnectPort] on an already-mounted [MvaveManagerView].
  final int autoConnectRequestId;

  /// Monotonic counter incremented by the parent when an active M-Vave device
  /// is unplugged externally.
  final int externalDisconnectRequestId;

  /// Invoked when a connection succeeds (manual or auto-connect).
  final void Function(MidiPortInfo port)? onConnected;

  /// Invoked on manual Disconnect, unexpected unplug, or external disconnect.
  final void Function({
    required bool isManual,
    String? portId,
    String? reason,
  })? onDisconnected;

  /// Invoked when an automatic connection attempt fails (e.g., busy port).
  final void Function(MidiPortInfo port, String error)? onAutoConnectFailed;

  /// Invoked whenever busy or unsaved-edit state transitions.
  final void Function({
    required bool isBusy,
    required bool hasUnsavedEdits,
  })? onActivityChanged;

  @override
  State<MvaveManagerView> createState() => _MvaveManagerViewState();
}

class _MvaveManagerViewState extends State<MvaveManagerView> {
  static const WavDecoder _wavDecoder = WavDecoder();
  static const WindowedSincResampler _resampler = WindowedSincResampler();

  late final DiagnosticLogger _logger;
  late final MvaveBackupService _backupService;
  late final MvaveMidiTransport _transport;
  late final MvaveIrBoxClient _client;
  late final DesktopPickerService _desktopPicker;
  late final SafBridge _safBridge;
  late final IrProcessor _previewProcessor;
  late final TextEditingController _slotNameController;
  late final ScrollController _slotListScrollController;
  late final ScrollController _inspectorScrollController;

  StreamSubscription<String>? _disconnectSub;
  StreamSubscription<List<String>>? _fileDropSub;

  bool _isSupported = true;
  bool _isRefreshingPorts = false;
  bool _isConnecting = false;
  bool _isConnected = false;
  bool _isSwitchingSlot = false;
  bool _isInspectingSlot = false;
  bool _isBackingUp = false;
  bool _cancelBackupRequested = false;
  bool _isPickingWav = false;
  bool _isStagingWav = false;
  bool _isWritingSlot = false;
  bool _isRestoringSlot = false;
  bool _isSavingEq = false;
  bool _isRevertingEq = false;
  bool _isBenchmarking = false;
  bool _isProbingBle = false;
  bool? _lastReportedBusy;
  bool? _lastReportedDirty;
  int _lastHandledAutoConnectRequestId = -1;

  // Live 9-band EQ draft & throttled RAM preview state.
  late final MvaveEqPreviewThrottler<_EqPreviewPayload> _eqPreviewThrottler;
  MvaveEqBlock? _eqDraft;
  int? _eqOnDraftRaw;
  int? _lastSentEqOnRaw;
  int _selectedEqBandIndex = 2; // Peak 1 by default
  bool _eqLivePreviewEnabled = true;
  bool _eqPreviewSentForSlot = false;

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

  // Tone shaping & staged WAV state (never auto-written on import).
  IrProcessingOptions _dspOptions = const IrProcessingOptions(
    targetSampleRate: MvavePresetLayout.irSampleRate,
    targetLengthSamples: MvavePresetLayout.irSampleCount,
  );
  bool _fadeOutEnabled = true;
  int _fadeOutSamples = 48;
  _StagedMvaveIr? _stagedIr;
  WaveformDisplayMode _waveformDisplayMode = WaveformDisplayMode.shaped;
  String? _slotNameError;
  bool _enableCabOptIn = false;

  // Progress & post-write verification state.
  MvaveWriteProgress? _writeProgress;
  String? _verifiedFlashMessage;
  MvaveVerificationResult? _lastMismatch;

  int _backupCompletedSlots = 0;
  int _backupTotalSlots = MvavePresetLayout.slotCount;
  String? _backupBaseDirPath;
  Duration? _lastBackupElapsed;
  MvaveBackupReceipt? _verifiedReceipt;

  String? _statusMessage;
  String? _errorMessage;

  bool get _isAndroid => widget.isAndroidOverride ?? Platform.isAndroid;

  bool get _hasVerifiedBackup =>
      _verifiedReceipt != null && _verifiedReceipt!.isValid;

  bool get _isBusy =>
      _isConnecting ||
      _isSwitchingSlot ||
      _isBackingUp ||
      _isRefreshingPorts ||
      _isPickingWav ||
      _isStagingWav ||
      _isWritingSlot ||
      _isRestoringSlot ||
      _isSavingEq ||
      _isRevertingEq ||
      _isBenchmarking ||
      _isProbingBle;

  bool get _hasUnsavedEqEdits {
    final block = _inspectedPreset;
    if (block == null) return false;
    final eqChanged = _eqDraft != null && _eqDraft != block.eq;
    final eqOnChanged = _eqOnDraftRaw != null && _eqOnDraftRaw != block.eqOnRaw;
    return eqChanged || eqOnChanged;
  }

  bool get _hasUnsavedEdits =>
      _stagedIr != null ||
      _enableCabOptIn ||
      _hasUnsavedEqEdits ||
      (_inspectedPreset != null &&
          _slotNameController.text != _inspectedPreset!.name);

  void _reportActivityIfChanged() {
    final busy = _isBusy;
    final dirty = _hasUnsavedEdits;
    if (_lastReportedBusy == busy && _lastReportedDirty == dirty) {
      return;
    }
    _lastReportedBusy = busy;
    _lastReportedDirty = dirty;
    widget.onActivityChanged?.call(isBusy: busy, hasUnsavedEdits: dirty);
  }

  @override
  void initState() {
    super.initState();
    _logger = widget.logger ?? DiagnosticLogger.instance;
    _backupService = widget.backupService ??
        MvaveBackupService(
          baseDirectoryOverride: widget.backupBaseDirectoryOverride,
          logger: _logger,
        );
    _desktopPicker = widget.desktopPicker ?? DesktopPickerService(logger: _logger);
    _safBridge = widget.safBridge ?? const MethodChannelSafBridge();
    _previewProcessor = IrProcessor(logger: DiagnosticLogger(capacity: 1));
    _slotNameController = TextEditingController();
    _slotListScrollController = ScrollController();
    _inspectorScrollController = ScrollController();
    _transport = widget.transportFactory?.call() ??
        MethodChannelMvaveTransport(logger: _logger);
    _eqPreviewThrottler = MvaveEqPreviewThrottler<_EqPreviewPayload>(
      interval: _transport is MethodChannelMvaveTransport
          ? const Duration(milliseconds: 120)
          : const Duration(milliseconds: 30),
      onSend: (payload) => _sendEqRamPreview(payload),
      onError: (error) {
        if (!mounted) return;
        setState(() {
          _errorMessage = 'EQ live preview failed: $error';
        });
      },
    );

    final isRealTransport = _transport is MethodChannelMvaveTransport;
    final chunkSize = isRealTransport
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
          selectSettleDelay: isRealTransport
              ? const Duration(milliseconds: 200)
              : Duration.zero,
          saveSettleDelay: isRealTransport
              ? const Duration(milliseconds: 500)
              : Duration.zero,
        );

    if (_transport is MethodChannelMvaveTransport) {
      _disconnectSub = _transport.onDisconnected.listen(_onUnexpectedDisconnect);
    }
    if (widget.fileDropService != null) {
      _fileDropSub = widget.fileDropService!.listen(_handleDroppedPaths);
    }

    unawaited(_initialize());
  }

  @override
  void dispose() {
    _eqPreviewThrottler.dispose();
    _disconnectSub?.cancel();
    _disconnectSub = null;
    _fileDropSub?.cancel();
    _fileDropSub = null;
    _slotNameController.dispose();
    _slotListScrollController.dispose();
    _inspectorScrollController.dispose();
    if (_transport is MethodChannelMvaveTransport) {
      unawaited(_transport.dispose());
    } else if (_transport.isOpen) {
      unawaited(_transport.close());
    }
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant MvaveManagerView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.externalDisconnectRequestId !=
        oldWidget.externalDisconnectRequestId) {
      if (_isConnected || _isConnecting) {
        unawaited(
          _disconnect(
            isManual: false,
            reason: 'M-Vave IR Box disconnected.',
          ),
        );
      }
    } else if (widget.autoConnectRequestId != oldWidget.autoConnectRequestId &&
        widget.autoConnectPort != null &&
        widget.autoConnectRequestId != _lastHandledAutoConnectRequestId) {
      _lastHandledAutoConnectRequestId = widget.autoConnectRequestId;
      unawaited(
        _connectToPort(widget.autoConnectPort!, isAutoConnect: true),
      );
    }
  }

  Future<void> _initialize() async {
    await _resolveBackupBaseDir();
    await _refreshPorts();
    final autoPort = widget.autoConnectPort;
    if (mounted &&
        autoPort != null &&
        _lastHandledAutoConnectRequestId != widget.autoConnectRequestId) {
      _lastHandledAutoConnectRequestId = widget.autoConnectRequestId;
      await _connectToPort(autoPort, isAutoConnect: true);
    }
  }

  Future<void> _connectToPort(
    MidiPortInfo port, {
    required bool isAutoConnect,
  }) async {
    if (!mounted) return;
    if (_isConnected && _selectedPort?.id == port.id) {
      return;
    }
    if (_isConnected) {
      await _disconnect(isManual: false, emitCallback: false);
    }
    if (!mounted) return;
    final hasPort = _ports.any((p) => p.id == port.id);
    setState(() {
      if (!hasPort) {
        _ports = MvavePortMatcher.prioritizePorts(
          <MidiPortInfo>[..._ports, port],
        );
      }
      _selectedPort = _ports.firstWhere((p) => p.id == port.id);
    });
    await _connect(isAutoConnect: isAutoConnect);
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

  IrProcessingOptions _effectiveDspOptions() {
    return _dspOptions.copyWith(
      targetSampleRate: DeviceProfile.mvaveIrBox.sampleRate,
      targetLengthSamples: DeviceProfile.mvaveIrBox.sampleLength,
      fadeOutSamples: _fadeOutEnabled ? _fadeOutSamples : 0,
    );
  }

  String? _validateSlotName(String value) {
    if (value.isEmpty) {
      return 'Slot name must be 1–${MvavePresetLayout.nameMaxChars} printable ASCII characters.';
    }
    if (value.length > MvavePresetLayout.nameMaxChars) {
      return 'Slot name must be at most ${MvavePresetLayout.nameMaxChars} characters (${value.length}/${MvavePresetLayout.nameMaxChars}).';
    }
    for (int i = 0; i < value.length; i++) {
      final code = value.codeUnitAt(i);
      if (code < 0x20 || code > 0x7E) {
        return 'Printable ASCII (0x20–0x7E) only — unsupported character at position ${i + 1}.';
      }
    }
    return null;
  }

  void _syncSlotNameController(String name) {
    _slotNameController.value = TextEditingValue(
      text: name,
      selection: TextSelection.collapsed(offset: name.length),
    );
    _slotNameError = name.isEmpty ? _validateSlotName(name) : null;
  }

  void _resetEqDraft(MvavePresetBlock? block) {
    _eqPreviewThrottler.cancel();
    _eqDraft = block?.eq;
    _eqOnDraftRaw = block?.eqOnRaw;
    _lastSentEqOnRaw = block?.eqOnRaw;
    _eqPreviewSentForSlot = false;
  }

  Future<void> _sendEqRamPreview(_EqPreviewPayload payload) async {
    final receipt = _verifiedReceipt;
    if (!_isConnected || !_hasVerifiedBackup || receipt == null) {
      return;
    }
    await _client.previewEqInWorkingCopy(
      wireSlot: payload.wireSlot,
      eqBlock: payload.eqBlock,
      baselinePreset: payload.baselinePreset,
      eqOnRaw: payload.eqOnRaw,
      backupReceipt: receipt,
      backupService: _backupService,
      verifyBackupOnDisk: false,
    );
    if (mounted && _inspectedSlotIndex == payload.wireSlot) {
      _eqPreviewSentForSlot = true;
      _activeSlotIndex = payload.wireSlot;
      if (payload.eqOnRaw != null) {
        _lastSentEqOnRaw = payload.eqOnRaw;
      }
    }
  }

  void _onEqBandChanged(MvaveEqBand nextBand) {
    final block = _inspectedPreset;
    if (block == null || !_hasVerifiedBackup || _isBusy) {
      return;
    }
    final currentEq = _eqDraft ?? block.eq;
    final nextEq = updateMvaveEqBand(currentEq, nextBand);
    final effectiveEqOn = _eqOnDraftRaw ?? block.eqOnRaw;
    setState(() {
      _eqDraft = nextEq;
    });
    if (_eqLivePreviewEnabled) {
      _eqPreviewThrottler.schedule(
        _EqPreviewPayload(
          wireSlot: _inspectedSlotIndex,
          eqBlock: nextEq,
          baselinePreset: block,
          eqOnRaw: effectiveEqOn != _lastSentEqOnRaw ? effectiveEqOn : null,
        ),
      );
    }
  }

  void _onGlobalEqEnabledChanged(bool enabled) {
    final block = _inspectedPreset;
    if (block == null || !_hasVerifiedBackup || _isBusy) {
      return;
    }
    final nextEqOnRaw = enabled ? 1 : 0;
    final currentEq = _eqDraft ?? block.eq;
    setState(() {
      _eqOnDraftRaw = nextEqOnRaw;
    });
    if (_eqLivePreviewEnabled) {
      _eqPreviewThrottler.schedule(
        _EqPreviewPayload(
          wireSlot: _inspectedSlotIndex,
          eqBlock: currentEq,
          baselinePreset: block,
          eqOnRaw: nextEqOnRaw != _lastSentEqOnRaw ? nextEqOnRaw : null,
        ),
      );
    }
  }

  void _onLivePreviewChanged(bool enabled) {
    setState(() {
      _eqLivePreviewEnabled = enabled;
    });
    if (!enabled) {
      _eqPreviewThrottler.cancel();
    } else if (_hasUnsavedEqEdits && _inspectedPreset != null) {
      final block = _inspectedPreset!;
      final nextEq = _eqDraft ?? block.eq;
      final nextEqOn = _eqOnDraftRaw ?? block.eqOnRaw;
      _eqPreviewThrottler.schedule(
        _EqPreviewPayload(
          wireSlot: _inspectedSlotIndex,
          eqBlock: nextEq,
          baselinePreset: block,
          eqOnRaw: nextEqOn != _lastSentEqOnRaw ? nextEqOn : null,
        ),
      );
    }
  }

  Future<void> _revertEqDraft() async {
    final block = _inspectedPreset;
    if (block == null || _isBusy) return;
    _eqPreviewThrottler.cancel();
    final shouldReapplyHardware =
        _eqPreviewSentForSlot && _isConnected && _hasVerifiedBackup;
    final targetSlot = _inspectedSlotIndex;

    setState(() {
      _clearOperationFeedback();
      _eqDraft = block.eq;
      _eqOnDraftRaw = block.eqOnRaw;
      _isRevertingEq = shouldReapplyHardware;
    });

    if (!shouldReapplyHardware) {
      if (mounted) {
        setState(() {
          _statusMessage = 'Reverted unsaved EQ changes.';
        });
      }
      return;
    }

    try {
      await _client.previewEqInWorkingCopy(
        wireSlot: targetSlot,
        eqBlock: block.eq,
        baselinePreset: block,
        eqOnRaw: block.eqOnRaw,
        backupReceipt: _verifiedReceipt,
        backupService: _backupService,
      );
      if (!mounted) return;
      setState(() {
        _eqPreviewSentForSlot = false;
        _statusMessage =
            'Reverted Slot ${formatDisplaySlot(targetSlot)} EQ in RAM to saved flash values.';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorMessage = 'Failed to revert EQ in RAM: $e');
    } finally {
      if (mounted) {
        setState(() => _isRevertingEq = false);
      }
    }
  }

  Future<void> _confirmAndSaveEq() async {
    final block = _inspectedPreset;
    final receipt = _verifiedReceipt;
    if (!_isConnected ||
        !_hasVerifiedBackup ||
        _isBusy ||
        block == null ||
        receipt == null ||
        !_hasUnsavedEqEdits) {
      return;
    }

    _eqPreviewThrottler.cancel();
    final targetSlot = _inspectedSlotIndex;
    final nextEq = _eqDraft ?? block.eq;
    final nextEqOn = _eqOnDraftRaw ?? block.eqOnRaw;

    setState(_clearOperationFeedback);

    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => MvaveEqSaveConfirmDialog(
        wireSlot: targetSlot,
        isAlreadyActive: targetSlot == _activeSlotIndex,
        currentPreset: block,
        nextEqBlock: nextEq,
        nextEqOnRaw: nextEqOn,
        backupReceipt: receipt,
      ),
    );
    if (!mounted || confirmed != true) {
      return;
    }

    setState(() {
      _isSavingEq = true;
      _writeProgress = null;
      _clearOperationFeedback();
    });

    try {
      final result = await _client.saveEqToSlot(
        wireSlot: targetSlot,
        eqBlock: nextEq,
        eqOnRaw: nextEqOn != block.eqOnRaw ? nextEqOn : null,
        baselinePreset: block,
        backupReceipt: receipt,
        backupService: _backupService,
        onProgress: (progress) {
          if (!mounted) return;
          setState(() => _writeProgress = progress);
        },
      );
      if (!mounted) return;

      final readbackBlock = result.verifiedPreset;
      setState(() {
        _activeSlotIndex = targetSlot;
        _inspectedPreset = readbackBlock;
        _resetEqDraft(readbackBlock);
        if (result.isVerified) {
          _verifiedFlashMessage =
              'Verified on flash: Saved 9-band EQ for Slot '
              '${formatDisplaySlot(targetSlot)} '
              '(eq_on=0x${_hexByte(readbackBlock.eqOnRaw)}, '
              '0x1C15=0x${_hexByte(readbackBlock.eq.reservedByte)}) · '
              '${_formatElapsed(result.elapsed)}.';
        } else {
          _lastMismatch = result.verification;
        }
      });
    } on MvaveBackupRequiredException catch (e) {
      if (!mounted) return;
      setState(() => _errorMessage = e.message);
    } on MvaveMidiBridgeException catch (e) {
      if (!mounted) return;
      setState(() => _errorMessage = e.message);
    } catch (e) {
      if (!mounted) return;
      setState(
        () => _errorMessage =
            'Failed to save EQ to Slot ${formatDisplaySlot(targetSlot)}: $e',
      );
    } finally {
      if (mounted) {
        setState(() {
          _isSavingEq = false;
          _writeProgress = null;
        });
      }
    }
  }

  void _onUnexpectedDisconnect(String reason) {
    if (!mounted) return;
    final disconnectedPortId = _selectedPort?.id;
    _inspectToken++;
    _eqPreviewThrottler.cancel();
    _client.clearSessionBackupReceipt();
    setState(() {
      _isConnected = false;
      _isConnecting = false;
      _isSwitchingSlot = false;
      _isInspectingSlot = false;
      _isBackingUp = false;
      _isPickingWav = false;
      _isStagingWav = false;
      _isWritingSlot = false;
      _isRestoringSlot = false;
      _isSavingEq = false;
      _isRevertingEq = false;
      _cancelBackupRequested = false;
      _writeProgress = null;
      _deviceInfo = null;
      _inspectedPreset = null;
      _inspectedWaveform = null;
      _resetEqDraft(null);
      _stagedIr = null;
      _enableCabOptIn = false;
      _inspectError = null;
      _verifiedFlashMessage = null;
      _lastMismatch = null;
      _errorMessage = 'M-Vave IR Box disconnected: $reason';
      _statusMessage = null;
    });
    widget.onDisconnected?.call(
      isManual: false,
      portId: disconnectedPortId,
      reason: reason,
    );
  }

  Future<void> _refreshPorts() async {
    if (_isRefreshingPorts || _isConnecting || _isBackingUp || _isWritingSlot || _isRestoringSlot) {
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

  Future<void> _connect({bool isAutoConnect = false}) async {
    final port = _selectedPort;
    if (port == null || _isConnecting || _isConnected) {
      return;
    }

    setState(() {
      _isConnecting = true;
      _errorMessage = null;
      _statusMessage = null;
      _verifiedFlashMessage = null;
      _lastMismatch = null;
      _lastBackupElapsed = null;
    });

    try {
      // Strictly read-only connect flow: open, query (0x11), read active slot
      // (0x23), read name table (0x23), and inspect active slot raw flash (0x23).
      await _transport.open(inputPort: port, outputPort: port);
      final info = await _client.queryDevice();
      final active = await _client.readActiveSlot();
      final names = await _client.readNameTable();
      final existingReceipt = await _backupService.findLatestVerifiedBackup(
        deviceName: info.name,
      );

      MvaveBackupReceipt? registeredReceipt;
      if (existingReceipt != null && existingReceipt.isValid) {
        try {
          registeredReceipt = await _client.registerVerifiedBackup(
            Directory(existingReceipt.backupDirectoryPath),
            backupService: _backupService,
          );
        } catch (_) {
          registeredReceipt = null;
        }
      }

      if (!mounted) return;
      setState(() {
        _isConnected = true;
        _deviceInfo = info;
        _activeSlotIndex = active.wireIndex;
        _inspectedSlotIndex = active.wireIndex;
        _slotNames = names;
        _verifiedReceipt = registeredReceipt;
        _inspectedPreset = null;
        _inspectedWaveform = null;
        _stagedIr = null;
        _enableCabOptIn = false;
        _inspectError = null;
        _statusMessage = 'Connected to ${info.name} on ${port.name}.';
      });
      widget.onConnected?.call(port);

      await _inspectSlot(active.wireIndex);
    } on MvaveMidiBridgeException catch (e) {
      await _safeCloseTransport();
      if (!mounted) return;
      setState(() {
        _isConnected = false;
        _errorMessage = e.message;
      });
      if (isAutoConnect) {
        widget.onAutoConnectFailed?.call(port, e.message);
      }
    } catch (e) {
      await _safeCloseTransport();
      final msg = 'Failed to connect to M-Vave IR Box: $e';
      if (!mounted) return;
      setState(() {
        _isConnected = false;
        _errorMessage = msg;
      });
      if (isAutoConnect) {
        widget.onAutoConnectFailed?.call(port, msg);
      }
    } finally {
      if (mounted) {
        setState(() => _isConnecting = false);
      }
    }
  }

  Future<void> _disconnect({
    bool isManual = true,
    bool emitCallback = true,
    String? reason,
  }) async {
    final disconnectedPortId = _selectedPort?.id;
    _inspectToken++;
    _eqPreviewThrottler.cancel();
    _cancelBackupRequested = true;
    await _safeCloseTransport();
    _client.clearSessionBackupReceipt();
    if (!mounted) return;
    setState(() {
      _isConnected = false;
      _isSwitchingSlot = false;
      _isInspectingSlot = false;
      _isBackingUp = false;
      _isPickingWav = false;
      _isStagingWav = false;
      _isWritingSlot = false;
      _isRestoringSlot = false;
      _isSavingEq = false;
      _isRevertingEq = false;
      _cancelBackupRequested = false;
      _writeProgress = null;
      _deviceInfo = null;
      _inspectedPreset = null;
      _inspectedWaveform = null;
      _resetEqDraft(null);
      _stagedIr = null;
      _enableCabOptIn = false;
      _inspectError = null;
      _verifiedFlashMessage = null;
      _lastMismatch = null;
      _statusMessage = reason ?? 'Disconnected from M-Vave IR Box.';
    });
    if (emitCallback) {
      widget.onDisconnected?.call(
        isManual: isManual,
        portId: disconnectedPortId,
        reason: reason,
      );
    }
  }

  Future<void> _safeCloseTransport() async {
    try {
      await _transport.close();
    } catch (_) {
      // Best-effort cleanup.
    }
  }

  Future<void> _inspectSlot(int wireSlot) async {
    if (!_isConnected || _isBackingUp || _isWritingSlot || _isRestoringSlot) {
      return;
    }
    final token = ++_inspectToken;
    _eqPreviewThrottler.cancel();
    setState(() {
      _inspectedSlotIndex = wireSlot;
      _isInspectingSlot = true;
      _inspectError = null;
      _errorMessage = null;
      _stagedIr = null;
      _enableCabOptIn = false;
      _waveformDisplayMode = WaveformDisplayMode.shaped;
      _verifiedFlashMessage = null;
      _lastMismatch = null;
      _resetEqDraft(null);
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
        _resetEqDraft(block);
        _isInspectingSlot = false;
        _syncSlotNameController(block.name);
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
            'Verified 32-slot backup saved (${_formatElapsed(stopwatch.elapsed)}). '
            'Single-slot write & restore unlocked.';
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

  // -- Local WAV Staging & Tone Shaping ---------------------------------------

  Future<void> _pickAndStageWav() async {
    if (!_isConnected || !_hasVerifiedBackup || _isBusy || _inspectedPreset == null) {
      return;
    }

    String? selectedPath;
    _isPickingWav = true;
    _reportActivityIfChanged();
    try {
      if (widget.wavPickerOverride != null) {
        selectedPath = await widget.wavPickerOverride!();
      } else if (_isAndroid) {
        final picked = await _safBridge.pickAudioWavFiles(allowMultiple: false);
        selectedPath = picked.isNotEmpty ? picked.first : null;
      } else {
        final picked = await _desktopPicker.pickWavFiles(
          allowMultiple: false,
          title: 'Select IR WAV for Slot ${formatDisplaySlot(_inspectedSlotIndex)}',
        );
        selectedPath = picked.isNotEmpty ? picked.first : null;
      }
    } on DesktopPickerException catch (e) {
      if (!mounted) return;
      setState(() => _errorMessage = e.message);
      return;
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorMessage = 'Could not open WAV picker: $e');
      return;
    } finally {
      _isPickingWav = false;
      _reportActivityIfChanged();
    }

    if (!mounted || selectedPath == null || selectedPath.trim().isEmpty) {
      return;
    }
    await _stageWavPath(selectedPath.trim());
  }

  void _handleDroppedPaths(List<String> paths) {
    if (!mounted || paths.isEmpty) {
      return;
    }
    if (ModalRoute.of(context)?.isCurrent == false) {
      return;
    }
    if (!_isConnected) {
      setState(() => _statusMessage = 'Connect to an M-Vave IR Box before dropping a WAV file.');
      return;
    }
    if (!_hasVerifiedBackup) {
      setState(
        () => _errorMessage =
            'Create a verified 32-slot backup before staging or writing a WAV.',
      );
      return;
    }
    if (_isBusy || _inspectedPreset == null) {
      return;
    }
    if (paths.length > 1) {
      setState(
        () => _errorMessage =
            'Drop a single .wav file to stage into Slot '
            '${formatDisplaySlot(_inspectedSlotIndex)} (received ${paths.length} items).',
      );
      return;
    }

    final target = paths.first.trim();
    if (!target.toLowerCase().endsWith('.wav')) {
      setState(
        () => _errorMessage =
            'Only .wav files can be staged into an M-Vave slot.',
      );
      return;
    }
    unawaited(_stageWavPath(target));
  }

  Future<void> _stageWavPath(String filePath) async {
    if (!mounted) return;
    setState(() {
      _isStagingWav = true;
      _errorMessage = null;
      _verifiedFlashMessage = null;
      _lastMismatch = null;
    });

    try {
      final file = File(filePath);
      if (!await file.exists()) {
        throw const FileSystemException('Selected WAV file does not exist.');
      }
      final bytes = await file.readAsBytes();
      final sourceAudio = _wavDecoder.decode(bytes);
      final targetRate = DeviceProfile.mvaveIrBox.sampleRate;
      final resampled = _resampler.resample(
        sourceAudio.samples,
        inputSampleRate: sourceAudio.sampleRate,
        targetSampleRate: targetRate,
      );
      final wasResampled = sourceAudio.sampleRate != targetRate;
      final rawPreview = WaveformPreview.build(
        sourceAudio.samples,
        sampleRate: sourceAudio.sampleRate,
      );
      final shapedSamples = _previewProcessor.shapeAndNormalizeSamples(
        resampled,
        options: _effectiveDspOptions(),
      );
      final shapedPreview = WaveformPreview.build(
        shapedSamples,
        sampleRate: targetRate,
      );
      final fileName = IrSlot.extractBaseName(filePath);

      if (!mounted) return;
      setState(() {
        _stagedIr = _StagedMvaveIr(
          sourceFilePath: filePath,
          sourceFileName: fileName,
          sourceAudio: sourceAudio,
          resampledSamples: resampled,
          wasResampled: wasResampled,
          rawPreview: rawPreview,
          shapedSamples: shapedSamples,
          shapedPreview: shapedPreview,
        );
        _waveformDisplayMode = WaveformDisplayMode.shaped;
        _statusMessage =
            'Staged "$fileName" locally for Slot ${formatDisplaySlot(_inspectedSlotIndex)} '
            '(not yet written to pedal).';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorMessage = 'Could not load WAV "$filePath": $e');
    } finally {
      if (mounted) {
        setState(() => _isStagingWav = false);
      }
    }
  }

  void _recomputeStagedShaping() {
    final staged = _stagedIr;
    if (staged == null) return;
    try {
      final shapedSamples = _previewProcessor.shapeAndNormalizeSamples(
        staged.resampledSamples,
        options: _effectiveDspOptions(),
      );
      final shapedPreview = WaveformPreview.build(
        shapedSamples,
        sampleRate: DeviceProfile.mvaveIrBox.sampleRate,
      );
      setState(() {
        _stagedIr = _StagedMvaveIr(
          sourceFilePath: staged.sourceFilePath,
          sourceFileName: staged.sourceFileName,
          sourceAudio: staged.sourceAudio,
          resampledSamples: staged.resampledSamples,
          wasResampled: staged.wasResampled,
          rawPreview: staged.rawPreview,
          shapedSamples: shapedSamples,
          shapedPreview: shapedPreview,
        );
      });
    } catch (_) {
      // Retain previous valid preview on transient invalid options.
    }
  }

  void _clearOperationFeedback() {
    _verifiedFlashMessage = null;
    _lastMismatch = null;
    _errorMessage = null;
    _statusMessage = null;
  }

  void _discardStaged() {
    setState(() {
      _stagedIr = null;
      _waveformDisplayMode = WaveformDisplayMode.shaped;
      _statusMessage = 'Discarded staged WAV.';
    });
  }

  // -- Backup-Gated Single-Slot Write & Verify --------------------------------

  Future<void> _confirmAndWriteSlot() async {
    final block = _inspectedPreset;
    final staged = _stagedIr;
    final receipt = _verifiedReceipt;
    if (!_isConnected ||
        !_hasVerifiedBackup ||
        _isBusy ||
        block == null ||
        staged == null ||
        receipt == null) {
      return;
    }

    final enteredName = _slotNameController.text;
    final nameErr = _validateSlotName(enteredName);
    if (nameErr != null) {
      setState(() => _slotNameError = nameErr);
      return;
    }

    final cabOnOverride =
        (block.cabOnRaw == 0x00 && _enableCabOptIn) ? 1 : null;
    final options = _effectiveDspOptions();
    final targetSlot = _inspectedSlotIndex;

    // Clear any stale feedback/mismatch banner from a previous operation
    // immediately so an old "Verified on flash" banner never lingers behind
    // the confirmation dialog or while a new write is in progress.
    setState(_clearOperationFeedback);

    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => MvaveWriteConfirmDialog(
        wireSlot: targetSlot,
        isAlreadyActive: targetSlot == _activeSlotIndex,
        currentPreset: block,
        targetName: enteredName,
        cabOnRawOverride: cabOnOverride,
        sourceFileName: staged.sourceFileName,
        sourceSampleRate: staged.sourceAudio.sampleRate,
        sourceBitDepth: staged.sourceAudio.originalBitDepth,
        sourceChannels: staged.sourceAudio.originalChannels,
        wasResampled: staged.wasResampled,
        peakDbFsText: staged.shapedPreview.stats.formatPeakDbFs(),
        options: options,
        backupReceipt: receipt,
      ),
    );
    if (!mounted || confirmed != true) {
      return;
    }

    setState(() {
      _isWritingSlot = true;
      _writeProgress = null;
      _clearOperationFeedback();
    });

    try {
      final result = await _client.uploadIrAndSave(
        wireSlot: targetSlot,
        normalizedSamples: staged.shapedSamples,
        // Pass null when unchanged to preserve raw 17-byte field verbatim.
        name: enteredName == block.name ? null : enteredName,
        cabOnRawOverride: cabOnOverride,
        baselinePreset: block,
        backupReceipt: receipt,
        backupService: _backupService,
        onProgress: (progress) {
          if (!mounted) return;
          setState(() => _writeProgress = progress);
        },
      );
      if (!mounted) return;

      final readbackBlock = result.verifiedPreset;
      final readbackSamples = readbackBlock.extractIrSamplesNormalized();
      final readbackWaveform = WaveformPreview.build(
        readbackSamples,
        sampleRate: MvavePresetLayout.irSampleRate,
      );
      final updatedNames = List<String?>.from(_slotNames);
      updatedNames[targetSlot] =
          readbackBlock.name.isEmpty ? null : readbackBlock.name;

      setState(() {
        _activeSlotIndex = targetSlot;
        _slotNames = List<String?>.unmodifiable(updatedNames);
        _inspectedPreset = readbackBlock;
        _inspectedWaveform = readbackWaveform;
        _resetEqDraft(readbackBlock);
        _syncSlotNameController(readbackBlock.name);
        _enableCabOptIn = false;
        if (result.isVerified) {
          _stagedIr = null;
          _waveformDisplayMode = WaveformDisplayMode.shaped;
          _verifiedFlashMessage =
              'Verified on flash: Slot ${formatDisplaySlot(targetSlot)} '
              '("${readbackBlock.name}") · ${result.verification.passedRegions.length} '
              'regions matched (${_formatElapsed(result.elapsed)}).';
        } else {
          _lastMismatch = result.verification;
        }
      });
    } on MvaveBackupRequiredException catch (e) {
      if (!mounted) return;
      setState(() => _errorMessage = e.message);
    } on MvaveMidiBridgeException catch (e) {
      if (!mounted) return;
      setState(() => _errorMessage = e.message);
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorMessage = 'Failed to write Slot ${formatDisplaySlot(targetSlot)}: $e');
    } finally {
      if (mounted) {
        setState(() {
          _isWritingSlot = false;
          _writeProgress = null;
        });
      }
    }
  }

  // -- Single-Slot Restore from Verified Backup -------------------------------

  Future<void> _confirmAndRestoreSlot() async {
    final block = _inspectedPreset;
    final receipt = _verifiedReceipt;
    if (!_isConnected || !_hasVerifiedBackup || _isBusy || block == null || receipt == null) {
      return;
    }

    final targetSlot = _inspectedSlotIndex;

    // Clear any stale feedback/mismatch banner from a previous operation
    // immediately before backup verification, dialog confirmation, and restore.
    setState(_clearOperationFeedback);

    final LoadedMvaveBackupSlot backupSlot;
    try {
      backupSlot = await _backupService.readVerifiedSlot(
        Directory(receipt.backupDirectoryPath),
        targetSlot,
        validatePresetMagic: true,
      );
    } catch (e) {
      if (!mounted) return;
      setState(
        () => _errorMessage =
            'Backup verification failed for Slot ${formatDisplaySlot(targetSlot)}: $e',
      );
      return;
    }

    if (!mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => MvaveRestoreConfirmDialog(
        wireSlot: targetSlot,
        isAlreadyActive: targetSlot == _activeSlotIndex,
        currentPreset: block,
        backupSlot: backupSlot,
      ),
    );
    if (!mounted || confirmed != true) {
      return;
    }

    setState(() {
      _isRestoringSlot = true;
      _writeProgress = null;
      _clearOperationFeedback();
    });

    try {
      final result = await _client.restoreSlotFromBackup(
        wireSlot: targetSlot,
        backupDirectory: Directory(receipt.backupDirectoryPath),
        backupReceipt: receipt,
        backupService: _backupService,
        onProgress: (progress) {
          if (!mounted) return;
          setState(() => _writeProgress = progress);
        },
      );
      if (!mounted) return;

      final readbackBlock = result.verifiedPreset;
      final readbackSamples = readbackBlock.extractIrSamplesNormalized();
      final readbackWaveform = WaveformPreview.build(
        readbackSamples,
        sampleRate: MvavePresetLayout.irSampleRate,
      );
      final updatedNames = List<String?>.from(_slotNames);
      updatedNames[targetSlot] =
          readbackBlock.name.isEmpty ? null : readbackBlock.name;

      setState(() {
        _activeSlotIndex = targetSlot;
        _slotNames = List<String?>.unmodifiable(updatedNames);
        _inspectedPreset = readbackBlock;
        _inspectedWaveform = readbackWaveform;
        _resetEqDraft(readbackBlock);
        _syncSlotNameController(readbackBlock.name);
        _stagedIr = null;
        _enableCabOptIn = false;
        _waveformDisplayMode = WaveformDisplayMode.shaped;
        if (result.isVerified) {
          _verifiedFlashMessage =
              'Verified on flash: Restored Slot ${formatDisplaySlot(targetSlot)} '
              '("${readbackBlock.name}", cab_on=0x${_hexByte(readbackBlock.cabOnRaw)}) '
              'from backup (${_formatElapsed(result.elapsed)}).';
        } else {
          _lastMismatch = result.verification;
        }
      });
    } on MvaveBackupRequiredException catch (e) {
      if (!mounted) return;
      setState(() => _errorMessage = e.message);
    } on MvaveMidiBridgeException catch (e) {
      if (!mounted) return;
      setState(() => _errorMessage = e.message);
    } catch (e) {
      if (!mounted) return;
      setState(
        () => _errorMessage =
            'Failed to restore Slot ${formatDisplaySlot(targetSlot)}: $e',
      );
    } finally {
      if (mounted) {
        setState(() {
          _isRestoringSlot = false;
          _writeProgress = null;
        });
      }
    }
  }

  static String _hexByte(int raw) =>
      (raw & 0xFF).toRadixString(16).toUpperCase().padLeft(2, '0');

  static String _formatCabOnRaw(int raw) {
    return switch (raw) {
      1 => 'On (1)',
      0 => 'Off (0)',
      0xFF => 'Factory (0xFF)',
      _ => 'Raw (0x${_hexByte(raw)})',
    };
  }

  static String _formatEqOnRaw(int raw) {
    return switch (raw) {
      1 => 'On (1)',
      0 => 'Off (0)',
      _ => 'Raw (0x${_hexByte(raw)})',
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
    final name = _stagedIr != null
        ? _stagedIr!.sourceFileName
        : (block != null && block.name.isNotEmpty
            ? block.name
            : _displayNameForSlot(_inspectedSlotIndex));
    return IrSlot(
      slotNumber: _inspectedSlotIndex + 1,
      displayName: name,
      status: _inspectError != null
          ? SlotStatus.corrupt
          : (_stagedIr != null ? SlotStatus.pendingConvert : SlotStatus.onPedal),
      errorMessage: _inspectError,
    );
  }

  @override
  Widget build(BuildContext context) {
    _reportActivityIfChanged();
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
                  key: const ValueKey<String>('mvave_backup_gate_banner'),
                  icon: Icons.shield_outlined,
                  color: scheme.primary,
                  title: 'Backup-Gated Safe Write Mode (5C-2B)',
                  detail:
                      'Create a verified 32-slot backup before writing to this '
                      'pedal. Every Save performs raw-flash read-back verification.',
                ),
            ],
          );
        }

        final connectionBar = _buildConnectionBar(theme, scheme);
        final summaryCard = _buildDeviceSummaryCard(theme, scheme);
        final feedback = _buildFeedbackBanners(theme, scheme);
        final dspBar = DspControlBar(
          options: _dspOptions,
          fadeOutEnabled: _fadeOutEnabled,
          fadeOutSamples: _fadeOutSamples,
          isBusy: _isBusy,
          isDesktop: !_isAndroid,
          showImportActions: false,
          targetSampleRate: DeviceProfile.mvaveIrBox.sampleRate,
          onOptionsChanged: (next) {
            setState(() => _dspOptions = next);
            _recomputeStagedShaping();
          },
          onFadeOutEnabledChanged: (enabled) {
            setState(() => _fadeOutEnabled = enabled);
            _recomputeStagedShaping();
          },
          onFadeOutSamplesChanged: (samples) {
            setState(() => _fadeOutSamples = samples);
            _recomputeStagedShaping();
          },
        );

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
                  ],
                ),
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(left: 16),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      SizedBox(
                        width: 340,
                        child: Padding(
                          padding: const EdgeInsets.only(bottom: 16),
                          child: _buildSlotListContainer(theme, scheme),
                        ),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Scrollbar(
                          controller: _inspectorScrollController,
                          thumbVisibility: true,
                          child: ScrollConfiguration(
                            behavior: ScrollConfiguration.of(context).copyWith(
                              scrollbars: false,
                            ),
                            child: SingleChildScrollView(
                              key: const ValueKey<String>(
                                'mvave_inspector_scroll_view',
                              ),
                              controller: _inspectorScrollController,
                              primary: false,
                              padding: const EdgeInsets.fromLTRB(0, 0, 16, 24),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                mainAxisSize: MainAxisSize.min,
                                children: <Widget>[
                                  Semantics(
                                    container: true,
                                    child: summaryCard,
                                  ),
                                  const SizedBox(height: 8),
                                  Semantics(
                                    container: true,
                                    child: ClipRRect(
                                      borderRadius: BorderRadius.circular(12),
                                      child: dspBar,
                                    ),
                                  ),
                                  const SizedBox(height: 10),
                                  Semantics(
                                    container: true,
                                    child: _buildInspectorPanel(
                                      theme,
                                      scheme,
                                      compact: false,
                                    ),
                                  ),
                                ],
                              ),
                            ),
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
        // Place the inspected slot waveform and action bar right beneath the
        // summary card so Load WAV / Write / Restore are immediately reachable.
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
                    const SizedBox(height: 8),
                    _buildInspectorPanel(theme, scheme, compact: true),
                    const SizedBox(height: 8),
                  ],
                ),
              ),
            ),
            SliverToBoxAdapter(child: dspBar),
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
              sliver: SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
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
          if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android)
            OutlinedButton.icon(
              key: const ValueKey<String>('mvave_ble_probe_button'),
              onPressed: _isBusy ? null : _openBleProbeDialog,
              icon: const Icon(Icons.bluetooth_searching, size: 17),
              label: const Text('BLE Probe (Read-Only)'),
            ),
          OutlinedButton.icon(
            key: const ValueKey<String>('mvave_read_benchmark_button'),
            onPressed: (!_isConnected || _isBusy || _hasUnsavedEqEdits)
                ? null
                : _openReadBenchmarkDialog,
            icon: const Icon(Icons.speed, size: 17),
            label: const Text('Read Benchmark'),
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
                    ? () => _disconnect(isManual: true)
                    : (_selectedPort != null ? () => _connect() : null)),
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

  Future<void> _openBleProbeDialog() async {
    if (_isBusy) {
      return;
    }
    setState(() {
      _isProbingBle = true;
    });
    _reportActivityIfChanged();
    try {
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (context) => MvaveBleProbeDialog(
          logger: _logger,
        ),
      );
    } finally {
      if (mounted) {
        setState(() {
          _isProbingBle = false;
        });
        _reportActivityIfChanged();
      }
    }
  }

  Future<void> _openReadBenchmarkDialog() async {
    if (!_isConnected || _isBusy || _hasUnsavedEqEdits) {
      return;
    }
    setState(() {
      _isBenchmarking = true;
    });
    _reportActivityIfChanged();
    try {
      final benchmark = MvaveReadBenchmark(
        transport: _transport,
        client: _client,
        logger: _logger,
      );
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (context) => MvaveReadBenchmarkDialog(
          onRun: ({onProgress}) => benchmark.run(
            wireSlot: _inspectedSlotIndex,
            deviceName: _deviceInfo?.name,
            onProgress: onProgress,
          ),
        ),
      );
    } finally {
      if (mounted) {
        setState(() {
          _isBenchmarking = false;
        });
      } else {
        _isBenchmarking = false;
      }
      _reportActivityIfChanged();
    }
  }

  Widget _buildFeedbackBanners(ThemeData theme, ColorScheme scheme) {
    final mismatch = _lastMismatch;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        if (_verifiedFlashMessage != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: _buildDismissableBanner(
              key: const ValueKey<String>('mvave_verified_flash_banner'),
              icon: Icons.verified_outlined,
              color: const Color(0xFF4ADE80),
              message: _verifiedFlashMessage!,
              onDismiss: () => setState(() => _verifiedFlashMessage = null),
            ),
          ),
        if (mismatch != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Container(
              key: const ValueKey<String>('mvave_mismatch_banner'),
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: scheme.error.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: scheme.error.withValues(alpha: 0.65)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Icon(Icons.warning_amber_rounded, color: scheme.error, size: 18),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          mismatch.describeSummary(),
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.error,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: 'Dismiss',
                        visualDensity: VisualDensity.compact,
                        onPressed: () => setState(() => _lastMismatch = null),
                        icon: Icon(Icons.close, size: 16, color: scheme.error),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  OutlinedButton.icon(
                    key: const ValueKey<String>('mvave_mismatch_restore_button'),
                    onPressed: (_isBusy || !_hasVerifiedBackup)
                        ? null
                        : _confirmAndRestoreSlot,
                    icon: const Icon(Icons.restore, size: 16),
                    label: const Text('Restore from Backup'),
                  ),
                ],
              ),
            ),
          ),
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
    final hasBackup = _hasVerifiedBackup;
    final backupProgress = _backupTotalSlots > 0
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
                  if (hasBackup)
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
                            _lastBackupElapsed != null
                                ? '32 slots · CRC32 verified (${_formatElapsed(_lastBackupElapsed!)})'
                                : '32 slots · CRC32 verified',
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
            key: const ValueKey<String>('mvave_backup_gate_banner'),
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: hasBackup
                  ? const Color(0x1F22C55E)
                  : const Color(0x1FF59E0B),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: hasBackup
                    ? const Color(0x6622C55E)
                    : const Color(0x66F59E0B),
              ),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Icon(
                  hasBackup ? Icons.verified_user_outlined : Icons.shield_outlined,
                  size: 16,
                  color: hasBackup
                      ? const Color(0xFF4ADE80)
                      : const Color(0xFFFBBF24),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    hasBackup
                        ? 'Verified backup active — single-slot IR write (with '
                            'raw-flash verification) and single-slot Restore unlocked.'
                        : 'Create a verified 32-slot backup before writing to this pedal.',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: hasBackup
                          ? const Color(0xFFBBF7D0)
                          : const Color(0xFFFDE68A),
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (_isBackingUp) ...<Widget>[
            const SizedBox(height: 10),
            LinearProgressIndicator(value: backupProgress, minHeight: 5),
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
            child: Wrap(
              spacing: 8,
              runSpacing: 2,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                Text(
                  'PRESET SLOTS (01–32)',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                    letterSpacing: 0.7,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                Text(
                  'Tap to inspect',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant.withValues(alpha: 0.8),
                  ),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: Scrollbar(
              controller: _slotListScrollController,
              thumbVisibility: true,
              child: ScrollConfiguration(
                behavior: ScrollConfiguration.of(context).copyWith(
                  scrollbars: false,
                ),
                child: ListView.builder(
                  key: const ValueKey<String>('mvave_slots_list'),
                  controller: _slotListScrollController,
                  primary: false,
                  padding: const EdgeInsets.all(8),
                  itemCount: MvavePresetLayout.slotCount,
                  itemBuilder: (context, index) =>
                      _buildSlotRow(theme, scheme, index),
                ),
              ),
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
          onTap: (_isBackingUp || _isWritingSlot || _isRestoringSlot)
              ? null
              : () => _inspectSlot(index),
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
    final staged = _stagedIr;
    final hasBackup = _hasVerifiedBackup;
    final writeProgress = _writeProgress;

    final canLoadWav =
        _isConnected && hasBackup && !_isBusy && block != null;
    final canWrite =
        canLoadWav && staged != null && _slotNameError == null;
    final canRestore =
        _isConnected && hasBackup && !_isBusy && block != null;

    final waveformWidget = IrWaveformPreview(
      slot: _buildInspectedIrSlot(),
      shapedPreview: staged != null ? staged.shapedPreview : _inspectedWaveform,
      rawPreview: staged?.rawPreview,
      displayMode: _waveformDisplayMode,
      onDisplayModeChanged: staged != null
          ? (mode) => setState(() => _waveformDisplayMode = mode)
          : null,
      isLoading: _isInspectingSlot || _isStagingWav,
      unavailableReason: _inspectError,
      toneShapingActive: !_dspOptions.toneShaping.isBypassed,
      sourceSummary: staged != null
          ? 'Staged: ${staged.sourceFileName} · 44.1 kHz · 24-bit Mono · 2,048 smp'
          : 'Raw flash · 44.1 kHz · 24-bit Mono · 2,048 smp',
      compact: compact,
      isExpanded: true,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        if (compact)
          waveformWidget
        else
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 175),
            child: waveformWidget,
          ),
        const SizedBox(height: 8),
        if (writeProgress != null) ...<Widget>[
          Container(
            key: const ValueKey<String>('mvave_write_progress_card'),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: scheme.primary.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: scheme.primary.withValues(alpha: 0.5)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Text(
                  writeProgress.message,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.primary,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 6),
                LinearProgressIndicator(
                  value: writeProgress.totalChunks > 0
                      ? writeProgress.completedChunks / writeProgress.totalChunks
                      : null,
                  minHeight: 5,
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
        ],
        if (block != null) ...<Widget>[
          Container(
            key: const ValueKey<String>('mvave_slot_actions_bar'),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: const Color(0xFF141821),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: scheme.outlineVariant.withValues(alpha: 0.38),
              ),
            ),
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              children: <Widget>[
                OutlinedButton.icon(
                  key: const ValueKey<String>('mvave_load_wav_button'),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: canLoadWav ? _pickAndStageWav : null,
                  icon: const Icon(Icons.audio_file_outlined, size: 16),
                  label: const Text('Load WAV...'),
                ),
                FilledButton.icon(
                  key: const ValueKey<String>('mvave_write_slot_button'),
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: canWrite ? _confirmAndWriteSlot : null,
                  icon: const Icon(Icons.upload_file_outlined, size: 16),
                  label: Text(
                    _isWritingSlot ? 'Writing & Verifying...' : 'Write to Slot',
                  ),
                ),
                OutlinedButton.icon(
                  key: const ValueKey<String>('mvave_restore_slot_button'),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: canRestore ? _confirmAndRestoreSlot : null,
                  icon: const Icon(Icons.restore, size: 16),
                  label: Text(
                    _isRestoringSlot
                        ? 'Restoring & Verifying...'
                        : 'Restore Slot from Backup...',
                  ),
                ),
                if (staged != null)
                  TextButton.icon(
                    key: const ValueKey<String>('mvave_discard_staged_button'),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: _isBusy ? null : _discardStaged,
                    icon: const Icon(Icons.close, size: 16),
                    label: const Text('Discard Staged'),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 8),
        ],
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
              Wrap(
                spacing: 8,
                runSpacing: 4,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  Text(
                    'SLOT $slotLabel INSPECTOR',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      letterSpacing: 0.7,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  if (staged != null)
                    Container(
                      key: const ValueKey<String>('mvave_staged_badge'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0x2638BDF8),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(color: const Color(0x8038BDF8)),
                      ),
                      child: Text(
                        'Staged (not yet written)',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: const Color(0xFF38BDF8),
                          fontWeight: FontWeight.w700,
                          fontSize: 10,
                        ),
                      ),
                    ),
                ],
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
                if (block.cabOnRaw == 0x00) ...<Widget>[
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0x1FF59E0B),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: const Color(0x66F59E0B)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          'Warning: cab_on is currently 0x00 (disabled).',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: const Color(0xFFFDE68A),
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Material(
                          type: MaterialType.transparency,
                          child: CheckboxListTile(
                            key: const ValueKey<String>('mvave_enable_cab_opt_in'),
                            value: _enableCabOptIn,
                            onChanged: _isBusy
                                ? null
                                : (checked) => setState(
                                      () => _enableCabOptIn = checked ?? false,
                                    ),
                            contentPadding: EdgeInsets.zero,
                            dense: true,
                            controlAffinity: ListTileControlAffinity.leading,
                            title: Text(
                              'Enable CAB (set cab_on = 1)',
                              style: theme.textTheme.bodySmall,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey<String>('mvave_slot_name_field'),
                  controller: _slotNameController,
                  enabled: hasBackup && !_isBusy,
                  decoration: InputDecoration(
                    labelText: 'Slot Name (1–16 printable ASCII)',
                    isDense: true,
                    border: const OutlineInputBorder(),
                    errorText: _slotNameError,
                    errorMaxLines: 2,
                    errorStyle: const TextStyle(fontSize: 11),
                    counterText:
                        '${_slotNameController.text.length}/${MvavePresetLayout.nameMaxChars}',
                  ),
                  onChanged: (val) => setState(() {
                    _slotNameError = _validateSlotName(val);
                  }),
                ),
                if (_slotNameError != null)
                  SizedBox(
                    height: 0,
                    key: const ValueKey<String>('mvave_slot_name_error'),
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
                child: FilledButton.tonalIcon(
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
        if (block != null) ...<Widget>[
          const SizedBox(height: 10),
          MvaveEqEditor(
            eqBlock: _eqDraft ?? block.eq,
            eqOnRaw: _eqOnDraftRaw ?? block.eqOnRaw,
            selectedBandIndex: _selectedEqBandIndex,
            livePreviewEnabled: _eqLivePreviewEnabled,
            hasVerifiedBackup: hasBackup,
            hasUnsavedChanges: _hasUnsavedEqEdits,
            isBusy: _isBusy,
            isSaving: _isSavingEq,
            onSelectedBandChanged: (index) {
              setState(() => _selectedEqBandIndex = index);
            },
            onBandChanged: _onEqBandChanged,
            onGlobalEqEnabledChanged: _onGlobalEqEnabledChanged,
            onLivePreviewChanged: _onLivePreviewChanged,
            onRevert: _revertEqDraft,
            onSave: _confirmAndSaveEq,
          ),
        ],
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
