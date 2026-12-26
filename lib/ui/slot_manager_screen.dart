import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../core/app_info.dart';
import '../dsp/ir_processor.dart';
import '../dsp/resampler.dart';
import '../dsp/wav_codec.dart';
import '../dsp/waveform_preview.dart';
import '../midi/method_channel_mvave_transport.dart';
import '../midi/midi_transport.dart';
import '../models/device_profile.dart';
import '../models/ir_slot.dart';
import '../services/desktop_picker_service.dart';
import '../services/device_connection_coordinator.dart';
import '../services/diagnostic_logger.dart';
import '../services/file_drop_service.dart';
import '../services/mvave_backup_service.dart';
import '../services/rig_bank_service.dart';
import '../services/saf_bridge.dart';
import '../services/usb_drive_service.dart';
import 'about_dialog.dart';
import 'device_conflict_dialog.dart';
import 'mvave_manager_view.dart';
import 'rig_bank_dialog.dart';
import 'sonicir_restore_dialog.dart';
import 'sync_preview_dialog.dart';
import 'widgets/dsp_control_bar.dart';
import 'widgets/ir_waveform_preview.dart';
import 'widgets/slot_tile.dart';

/// Injectable filesystem check resolving whether [path] refers to a directory.
typedef DirectoryCheck = Future<bool> Function(String path);

/// Main desktop studio workspace for inspecting, configuring, reordering, and
/// syncing Sonicake SonicIR 11-slot Impulse Response banks.
class SlotManagerScreen extends StatefulWidget {
  const SlotManagerScreen({
    super.key,
    this.driveService,
    this.rigBankService,
    this.fileDropService,
    this.directoryCheckOverride,
    this.logger,
    this.logExportDirectoryOverride,
    this.enableDrivePolling = true,
    this.isAndroidOverride,
    this.mvaveTransportFactory,
    this.mvaveClientFactory,
    this.mvaveBackupService,
    this.mvaveBackupBaseDirectoryOverride,
    this.midiPortEnumerator,
    this.deviceCoordinator,
  });

  final UsbDriveService? driveService;
  final RigBankService? rigBankService;
  final FileDropService? fileDropService;
  final DirectoryCheck? directoryCheckOverride;
  final DiagnosticLogger? logger;
  final Directory? logExportDirectoryOverride;
  final bool enableDrivePolling;
  final bool? isAndroidOverride;
  final MvaveTransportFactory? mvaveTransportFactory;
  final MvaveClientFactory? mvaveClientFactory;
  final MvaveBackupService? mvaveBackupService;
  final Directory? mvaveBackupBaseDirectoryOverride;
  final MidiPortEnumerator? midiPortEnumerator;
  final DeviceConnectionCoordinator? deviceCoordinator;

  @override
  State<SlotManagerScreen> createState() => _SlotManagerScreenState();
}

class _SlotManagerScreenState extends State<SlotManagerScreen>
    with WidgetsBindingObserver {
  static const Duration _drivePollInterval = Duration(seconds: 2);

  late final DiagnosticLogger _logger;
  late final UsbDriveService _driveService;
  late final RigBankService _rigBankService;
  late final DeviceConnectionCoordinator _coordinator;
  late final DirectoryCheck _directoryCheck;
  late final TextEditingController _pathController;
  FileDropService? _fileDropService;
  StreamSubscription<List<String>>? _fileDropSubscription;
  bool _ownsFileDropService = false;
  bool _isHandlingDrop = false;
  bool _isPickerActive = false;
  bool _isAppActive = true;
  bool _isConflictDialogOpen = false;
  bool _didInitDeps = false;
  bool _pendingManualRescan = false;
  bool _hasClearedOnPedalSlot = false;
  bool _mvaveIsBusy = false;
  bool _mvaveHasUnsavedEdits = false;
  MidiPortInfo? _mvaveAutoConnectPort;
  int _mvaveAutoConnectRequestId = 0;
  int _mvaveDisconnectRequestId = 0;
  Timer? _drivePollTimer;

  final GlobalKey _dspControlBarKey = GlobalKey();
  DeviceProfile _selectedProfile = DeviceProfile.defaultProfile;
  List<DetectedDrive> _detectedDrives = const <DetectedDrive>[];
  String? _selectedDrivePath;
  SafTreeInfo? _savedSafTree;
  int _driveStateEpoch = 0;

  late List<IrSlot> _slots;
  List<String> _displacedRootWavs = const <String>[];
  List<String> _corruptFiles = const <String>[];
  List<String> _foundIndexFiles = const <String>[];

  IrProcessingOptions _dspOptions = const IrProcessingOptions();
  bool _fadeOutEnabled = true;
  int _fadeOutSamples = 48;

  // Selected slot & cached IR waveform preview state.
  static const WavDecoder _previewDecoder = WavDecoder();
  static const WindowedSincResampler _previewResampler =
      WindowedSincResampler();
  late final IrProcessor _previewProcessor = IrProcessor(
    logger: DiagnosticLogger(capacity: 1),
  );
  int _selectedSlotIndex = 0;
  WaveformDisplayMode _waveformDisplayMode = WaveformDisplayMode.shaped;
  bool _compactWaveformExpanded = true;
  int _waveformLoadToken = 0;
  String? _cachedWaveformSourceKey;
  WavAudio? _cachedRawAudio;
  Float64List? _cachedResampledSamples;
  int? _cachedResampledRate;
  WaveformPreviewData? _shapedWaveformPreview;
  WaveformPreviewData? _rawWaveformPreview;
  bool _isLoadingWaveform = false;
  String? _waveformUnavailableReason;
  String? _waveformSourceSummary;

  bool _isDetectingDrives = false;
  bool _isPollingDrives = false;
  bool _isScanning = false;
  bool _isPreparingSync = false;
  bool _isSyncing = false;
  bool _isRestoring = false;
  String? _syncProgressMessage;
  double? _syncProgressValue;
  String? _statusBannerMessage;
  String? _errorBannerMessage;
  SyncResult? _lastSyncResult;

  bool get _isBusy =>
      _isScanning || _isPreparingSync || _isSyncing || _isRestoring;

  bool get _hasSonicIrUnsavedEdits =>
      _hasClearedOnPedalSlot ||
      _slots.any(
        (s) =>
            s.status == SlotStatus.pendingConvert ||
            s.status == SlotStatus.renamed,
      );

  bool get _isAndroid => widget.isAndroidOverride ?? _driveService.isAndroid;

  bool get _isDesktop => !_isAndroid && _driveService.desktopPicker.isSupported;

  static Future<List<MidiPortInfo>> _defaultMidiPortEnumerator() {
    if (Platform.environment.containsKey('FLUTTER_TEST')) {
      return Future<List<MidiPortInfo>>.value(const <MidiPortInfo>[]);
    }
    return MethodChannelMvaveTransport.probePorts();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _logger = widget.logger ?? DiagnosticLogger.instance;
    _driveService = widget.driveService ??
        UsbDriveService(
          logger: _logger,
          isAndroidOverride: widget.isAndroidOverride,
        );
    _rigBankService = widget.rigBankService ??
        RigBankService(
          logger: _logger,
          safBridge: _driveService.safBridge,
        );
    _coordinator = widget.deviceCoordinator ??
        DeviceConnectionCoordinator(
          scanUsbDrives: _driveService.detectUsbDrives,
          readSavedSafTree: _isAndroid ? _driveService.getSavedSafTree : null,
          enumerateMidiPorts:
              widget.midiPortEnumerator ?? _defaultMidiPortEnumerator,
          logger: _logger,
        );
    _directoryCheck =
        widget.directoryCheckOverride ?? FileSystemEntity.isDirectory;
    _pathController = TextEditingController();
    _slots = _createEmptySlots(_selectedProfile.slotCount);
    if (_isDesktop) {
      _ownsFileDropService = widget.fileDropService == null;
      _fileDropService =
          widget.fileDropService ?? FileDropService(logger: _logger);
      _fileDropSubscription = _fileDropService!.listen((paths) {
        unawaited(_handleDroppedPaths(paths));
      });
    }
    _logger.info(
      LogCategory.app,
      '${AppInfo.appName} v${AppInfo.appVersion} ready on '
      '${Platform.operatingSystem} (profile: ${_selectedProfile.name}).',
    );
    _refreshDrives();
    if (widget.enableDrivePolling) {
      _drivePollTimer = Timer.periodic(
        _drivePollInterval,
        (_) {
          if (_isAppActive) {
            unawaited(_refreshDrives(isBackgroundPoll: true));
          }
        },
      );
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _didInitDeps = true;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final resumed = state == AppLifecycleState.resumed;
    if (_isAppActive == resumed) {
      return;
    }
    _isAppActive = resumed;
    if (resumed && mounted) {
      unawaited(_refreshDrives(isBackgroundPoll: true));
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _drivePollTimer?.cancel();
    _fileDropSubscription?.cancel();
    _fileDropSubscription = null;
    if (_ownsFileDropService) {
      _fileDropService?.dispose();
    }
    _pathController.dispose();
    super.dispose();
  }

  List<IrSlot> _createEmptySlots(int count) {
    return List<IrSlot>.generate(count, (i) => IrSlot.empty(i + 1));
  }

  IrProcessingOptions _effectiveDspOptions() {
    return _dspOptions.copyWith(
      targetSampleRate: _selectedProfile.sampleRate,
      targetLengthSamples: _selectedProfile.sampleLength,
      fadeOutSamples: _fadeOutEnabled ? _fadeOutSamples : 0,
    );
  }

  static String _formatKhz(int sampleRate) {
    final khz = sampleRate / 1000.0;
    if ((khz - khz.roundToDouble()).abs() < 0.01) {
      return '${khz.round()} kHz';
    }
    return '${khz.toStringAsFixed(1)} kHz';
  }

  void _clearWaveformPreviewState() {
    _waveformLoadToken++;
    _cachedWaveformSourceKey = null;
    _cachedRawAudio = null;
    _cachedResampledSamples = null;
    _cachedResampledRate = null;
    _shapedWaveformPreview = null;
    _rawWaveformPreview = null;
    _isLoadingWaveform = false;
    _waveformUnavailableReason = null;
    _waveformSourceSummary = null;
  }

  void _ensurePreferredSlotSelection({bool preferActiveIfCurrentEmpty = false}) {
    if (_slots.isEmpty) {
      _selectedSlotIndex = 0;
      return;
    }
    _selectedSlotIndex = _selectedSlotIndex.clamp(0, _slots.length - 1);
    if (preferActiveIfCurrentEmpty && _slots[_selectedSlotIndex].isEmpty) {
      final firstActive = _slots.indexWhere((s) => s.isActive);
      if (firstActive != -1) {
        _selectedSlotIndex = firstActive;
      }
    }
  }

  void _selectSlot(int index) {
    if (index < 0 || index >= _slots.length) {
      return;
    }
    if (_selectedSlotIndex == index) {
      return;
    }
    setState(() {
      _selectedSlotIndex = index;
    });
    _refreshSelectedSlotWaveform();
  }

  void _recomputeShapedWaveformFromCache() {
    if (_slots.isEmpty) {
      return;
    }
    final slot = _slots[_selectedSlotIndex.clamp(0, _slots.length - 1)];
    if (slot.status != SlotStatus.pendingConvert ||
        slot.sourceFilePath == null) {
      return;
    }
    final expectedKey = 'pending:${slot.sourceFilePath}';
    if (_cachedWaveformSourceKey != expectedKey ||
        _cachedResampledSamples == null ||
        _cachedResampledRate != _selectedProfile.sampleRate) {
      _refreshSelectedSlotWaveform();
      return;
    }

    try {
      final shapedSamples = _previewProcessor.shapeAndNormalizeSamples(
        _cachedResampledSamples!,
        options: _effectiveDspOptions(),
      );
      final shapedPreview = WaveformPreview.build(
        shapedSamples,
        sampleRate: _selectedProfile.sampleRate,
      );
      setState(() {
        _shapedWaveformPreview = shapedPreview;
      });
    } catch (_) {
      // Keep last valid preview if transient invalid options occur.
    }
  }

  void _refreshSelectedSlotWaveform({bool forceReload = false}) {
    if (_slots.isEmpty) {
      setState(_clearWaveformPreviewState);
      return;
    }
    final slot = _slots[_selectedSlotIndex.clamp(0, _slots.length - 1)];

    if (slot.isEmpty) {
      setState(_clearWaveformPreviewState);
      return;
    }

    if (slot.status == SlotStatus.corrupt) {
      setState(() {
        _clearWaveformPreviewState();
        _waveformUnavailableReason =
            slot.errorMessage ?? 'Corrupt or unreadable WAV file';
      });
      return;
    }

    if (slot.status == SlotStatus.pendingConvert &&
        slot.sourceFilePath != null) {
      final sourceKey = 'pending:${slot.sourceFilePath}';
      if (!forceReload &&
          _cachedWaveformSourceKey == sourceKey &&
          _cachedRawAudio != null &&
          _cachedResampledSamples != null &&
          _cachedResampledRate == _selectedProfile.sampleRate) {
        _recomputeShapedWaveformFromCache();
        return;
      }

      final token = ++_waveformLoadToken;
      setState(() {
        _isLoadingWaveform = true;
        _waveformUnavailableReason = null;
      });
      unawaited(
        _loadPendingSlotWaveform(
          token: token,
          sourceKey: sourceKey,
          filePath: slot.sourceFilePath!,
          targetSampleRate: _selectedProfile.sampleRate,
        ),
      );
      return;
    }

    if ((slot.status == SlotStatus.onPedal ||
            slot.status == SlotStatus.renamed) &&
        slot.existingDriveFileName != null) {
      final drivePath = _pathController.text.trim();
      final sourceKey = 'drive:$drivePath:${slot.existingDriveFileName}';
      if (!forceReload &&
          _cachedWaveformSourceKey == sourceKey &&
          _shapedWaveformPreview != null) {
        return;
      }

      final token = ++_waveformLoadToken;
      setState(() {
        _isLoadingWaveform = true;
        _waveformUnavailableReason = null;
      });
      unawaited(
        _loadDriveSlotWaveform(
          token: token,
          sourceKey: sourceKey,
          drivePath: drivePath,
          fileName: slot.existingDriveFileName!,
        ),
      );
      return;
    }

    setState(_clearWaveformPreviewState);
  }

  Future<void> _loadPendingSlotWaveform({
    required int token,
    required String sourceKey,
    required String filePath,
    required int targetSampleRate,
  }) async {
    try {
      final file = File(filePath);
      if (!await file.exists()) {
        if (!mounted || token != _waveformLoadToken) return;
        setState(() {
          _cachedWaveformSourceKey = sourceKey;
          _cachedRawAudio = null;
          _cachedResampledSamples = null;
          _cachedResampledRate = null;
          _shapedWaveformPreview = null;
          _rawWaveformPreview = null;
          _isLoadingWaveform = false;
          _waveformUnavailableReason = 'Source WAV file is not readable on disk';
          _waveformSourceSummary = null;
        });
        return;
      }

      final bytes = await file.readAsBytes();
      if (!mounted || token != _waveformLoadToken) return;

      final raw = _previewDecoder.decode(bytes);
      final resampled = _previewResampler.resample(
        raw.samples,
        inputSampleRate: raw.sampleRate,
        targetSampleRate: targetSampleRate,
      );
      final rawPreview = WaveformPreview.build(
        raw.samples,
        sampleRate: raw.sampleRate,
      );
      final shapedSamples = _previewProcessor.shapeAndNormalizeSamples(
        resampled,
        options: _effectiveDspOptions(),
      );
      final shapedPreview = WaveformPreview.build(
        shapedSamples,
        sampleRate: targetSampleRate,
      );
      final chText = raw.originalChannels == 1
          ? 'Mono'
          : '${raw.originalChannels}ch';
      final summary =
          'Source: ${_formatKhz(raw.sampleRate)} · ${raw.originalBitDepth}-bit · $chText';

      if (!mounted || token != _waveformLoadToken) return;
      setState(() {
        _cachedWaveformSourceKey = sourceKey;
        _cachedRawAudio = raw;
        _cachedResampledSamples = resampled;
        _cachedResampledRate = targetSampleRate;
        _rawWaveformPreview = rawPreview;
        _shapedWaveformPreview = shapedPreview;
        _isLoadingWaveform = false;
        _waveformUnavailableReason = null;
        _waveformSourceSummary = summary;
      });
    } catch (_) {
      if (!mounted || token != _waveformLoadToken) return;
      setState(() {
        _cachedWaveformSourceKey = sourceKey;
        _cachedRawAudio = null;
        _cachedResampledSamples = null;
        _cachedResampledRate = null;
        _rawWaveformPreview = null;
        _shapedWaveformPreview = null;
        _isLoadingWaveform = false;
        _waveformUnavailableReason = 'Could not decode source WAV';
        _waveformSourceSummary = null;
      });
    }
  }

  Future<void> _loadDriveSlotWaveform({
    required int token,
    required String sourceKey,
    required String drivePath,
    required String fileName,
  }) async {
    try {
      final bytes = await _driveService.readDriveFileBytes(drivePath, fileName);
      if (!mounted || token != _waveformLoadToken) return;

      if (bytes == null || bytes.isEmpty) {
        setState(() {
          _cachedWaveformSourceKey = sourceKey;
          _cachedRawAudio = null;
          _cachedResampledSamples = null;
          _cachedResampledRate = null;
          _rawWaveformPreview = null;
          _shapedWaveformPreview = null;
          _isLoadingWaveform = false;
          _waveformUnavailableReason = 'Could not read WAV from pedal drive';
          _waveformSourceSummary = null;
        });
        return;
      }

      final decoded = _previewDecoder.decode(bytes);
      final preview = WaveformPreview.build(
        decoded.samples,
        sampleRate: decoded.sampleRate,
      );
      final chText = decoded.originalChannels == 1
          ? 'Mono'
          : '${decoded.originalChannels}ch';
      final summary =
          'Pedal file: ${_formatKhz(decoded.sampleRate)} · ${decoded.originalBitDepth}-bit · $chText';

      if (!mounted || token != _waveformLoadToken) return;
      setState(() {
        _cachedWaveformSourceKey = sourceKey;
        _cachedRawAudio = null;
        _cachedResampledSamples = null;
        _cachedResampledRate = null;
        _rawWaveformPreview = null;
        _shapedWaveformPreview = preview;
        _isLoadingWaveform = false;
        _waveformUnavailableReason = null;
        _waveformSourceSummary = summary;
      });
    } catch (_) {
      if (!mounted || token != _waveformLoadToken) return;
      setState(() {
        _cachedWaveformSourceKey = sourceKey;
        _cachedRawAudio = null;
        _cachedResampledSamples = null;
        _cachedResampledRate = null;
        _rawWaveformPreview = null;
        _shapedWaveformPreview = null;
        _isLoadingWaveform = false;
        _waveformUnavailableReason = 'Could not decode pedal WAV';
        _waveformSourceSummary = null;
      });
    }
  }

  static bool _driveListsEqual(
    List<DetectedDrive> a,
    List<DetectedDrive> b,
  ) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i].path != b[i].path ||
          a[i].label != b[i].label ||
          a[i].looksLikeSonicIr != b[i].looksLikeSonicIr ||
          a[i].isSaf != b[i].isSaf) {
        return false;
      }
    }
    return true;
  }

  Future<void> _refreshDrives({
    bool isBackgroundPoll = false,
    bool isManualScan = false,
  }) async {
    if (_isDetectingDrives || _isPollingDrives) {
      if (isManualScan) {
        _pendingManualRescan = true;
      }
      return;
    }
    if (!isManualScan && _isBusy) {
      return;
    }

    if (isBackgroundPoll) {
      _isPollingDrives = true;
    } else {
      setState(() {
        _isDetectingDrives = true;
      });
    }

    final epoch = _driveStateEpoch;
    DetectedDeviceCandidate? autoConnectTarget;
    List<DetectedDeviceCandidate> conflictTargets =
        const <DetectedDeviceCandidate>[];
    String conflictSignature = '';
    String? deferredNotice;
    bool shouldAutoScanDrive = false;

    try {
      final isModalBlocking = _didInitDeps &&
          !_isConflictDialogOpen &&
          mounted &&
          (ModalRoute.of(context)?.isCurrent == false);
      final effectiveBusy = _isBusy ||
          _isHandlingDrop ||
          _isPickerActive ||
          _mvaveIsBusy ||
          isModalBlocking;
      final effectiveDirty = _hasSonicIrUnsavedEdits || _mvaveHasUnsavedEdits;

      final decision = await _coordinator.poll(
        isBusy: effectiveBusy,
        hasUnsavedEdits: effectiveDirty,
        isManualScan: isManualScan,
        isConflictDialogOpen: _isConflictDialogOpen,
      );
      if (!mounted || epoch != _driveStateEpoch) return;

      final snapshot = decision.snapshot;
      final drives = snapshot.allDrives;
      final savedSaf = snapshot.savedSafTree;
      final drivesChanged =
          !_driveListsEqual(_detectedDrives, drives) || _savedSafTree != savedSaf;

      if (decision.kind == DeviceCoordinatorActionKind.activeDeviceDisconnected) {
        final removed = decision.disconnectedDevice!;
        if (removed.family == DetectedDeviceFamily.sonicIr) {
          final removedPath = removed.endpoint;
          setState(() {
            _detectedDrives = drives;
            _savedSafTree = savedSaf;
            if (_selectedDrivePath == removedPath) {
              _selectedDrivePath = null;
            }
            if (_pathController.text.trim() == removedPath) {
              _pathController.clear();
            }
            if (!_hasSonicIrUnsavedEdits) {
              _slots = _createEmptySlots(_selectedProfile.slotCount);
              _selectedSlotIndex = 0;
              _clearWaveformPreviewState();
              _displacedRootWavs = const <String>[];
              _corruptFiles = const <String>[];
              _foundIndexFiles = const <String>[];
              _lastSyncResult = null;
              _hasClearedOnPedalSlot = false;
              _statusBannerMessage =
                  'USB drive disconnected ($removedPath). Connect your SonicIR pedal to auto-detect.';
            } else {
              _statusBannerMessage =
                  'USB drive disconnected ($removedPath). Unsaved staged edits were preserved.';
            }
          });
        } else {
          setState(() {
            _detectedDrives = drives;
            _savedSafTree = savedSaf;
            _mvaveDisconnectRequestId++;
          });
        }

        if (decision.targetCandidate != null) {
          autoConnectTarget = decision.targetCandidate;
        } else if (decision.conflictCandidates.length >= 2) {
          conflictTargets = decision.conflictCandidates;
          conflictSignature = snapshot.signature;
        }
      } else {
        // Handle manual non-candidate drive removal cleanly as well.
        final manualDriveRemoved = _selectedDrivePath != null &&
            !drives.any((d) => d.path == _selectedDrivePath);
        if (manualDriveRemoved) {
          final removedPath = _selectedDrivePath!;
          _logger.warn(
            LogCategory.usb,
            'Active USB drive disconnected ($removedPath); cleared slot workspace.',
          );
          setState(() {
            _detectedDrives = drives;
            _savedSafTree = savedSaf;
            _selectedDrivePath = null;
            if (_pathController.text.trim() == removedPath) {
              _pathController.clear();
            }
            if (!_hasSonicIrUnsavedEdits) {
              _slots = _createEmptySlots(_selectedProfile.slotCount);
              _selectedSlotIndex = 0;
              _clearWaveformPreviewState();
              _displacedRootWavs = const <String>[];
              _corruptFiles = const <String>[];
              _foundIndexFiles = const <String>[];
              _lastSyncResult = null;
              _hasClearedOnPedalSlot = false;
              _statusBannerMessage =
                  'USB drive disconnected ($removedPath). Connect your SonicIR pedal to auto-detect.';
            } else {
              _statusBannerMessage =
                  'USB drive disconnected ($removedPath). Unsaved staged edits were preserved.';
            }
          });
        } else if (drivesChanged) {
          setState(() {
            _detectedDrives = drives;
            _savedSafTree = savedSaf;
          });
        }

        switch (decision.kind) {
          case DeviceCoordinatorActionKind.autoConnect:
            autoConnectTarget = decision.targetCandidate;
          case DeviceCoordinatorActionKind.promptConflict:
            conflictTargets = decision.conflictCandidates;
            conflictSignature = snapshot.signature;
          case DeviceCoordinatorActionKind.deferredWhileBusy:
            deferredNotice = decision.noticeMessage;
          case DeviceCoordinatorActionKind.none:
          case DeviceCoordinatorActionKind.activeDeviceDisconnected:
            break;
        }
      }
    } catch (e) {
      _logger.error(LogCategory.usb, 'Device detection error: $e');
    } finally {
      _isPollingDrives = false;
      if (!isBackgroundPoll && mounted) {
        setState(() {
          _isDetectingDrives = false;
        });
      }
    }

    if (!mounted || epoch != _driveStateEpoch) return;

    if (deferredNotice != null) {
      _showDropSnackBar(
        deferredNotice,
        key: const ValueKey<String>('device_deferred_notice_snackbar'),
      );
    }

    if (conflictTargets.length >= 2) {
      await _showConflictDialog(
        candidates: conflictTargets,
        signature: conflictSignature,
      );
    } else if (autoConnectTarget != null) {
      shouldAutoScanDrive = await _connectToCandidate(autoConnectTarget);
    }

    if (shouldAutoScanDrive && mounted && epoch == _driveStateEpoch) {
      await _scanDrive();
    }

    if (_pendingManualRescan && mounted) {
      _pendingManualRescan = false;
      await _refreshDrives(isManualScan: true);
    }
  }

  Future<void> _showConflictDialog({
    required List<DetectedDeviceCandidate> candidates,
    required String signature,
  }) async {
    if (!mounted || _isConflictDialogOpen || candidates.length < 2) {
      return;
    }
    _isConflictDialogOpen = true;
    DetectedDeviceCandidate? chosen;
    try {
      chosen = await showDialog<DetectedDeviceCandidate>(
        context: context,
        barrierDismissible: true,
        builder: (dialogContext) => DeviceConflictDialog(
          candidates: candidates,
          activeDeviceId: _coordinator.activeDevice?.id,
        ),
      );
    } finally {
      _isConflictDialogOpen = false;
    }

    if (!mounted) return;
    _coordinator.markConflictHandled(signature, chosen: chosen);
    if (chosen != null) {
      final shouldScan = await _connectToCandidate(chosen);
      if (shouldScan && mounted) {
        await _scanDrive();
      }
    }
  }

  Future<bool> _connectToCandidate(DetectedDeviceCandidate candidate) async {
    if (!mounted) return false;
    if (candidate.family == DetectedDeviceFamily.sonicIr) {
      final drive = candidate.drive;
      if (drive == null) return false;
      final alreadySelected = !_selectedProfile.supportsUsbMidi &&
          _selectedDrivePath == drive.path &&
          _coordinator.activeDevice?.id == candidate.id;
      if (alreadySelected) {
        return false;
      }
      if (_selectedProfile.supportsUsbMidi) {
        _mvaveDisconnectRequestId++;
      }
      _coordinator.markConnected(candidate);
      setState(() {
        _selectedProfile = DeviceProfile.sonicakeSonicIr;
        _selectedDrivePath = drive.path;
        _pathController.text = drive.path;
        _statusBannerMessage = null;
        _errorBannerMessage = null;
      });
      return true;
    }

    final port = candidate.midiPort;
    if (port == null) return false;
    _coordinator.markConnected(candidate);
    setState(() {
      _selectedProfile = DeviceProfile.mvaveIrBox;
      _mvaveAutoConnectPort = port;
      _mvaveAutoConnectRequestId++;
      _statusBannerMessage = null;
      _errorBannerMessage = null;
    });
    return false;
  }

  void _disconnectSonicIrDrive() {
    final activePath = _selectedDrivePath ?? _pathController.text.trim();
    if (activePath.isEmpty) return;
    _driveStateEpoch++;
    _coordinator.markManuallyDisconnected(deviceId: 'sonicir:$activePath');
    setState(() {
      _selectedDrivePath = null;
      _pathController.clear();
      _slots = _createEmptySlots(_selectedProfile.slotCount);
      _selectedSlotIndex = 0;
      _clearWaveformPreviewState();
      _displacedRootWavs = const <String>[];
      _corruptFiles = const <String>[];
      _foundIndexFiles = const <String>[];
      _lastSyncResult = null;
      _hasClearedOnPedalSlot = false;
      _statusBannerMessage =
          'Disconnected USB drive ($activePath). Click Scan / Switch Device or reconnect to resume.';
    });
  }

  Future<void> _browseFolder() async {
    if (_isAndroid) {
      await _pickSafDrive();
      return;
    }
    final initial = _pathController.text.trim();
    final String? picked;
    _isPickerActive = true;
    try {
      picked = await _driveService.pickFolder(
        initialDirectory: initial.isNotEmpty ? initial : null,
        title: 'Select Pedal USB Drive or Staging Folder',
      );
    } on DesktopPickerException catch (e) {
      if (!mounted) return;
      setState(() {
        _errorBannerMessage = e.message;
      });
      return;
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorBannerMessage = 'Could not open folder picker: $e';
      });
      return;
    } finally {
      _isPickerActive = false;
    }
    if (!mounted || picked == null || picked.isEmpty) {
      return;
    }
    final selectedPath = picked;
    _driveStateEpoch++;
    _logger.info(
      LogCategory.usb,
      'Selected drive folder manually: "$selectedPath"',
    );
    setState(() {
      _pathController.text = selectedPath;
      _selectedDrivePath = _detectedDrives.any((d) => d.path == selectedPath)
          ? selectedPath
          : null;
      _statusBannerMessage = null;
      _errorBannerMessage = null;
    });
    await _scanDrive();
  }

  Future<void> _pickSafDrive() async {
    _isPickerActive = true;
    try {
      final picked = await _driveService.pickSafDrive();
      if (!mounted || picked == null) {
        return;
      }
      _driveStateEpoch++;
      final safDrive = DetectedDrive(
        path: picked.uri,
        label: '${picked.displayName} (SAF)',
        looksLikeSonicIr: true,
        isSaf: true,
      );
      _coordinator.markConnected(
        DetectedDeviceCandidate.fromSonicIrDrive(safDrive),
      );
      final updatedDrives = UsbDriveService.sortDetectedDrives(<DetectedDrive>[
        safDrive,
        ..._detectedDrives.where((d) => !d.isSaf && d.path != picked.uri),
      ]);
      setState(() {
        _savedSafTree = picked;
        _detectedDrives = updatedDrives;
        _selectedDrivePath = picked.uri;
        _pathController.text = picked.uri;
        _statusBannerMessage = null;
        _errorBannerMessage = null;
      });
      await _scanDrive();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorBannerMessage = 'Failed to select SAF USB drive: $e';
      });
    } finally {
      _isPickerActive = false;
    }
  }

  Future<void> _disconnectSafDrive() async {
    final previousUri = _savedSafTree?.uri;
    try {
      await _driveService.clearSavedSafDrive();
      if (!mounted) {
        return;
      }
      _driveStateEpoch++;
      if (previousUri != null) {
        _coordinator.markManuallyDisconnected(deviceId: 'sonicir:$previousUri');
      } else {
        _coordinator.markManuallyDisconnected();
      }
      final wasActiveSaf = previousUri != null &&
          (_selectedDrivePath == previousUri ||
              _pathController.text.trim() == previousUri);
      setState(() {
        _savedSafTree = null;
        _detectedDrives = _detectedDrives
            .where((d) => !d.isSaf && d.path != previousUri)
            .toList();
        if (wasActiveSaf) {
          _selectedDrivePath = null;
          _pathController.clear();
          _slots = _createEmptySlots(_selectedProfile.slotCount);
          _selectedSlotIndex = 0;
          _clearWaveformPreviewState();
          _displacedRootWavs = const <String>[];
          _corruptFiles = const <String>[];
          _foundIndexFiles = const <String>[];
          _lastSyncResult = null;
          _hasClearedOnPedalSlot = false;
          _statusBannerMessage =
              'Disconnected SAF USB drive. Select your SonicIR USB drive to reconnect.';
        }
        _errorBannerMessage = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorBannerMessage = 'Failed to disconnect SAF USB drive: $e';
      });
    }
  }

  Future<void> _scanDrive() async {
    final drivePath = _pathController.text.trim();
    if (drivePath.isEmpty) {
      setState(() {
        _errorBannerMessage =
            'Select a detected USB drive or enter/browse to a folder path first.';
      });
      return;
    }

    setState(() {
      _isScanning = true;
      _statusBannerMessage = null;
      _errorBannerMessage = null;
    });

    try {
      final result = await _driveService.scanDrive(
        drivePath,
        profile: _selectedProfile,
      );
      if (!mounted) return;
      setState(() {
        _slots = result.slots;
        _ensurePreferredSlotSelection(preferActiveIfCurrentEmpty: true);
        _displacedRootWavs = result.displacedRootWavs;
        _corruptFiles = result.corruptFiles;
        _foundIndexFiles = result.foundIndexFiles;
        _hasClearedOnPedalSlot = false;
      });
      _refreshSelectedSlotWaveform(forceReload: true);
    } on FileSystemException catch (e) {
      if (!mounted) return;
      setState(() {
        _errorBannerMessage = 'Could not scan "$drivePath": ${e.message}';
      });
    } catch (e) {
      _logger.error(LogCategory.usb, 'Unexpected scan error on "$drivePath": $e');
      if (!mounted) return;
      setState(() {
        _errorBannerMessage = 'Scan error: $e';
      });
    } finally {
      if (mounted) {
        setState(() {
          _isScanning = false;
        });
      }
    }
  }

  Future<void> _assignSingleWav(int slotIndex) async {
    final List<String> files;
    _isPickerActive = true;
    try {
      files = await _driveService.pickWavFiles(
        allowMultiple: false,
        title: 'Select IR WAV for Slot ${_slots[slotIndex].formattedSlotNumber}',
        useAndroidSaf: _isAndroid,
      );
    } on DesktopPickerException catch (e) {
      if (!mounted) return;
      setState(() {
        _errorBannerMessage = e.message;
      });
      return;
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorBannerMessage = 'Could not pick WAV file: $e';
      });
      return;
    } finally {
      _isPickerActive = false;
    }
    if (!mounted || files.isEmpty) {
      return;
    }
    final filePath = files.first;
    final cleanName = IrSlot.sanitizeFromFilePath(filePath);
    _logger.info(
      LogCategory.app,
      'Assigned "${IrSlot.extractBaseName(filePath)}" -> slot '
      '${_slots[slotIndex].formattedSlotNumber} ("$cleanName").',
    );
    setState(() {
      final current = _slots[slotIndex];
      _slots[slotIndex] = current.copyWith(
        displayName: cleanName,
        sourceFilePath: filePath,
        status: SlotStatus.pendingConvert,
        errorMessage: null,
      );
      _selectedSlotIndex = slotIndex;
      _statusBannerMessage = null;
      _errorBannerMessage = null;
    });
    _refreshSelectedSlotWaveform(forceReload: true);
  }

  Future<bool> _confirmReplaceWhenSlotsFull({String? message}) async {
    final replaceConfirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const ValueKey<String>('slots_full_dialog'),
        title: Text('All ${_selectedProfile.slotCount} Slots Are Full'),
        content: Text(
          message ??
              'All ${_selectedProfile.slotCount} dial slots are currently occupied. '
                  'Clear a slot, use a slot\'s Replace WAV button, or pick WAVs to replace slots starting from Slot 01.',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const ValueKey<String>('slots_full_replace_button'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Replace from Slot 01'),
          ),
        ],
      ),
    );
    return replaceConfirmed == true;
  }

  void _showDropSnackBar(String message, {Key? key}) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          key: key,
          content: Text(message),
          duration: const Duration(seconds: 3),
          behavior: SnackBarBehavior.floating,
        ),
      );
  }

  Future<void> _handleDroppedPaths(List<String> droppedPaths) async {
    if (!mounted ||
        !_isDesktop ||
        droppedPaths.isEmpty ||
        _selectedProfile.supportsUsbMidi) {
      return;
    }

    if (ModalRoute.of(context)?.isCurrent == false) {
      _logger.info(
        LogCategory.app,
        'Ignored ${droppedPaths.length} dropped item(s) while a modal dialog is open.',
      );
      _showDropSnackBar(
        'Close the open dialog before dropping WAV files or folders.',
        key: const ValueKey<String>('drop_modal_blocked_snackbar'),
      );
      return;
    }

    if (_isBusy || _isHandlingDrop) {
      _logger.info(
        LogCategory.app,
        'Ignored ${droppedPaths.length} dropped item(s) while busy.',
      );
      _showDropSnackBar(
        'Please wait for the current operation to finish before dropping files.',
      );
      return;
    }

    _isHandlingDrop = true;
    bool startedDirectoryScan = false;
    try {
      final droppedDirectories = <String>[];
      final resolvedWavFiles = <String>[];
      final seenWavPaths = <String>{};
      int regularWavFileCount = 0;
      int ignoredNonWavCount = 0;
      String? firstFolderScanError;

      for (final rawPath in droppedPaths) {
        final path = rawPath.trim();
        if (path.isEmpty) {
          continue;
        }

        bool isDirectory = false;
        try {
          isDirectory = await _directoryCheck(path);
        } catch (_) {
          isDirectory = false;
        }

        if (isDirectory) {
          if (!startedDirectoryScan && mounted) {
            startedDirectoryScan = true;
            setState(() {
              _isScanning = true;
              _errorBannerMessage = null;
            });
          }
          droppedDirectories.add(path);
          try {
            final folderWavs = await _driveService.desktopPicker
                .listWavFilesInDirectory(path);
            for (final wav in folderWavs) {
              if (seenWavPaths.add(wav)) {
                resolvedWavFiles.add(wav);
              }
            }
          } catch (e) {
            _logger.error(
              LogCategory.app,
              'Could not scan dropped folder "$path": $e',
            );
            firstFolderScanError ??= 'Could not scan folder "$path": $e';
          }
        } else {
          final baseName = IrSlot.extractBaseName(path);
          if (baseName.isNotEmpty &&
              !baseName.startsWith('._') &&
              baseName.toLowerCase().endsWith('.wav')) {
            regularWavFileCount++;
            if (seenWavPaths.add(path)) {
              resolvedWavFiles.add(path);
            }
          } else {
            ignoredNonWavCount++;
          }
        }
      }

      if (startedDirectoryScan && mounted) {
        startedDirectoryScan = false;
        setState(() {
          _isScanning = false;
        });
      }

      if (!mounted) return;
      if (ModalRoute.of(context)?.isCurrent == false) {
        _logger.info(
          LogCategory.app,
          'Cancelled dropped file import because a modal dialog is open.',
        );
        _showDropSnackBar(
          'Close the open dialog before dropping WAV files or folders.',
          key: const ValueKey<String>('drop_modal_blocked_snackbar'),
        );
        return;
      }

      if (ignoredNonWavCount > 0) {
        _logger.info(
          LogCategory.app,
          'Skipped $ignoredNonWavCount non-WAV item(s) in desktop drop.',
        );
      }

      if (resolvedWavFiles.isEmpty) {
        if (firstFolderScanError != null) {
          setState(() {
            _errorBannerMessage = firstFolderScanError;
          });
          return;
        }
        if (ignoredNonWavCount > 0) {
          _showDropSnackBar(
            'Skipped $ignoredNonWavCount non-WAV item(s) — drop .wav files or folders containing .wav files.',
            key: const ValueKey<String>('drop_ignored_files_snackbar'),
          );
          return;
        }
        if (droppedDirectories.isNotEmpty) {
          final folderTarget = droppedDirectories.length == 1
              ? '"${droppedDirectories.first}"'
              : 'dropped folders';
          setState(() {
            _statusBannerMessage = 'No .wav files found in $folderTarget.';
            _errorBannerMessage = null;
          });
        }
        return;
      }

      final isPureSingleFolderDrop = droppedDirectories.length == 1 &&
          regularWavFileCount == 0 &&
          ignoredNonWavCount == 0;

      int assignedCount;
      if (isPureSingleFolderDrop) {
        final folderPath = droppedDirectories.first;
        final emptyCount = _slots.where((s) => s.isEmpty).length;
        final occupiedCount = _slots.length - emptyCount;
        bool replaceAll = false;

        if (occupiedCount > 0) {
          final mode = await showDialog<_FolderImportMode>(
            context: context,
            builder: (dialogContext) => _ImportFolderDialog(
              folderPath: folderPath,
              wavFiles: resolvedWavFiles,
              emptySlotCount: emptyCount,
              occupiedSlotCount: occupiedCount,
              totalSlotCount: _selectedProfile.slotCount,
            ),
          );
          if (!mounted || mode == null) {
            return;
          }
          replaceAll = mode == _FolderImportMode.replaceAll;
        }

        assignedCount = _applyImportedWavList(
          resolvedWavFiles,
          replaceAll: replaceAll,
          sourceDescription:
              'dropped folder "${IrSlot.extractBaseName(folderPath)}"',
        );
      } else {
        final hasEmptySlot = _slots.any((s) => s.isEmpty);
        bool replaceFromStart = false;

        if (!hasEmptySlot) {
          final confirmed = await _confirmReplaceWhenSlotsFull(
            message:
                'All ${_selectedProfile.slotCount} dial slots are currently occupied. '
                'Replace slots starting from Slot 01 with the ${resolvedWavFiles.length} dropped WAV file(s)?',
          );
          if (!mounted || !confirmed) {
            return;
          }
          replaceFromStart = true;
        }

        assignedCount = _applyImportedWavList(
          resolvedWavFiles,
          replaceAll: replaceFromStart,
          sourceDescription: 'drag-and-drop',
        );
      }

      if (ignoredNonWavCount > 0) {
        _showDropSnackBar(
          'Imported $assignedCount WAV file(s); skipped $ignoredNonWavCount non-WAV item(s).',
          key: const ValueKey<String>('drop_ignored_files_snackbar'),
        );
      }
    } finally {
      _isHandlingDrop = false;
      if (startedDirectoryScan && mounted) {
        setState(() {
          _isScanning = false;
        });
      }
    }
  }

  Future<void> _batchImportWavs() async {
    final hasEmptySlot = _slots.any((s) => s.isEmpty);
    bool replaceFromStart = false;

    if (!hasEmptySlot) {
      final replaceConfirmed = await _confirmReplaceWhenSlotsFull();
      if (!mounted || !replaceConfirmed) {
        return;
      }
      replaceFromStart = true;
    }

    final List<String> files;
    _isPickerActive = true;
    try {
      files = await _driveService.pickWavFiles(
        allowMultiple: true,
        title: 'Add IR WAV Files',
        useAndroidSaf: _isAndroid,
      );
    } on DesktopPickerException catch (e) {
      if (!mounted) return;
      setState(() {
        _errorBannerMessage = e.message;
      });
      return;
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorBannerMessage = 'Could not import WAV files: $e';
      });
      return;
    } finally {
      _isPickerActive = false;
    }
    if (!mounted || files.isEmpty) {
      return;
    }

    _applyImportedWavList(
      files,
      replaceAll: replaceFromStart,
      sourceDescription: 'WAV selection',
    );
  }

  Future<void> _importFolderWavs() async {
    final String? folderPath;
    _isPickerActive = true;
    try {
      folderPath = await _driveService.pickFolder(
        title: 'Import IR WAVs from Folder',
      );
    } on DesktopPickerException catch (e) {
      if (!mounted) return;
      setState(() {
        _errorBannerMessage = e.message;
      });
      return;
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorBannerMessage = 'Could not open folder picker: $e';
      });
      return;
    } finally {
      _isPickerActive = false;
    }

    if (!mounted || folderPath == null || folderPath.isEmpty) {
      return;
    }

    setState(() {
      _isScanning = true;
      _errorBannerMessage = null;
    });

    final List<String> wavFiles;
    try {
      wavFiles = await _driveService.desktopPicker.listWavFilesInDirectory(
        folderPath,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isScanning = false;
        _errorBannerMessage = 'Could not scan folder "$folderPath": $e';
      });
      return;
    }

    if (!mounted) return;
    setState(() {
      _isScanning = false;
    });
    if (wavFiles.isEmpty) {
      setState(() {
        _statusBannerMessage = 'No .wav files found in "$folderPath".';
        _errorBannerMessage = null;
      });
      return;
    }

    final emptyCount = _slots.where((s) => s.isEmpty).length;
    final occupiedCount = _slots.length - emptyCount;
    bool replaceAll = false;

    if (occupiedCount > 0) {
      final mode = await showDialog<_FolderImportMode>(
        context: context,
        builder: (dialogContext) => _ImportFolderDialog(
          folderPath: folderPath!,
          wavFiles: wavFiles,
          emptySlotCount: emptyCount,
          occupiedSlotCount: occupiedCount,
          totalSlotCount: _selectedProfile.slotCount,
        ),
      );
      if (!mounted || mode == null) {
        return;
      }
      replaceAll = mode == _FolderImportMode.replaceAll;
    }

    _applyImportedWavList(
      wavFiles,
      replaceAll: replaceAll,
      sourceDescription: 'folder "${IrSlot.extractBaseName(folderPath)}"',
    );
  }

  int _applyImportedWavList(
    List<String> files, {
    required bool replaceAll,
    required String sourceDescription,
  }) {
    int assignedCount = 0;
    int skippedCount = 0;
    final updated = replaceAll
        ? _createEmptySlots(_selectedProfile.slotCount)
        : List<IrSlot>.from(_slots);

    for (final filePath in files) {
      final targetIdx = replaceAll
          ? (assignedCount < updated.length ? assignedCount : -1)
          : updated.indexWhere((s) => s.isEmpty);
      if (targetIdx == -1) {
        skippedCount++;
        continue;
      }
      final cleanName = IrSlot.sanitizeFromFilePath(filePath);
      updated[targetIdx] = updated[targetIdx].copyWith(
        displayName: cleanName,
        sourceFilePath: filePath,
        existingDriveFileName: null,
        existingFileSizeBytes: null,
        status: SlotStatus.pendingConvert,
        errorMessage: null,
      );
      assignedCount++;
    }

    _logger.info(
      LogCategory.app,
      'Imported $assignedCount WAV file(s) from $sourceDescription'
      '${replaceAll ? ' (replaced slots)' : ''}'
      '${skippedCount > 0 ? ' ($skippedCount skipped: slot limit reached)' : ''}.',
    );
    if (skippedCount > 0) {
      _logger.warn(
        LogCategory.app,
        'Skipped $skippedCount WAV file(s) during import because all '
        '${_selectedProfile.slotCount} slots are occupied.',
      );
    }

    setState(() {
      _slots = updated;
      _ensurePreferredSlotSelection(preferActiveIfCurrentEmpty: true);
      _statusBannerMessage = null;
      if (skippedCount > 0) {
        _errorBannerMessage =
            'Imported $assignedCount WAV(s). $skippedCount file(s) were skipped because all ${_selectedProfile.slotCount} slots are occupied.';
      } else {
        _errorBannerMessage = null;
      }
    });
    _refreshSelectedSlotWaveform(forceReload: true);
    return assignedCount;
  }

  void _clearSlot(int slotIndex) {
    final current = _slots[slotIndex];
    _logger.debug(
      LogCategory.app,
      'Cleared slot ${current.formattedSlotNumber} ("${current.displayName}").',
    );
    setState(() {
      if (current.status == SlotStatus.onPedal ||
          current.status == SlotStatus.renamed) {
        _hasClearedOnPedalSlot = true;
      }
      _slots[slotIndex] = current.copyWith(
        displayName: '',
        sourceFilePath: null,
        status: SlotStatus.empty,
        errorMessage: null,
        // Preserve existingDriveFileName? Not needed when cleared; syncToDrive
        // compares root files against active preserved slots and backs up cleared ones.
        existingDriveFileName: null,
        existingFileSizeBytes: null,
      );
    });
    if (_selectedSlotIndex == slotIndex) {
      _refreshSelectedSlotWaveform(forceReload: true);
    }
  }

  void _onReorderItem(int oldIndex, int newIndex) {
    setState(() {
      if (oldIndex == newIndex) {
        return;
      }
      final reordered = List<IrSlot>.from(_slots);
      final moved = reordered.removeAt(oldIndex);
      reordered.insert(newIndex, moved);
      _slots = _renumberAndRecomputeStatuses(reordered);
      if (_selectedSlotIndex == oldIndex) {
        _selectedSlotIndex = newIndex;
      } else if (oldIndex < _selectedSlotIndex &&
          newIndex >= _selectedSlotIndex) {
        _selectedSlotIndex--;
      } else if (oldIndex > _selectedSlotIndex &&
          newIndex <= _selectedSlotIndex) {
        _selectedSlotIndex++;
      }
    });
    _refreshSelectedSlotWaveform();
  }

  List<IrSlot> _renumberAndRecomputeStatuses(List<IrSlot> list) {
    final updated = <IrSlot>[];
    for (int i = 0; i < list.length; i++) {
      final slotNumber = i + 1;
      var slot = list[i].copyWith(slotNumber: slotNumber);
      if (slot.status == SlotStatus.onPedal ||
          slot.status == SlotStatus.renamed) {
        final target = slot.targetFileName(_selectedProfile);
        final nextStatus = (slot.existingDriveFileName != null &&
                target == slot.existingDriveFileName)
            ? SlotStatus.onPedal
            : SlotStatus.renamed;
        slot = slot.copyWith(status: nextStatus);
      }
      updated.add(slot);
    }
    return updated;
  }

  Future<void> _showRenameDialog(int slotIndex) async {
    final slot = _slots[slotIndex];
    if (!slot.isActive) return;

    final savedName = await showDialog<String>(
      context: context,
      builder: (dialogContext) => _RenameSlotDialog(
        slot: slot,
        profile: _selectedProfile,
      ),
    );

    if (!mounted || savedName == null) {
      return;
    }

    final clean = IrSlot.sanitizeDisplayName(
      savedName,
      stripLeadingPrefix: false,
      fallback: slot.displayName.isNotEmpty
          ? slot.displayName
          : 'IR_${slot.formattedSlotNumber}',
    );

    setState(() {
      var updatedSlot = _slots[slotIndex].copyWith(displayName: clean);
      if (updatedSlot.status == SlotStatus.onPedal ||
          updatedSlot.status == SlotStatus.renamed) {
        final target = updatedSlot.targetFileName(_selectedProfile);
        updatedSlot = updatedSlot.copyWith(
          status: (updatedSlot.existingDriveFileName != null &&
                  target == updatedSlot.existingDriveFileName)
              ? SlotStatus.onPedal
              : SlotStatus.renamed,
        );
      }
      _slots[slotIndex] = updatedSlot;
    });
    _logger.info(
      LogCategory.app,
      'Renamed slot ${slot.formattedSlotNumber}: "${slot.displayName}" -> "$clean".',
    );
  }

  Future<void> _openRigBanksDialog() async {
    final drivePath = _pathController.text.trim();
    final selection = await showDialog<RigBankLoadSelection>(
      context: context,
      builder: (dialogContext) => RigBankDialog(
        rigBankService: _rigBankService,
        currentSlots: _slots,
        activeProfile: _selectedProfile,
        currentToneShaping: _dspOptions.toneShaping,
        activeDrivePath: drivePath.isNotEmpty ? drivePath : null,
      ),
    );
    if (!mounted || selection == null) {
      return;
    }

    final bank = selection.loadedBank.bank;
    setState(() {
      _slots = selection.loadedBank.slots;
      _ensurePreferredSlotSelection(preferActiveIfCurrentEmpty: true);
      _dspOptions = _dspOptions.copyWith(toneShaping: bank.toneShaping);
      _displacedRootWavs = const <String>[];
      _corruptFiles = const <String>[];
      _errorBannerMessage = null;
      _lastSyncResult = null;
      _statusBannerMessage = selection.syncImmediately
          ? null
          : 'Loaded Rig Bank "${bank.name}" (${bank.occupiedSlotCount}/${_selectedProfile.slotCount} slots). Click Sync to Pedal to write to hardware.';
    });
    _refreshSelectedSlotWaveform(forceReload: true);

    if (selection.syncImmediately && drivePath.isNotEmpty) {
      await _syncToPedal();
    }
  }

  Future<void> _openAboutDialog() async {
    final driveSummaries = _detectedDrives.map((d) {
      final base = d.label.contains(d.path) ? d.label : '${d.label} (${d.path})';
      return d.looksLikeSonicIr ? '$base [SonicIR]' : base;
    }).toList();
    final activePath = _pathController.text.trim();

    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AboutDiagnosticsDialog(
        logger: _logger,
        activeProfile: _selectedProfile,
        detectedDrives: driveSummaries,
        activeDrivePath: activePath.isNotEmpty ? activePath : null,
        logExportDirectoryOverride: widget.logExportDirectoryOverride,
      ),
    );
  }

  String? _resolveDriveDisplayLabel(String drivePath) {
    if (_savedSafTree != null && _savedSafTree!.uri == drivePath) {
      return '${_savedSafTree!.displayName} (SAF)';
    }
    for (final drive in _detectedDrives) {
      if (drive.path == drivePath) {
        return drive.label;
      }
    }
    return null;
  }

  Future<void> _openSonicIrRestoreFlow() async {
    final drivePath = _pathController.text.trim();
    // Clear stale feedback banners immediately when starting a restore.
    setState(() {
      _statusBannerMessage = null;
      _errorBannerMessage = null;
      _lastSyncResult = null;
    });

    if (drivePath.isEmpty) {
      setState(() {
        _errorBannerMessage =
            'Select or enter a SonicIR USB drive folder path before restoring.';
      });
      return;
    }

    setState(() {
      _isRestoring = true;
      _syncProgressMessage = 'Scanning _baffle_backup/...';
      _syncProgressValue = null;
    });

    final List<SonicIrBackupSet> backups;
    try {
      backups = await _driveService.listBackups(
        drivePath: drivePath,
        profile: _selectedProfile,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isRestoring = false;
        _syncProgressMessage = null;
        _syncProgressValue = null;
        _errorBannerMessage = 'Could not read _baffle_backup/: $e';
      });
      return;
    }

    if (!mounted) return;
    setState(() {
      _isRestoring = false;
      _syncProgressMessage = null;
      _syncProgressValue = null;
    });

    final driveLabel = _resolveDriveDisplayLabel(drivePath) ?? drivePath;
    final selection = await showDialog<SonicIrRestoreSelection>(
      context: context,
      builder: (dialogContext) => SonicIrRestorePickerDialog(
        backups: backups,
        driveLabel: driveLabel,
      ),
    );
    if (!mounted || selection == null) {
      return;
    }

    setState(() {
      _isRestoring = true;
      _syncProgressMessage = 'Preparing restore preview...';
      _syncProgressValue = null;
    });

    final SonicIrRestorePreview preview;
    try {
      preview = await _driveService.previewRestore(
        drivePath: drivePath,
        backupSet: selection.backupSet,
        singleSlotNumber: selection.singleSlotNumber,
        profile: _selectedProfile,
        driveDisplayLabel: _resolveDriveDisplayLabel(drivePath),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isRestoring = false;
        _syncProgressMessage = null;
        _syncProgressValue = null;
        _errorBannerMessage = 'Could not prepare restore preview: $e';
      });
      return;
    }

    if (!mounted) return;
    setState(() {
      _isRestoring = false;
      _syncProgressMessage = null;
      _syncProgressValue = null;
    });

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => SonicIrRestoreConfirmDialog(preview: preview),
    );
    if (!mounted || confirmed != true) {
      _logger.info(
        LogCategory.sync,
        'Restore from "${selection.backupSet.displayLabel}" cancelled by user.',
      );
      return;
    }

    setState(() {
      _isRestoring = true;
      _syncProgressMessage = 'Restoring from _baffle_backup/...';
      _syncProgressValue = 0.05;
      _statusBannerMessage = null;
      _errorBannerMessage = null;
      _lastSyncResult = null;
    });

    try {
      final result = await _driveService.restoreFromBackup(
        drivePath: drivePath,
        backupSet: selection.backupSet,
        singleSlotNumber: selection.singleSlotNumber,
        profile: _selectedProfile,
        onProgress: (message, progress) {
          if (!mounted) return;
          setState(() {
            _syncProgressMessage = message;
            _syncProgressValue = progress;
          });
        },
      );

      final refreshedScan = await _driveService.scanDrive(
        drivePath,
        profile: _selectedProfile,
      );

      if (!mounted) return;
      final indexNote = result.indexFileDeleted
          ? 'Deleted ${result.deletedIndexFiles.join(', ')}'
          : 'No FILELIST present';
      setState(() {
        _slots = refreshedScan.slots;
        _ensurePreferredSlotSelection(preferActiveIfCurrentEmpty: true);
        _displacedRootWavs = refreshedScan.displacedRootWavs;
        _corruptFiles = refreshedScan.corruptFiles;
        _foundIndexFiles = refreshedScan.foundIndexFiles;
        _hasClearedOnPedalSlot = false;
        _statusBannerMessage =
            'Restored ${result.restoredFiles.length} file(s) from '
            '"${result.backupLabel}" · $indexNote · '
            'Safely eject USB drive before restarting your SonicIR.';
      });
      _refreshSelectedSlotWaveform(forceReload: true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorBannerMessage = 'Restore failed: $e';
      });
    } finally {
      if (mounted) {
        setState(() {
          _isRestoring = false;
          _syncProgressMessage = null;
          _syncProgressValue = null;
        });
      }
    }
  }

  Future<void> _syncToPedal() async {
    final drivePath = _pathController.text.trim();
    if (drivePath.isEmpty) {
      setState(() {
        _errorBannerMessage =
            'Select or enter a SonicIR USB drive folder path before syncing.';
      });
      return;
    }

    setState(() {
      _isPreparingSync = true;
      _statusBannerMessage = null;
      _errorBannerMessage = null;
    });

    final SyncPreviewPlan previewPlan;
    try {
      previewPlan = await _driveService.previewSync(
        drivePath: drivePath,
        slots: _slots,
        profile: _selectedProfile,
        driveDisplayLabel: _resolveDriveDisplayLabel(drivePath),
        toneShaping: _dspOptions.toneShaping,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isPreparingSync = false;
        _errorBannerMessage = 'Could not prepare sync preview: $e';
      });
      return;
    }

    if (!mounted) return;
    setState(() {
      _isPreparingSync = false;
    });

    if (!previewPlan.hasChanges) {
      _logger.info(
        LogCategory.sync,
        'Sync skipped on "$drivePath": nothing to sync.',
      );
      setState(() {
        _statusBannerMessage =
            'Nothing to sync — all slots match the target drive.';
        _errorBannerMessage = null;
      });
      return;
    }

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => SyncPreviewDialog(plan: previewPlan),
    );
    if (!mounted || confirmed != true) {
      _logger.info(
        LogCategory.sync,
        'Sync to "$drivePath" cancelled by user in preview dialog.',
      );
      return;
    }

    final effectiveDspOptions = _dspOptions.copyWith(
      targetSampleRate: _selectedProfile.sampleRate,
      targetLengthSamples: _selectedProfile.sampleLength,
      fadeOutSamples: _fadeOutEnabled ? _fadeOutSamples : 0,
    );

    setState(() {
      _isSyncing = true;
      _syncProgressMessage = 'Preparing batch conversion...';
      _syncProgressValue = 0.05;
      _statusBannerMessage = null;
      _errorBannerMessage = null;
    });

    try {
      final result = await _driveService.syncToDrive(
        drivePath: drivePath,
        slots: _slots,
        profile: _selectedProfile,
        dspOptions: effectiveDspOptions,
        onProgress: (message, progress) {
          if (!mounted) return;
          setState(() {
            _syncProgressMessage = message;
            _syncProgressValue = progress;
          });
        },
      );

      final refreshedScan = await _driveService.scanDrive(
        drivePath,
        profile: _selectedProfile,
      );

      if (!mounted) return;
      setState(() {
        _lastSyncResult = result;
        _slots = refreshedScan.slots;
        _ensurePreferredSlotSelection(preferActiveIfCurrentEmpty: true);
        _displacedRootWavs = refreshedScan.displacedRootWavs;
        _corruptFiles = refreshedScan.corruptFiles;
        _foundIndexFiles = refreshedScan.foundIndexFiles;
        _hasClearedOnPedalSlot = false;
        _isSyncing = false;
        _syncProgressMessage = null;
        _syncProgressValue = null;
      });
      _refreshSelectedSlotWaveform(forceReload: true);

      await _showPostSyncDialog(result);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isSyncing = false;
        _syncProgressMessage = null;
        _syncProgressValue = null;
        _errorBannerMessage = 'Sync failed: $e';
      });
    }
  }

  Future<void> _showPostSyncDialog(SyncResult result) async {
    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        final theme = Theme.of(dialogContext);
        final scheme = theme.colorScheme;
        return AlertDialog(
          key: const ValueKey<String>('post_sync_dialog'),
          icon: Icon(
            Icons.check_circle_outline,
            color: const Color(0xFF4ADE80),
            size: 36,
          ),
          title: const Text('SonicIR Sync Complete'),
          content: SizedBox(
            width: 440,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                _SummaryRow(
                  label: 'Synced active slots',
                  value:
                      '${result.syncedSlotCount} (${result.convertedCount} converted, ${result.renamedCount} renamed)',
                ),
                _SummaryRow(
                  label: 'Verified WAV format',
                  value: result.allVerified
                      ? '${_selectedProfile.expectedWavByteSize} B (44.1 kHz / 24-bit mono)'
                      : 'Check warnings',
                ),
                _SummaryRow(
                  label: 'Backed-up files',
                  value: result.backedUpFileCount > 0
                      ? '${result.backedUpFileCount} archived to _baffle_backup/'
                      : '0 (none needed)',
                ),
                _SummaryRow(
                  label: 'Pedal index cache',
                  value: result.indexFileDeleted
                      ? 'Deleted ${result.deletedIndexFiles.join(', ')} (pedal will re-index)'
                      : 'No FILELIST present (clean)',
                ),
                if (result.backupDirectoryPath != null) ...<Widget>[
                  const SizedBox(height: 8),
                  Text(
                    'Backup path: ${result.backupDirectoryPath}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
                const SizedBox(height: 14),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: scheme.primary.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: scheme.primary.withValues(alpha: 0.4),
                    ),
                  ),
                  child: Row(
                    children: <Widget>[
                      Icon(Icons.usb_off, color: scheme.primary, size: 20),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          'Safely eject / unmount the USB drive in your OS before unplugging or restarting the Sonicake SonicIR.',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurface,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          actions: <Widget>[
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('Done'),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final hasDriveWarnings =
        _displacedRootWavs.isNotEmpty || _corruptFiles.isNotEmpty;

    return Scaffold(
      backgroundColor: const Color(0xFF0F1117),
      body: _selectedProfile.supportsUsbMidi
          ? Column(
              children: <Widget>[
                _buildTopHeader(theme, scheme, showSonicIrControls: false),
                Expanded(
                  child: MvaveManagerView(
                    transportFactory: widget.mvaveTransportFactory,
                    clientFactory: widget.mvaveClientFactory,
                    backupService: widget.mvaveBackupService,
                    backupBaseDirectoryOverride:
                        widget.mvaveBackupBaseDirectoryOverride,
                    logger: _logger,
                    desktopPicker: _driveService.desktopPicker,
                    safBridge: _driveService.safBridge,
                    fileDropService: _fileDropService,
                    isAndroidOverride: _isAndroid,
                    autoConnectPort: _mvaveAutoConnectPort,
                    autoConnectRequestId: _mvaveAutoConnectRequestId,
                    externalDisconnectRequestId: _mvaveDisconnectRequestId,
                    onConnected: (port) {
                      _coordinator.markConnected(
                        DetectedDeviceCandidate.fromMvavePort(port),
                      );
                    },
                    onDisconnected: ({required isManual, portId, reason}) {
                      if (isManual) {
                        _coordinator.markManuallyDisconnected(
                          deviceId: portId != null ? 'mvave:$portId' : null,
                        );
                      } else {
                        _coordinator.clearActiveDevice();
                      }
                    },
                    onAutoConnectFailed: (port, _) {
                      _coordinator.markAutoConnectFailed('mvave:${port.id}');
                    },
                    onActivityChanged: ({required isBusy, required hasUnsavedEdits}) {
                      _mvaveIsBusy = isBusy;
                      _mvaveHasUnsavedEdits = hasUnsavedEdits;
                    },
                    wavPickerOverride: () async {
                      final files = await _driveService.pickWavFiles(
                        allowMultiple: false,
                        title: 'Select IR WAV for M-Vave Slot',
                        useAndroidSaf: _isAndroid,
                      );
                      return files.isNotEmpty ? files.first : null;
                    },
                  ),
                ),
              ],
            )
          : LayoutBuilder(
        builder: (context, viewportConstraints) {
          final isCompactViewport = viewportConstraints.maxWidth < 720;
          final isWideDesktop = viewportConstraints.maxWidth >= 960;
          final selectedSlot = _slots.isNotEmpty
              ? _slots[_selectedSlotIndex.clamp(0, _slots.length - 1)]
              : IrSlot.empty(1);
          final topControls = Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              _buildTopHeader(theme, scheme),
              if (_isAndroid) _buildAndroidSafControlBar(theme, scheme),
              DspControlBar(
                key: _dspControlBarKey,
                options: _dspOptions,
                fadeOutEnabled: _fadeOutEnabled,
                fadeOutSamples: _fadeOutSamples,
                isBusy: _isBusy,
                isDesktop: _isDesktop,
                targetSampleRate: _selectedProfile.sampleRate,
                onOptionsChanged: (next) {
                  setState(() => _dspOptions = next);
                  _recomputeShapedWaveformFromCache();
                },
                onFadeOutEnabledChanged: (enabled) {
                  setState(() => _fadeOutEnabled = enabled);
                  _recomputeShapedWaveformFromCache();
                },
                onFadeOutSamplesChanged: (samples) {
                  setState(() => _fadeOutSamples = samples);
                  _recomputeShapedWaveformFromCache();
                },
                onBatchImport: _batchImportWavs,
                onImportFolder: _isDesktop ? _importFolderWavs : null,
              ),
            ],
          );

          final slotListSection = Column(
            children: <Widget>[
              // Slot list header bar
              Container(
                width: double.infinity,
                padding: const EdgeInsets.fromLTRB(18, 10, 18, 4),
                child: Wrap(
                  spacing: 12,
                  runSpacing: 4,
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    Wrap(
                      spacing: 12,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        Text(
                          'DIAL SLOTS (01–${_selectedProfile.slotCount.toString().padLeft(2, '0')})',
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: scheme.onSurfaceVariant,
                            letterSpacing: 0.8,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        if (_foundIndexFiles.isNotEmpty)
                          Text(
                            'Index cache detected: ${_foundIndexFiles.join(', ')} (auto-cleared on sync)',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                      ],
                    ),
                    Text(
                      'Tap slot to preview · Drag handle to reorder',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant.withValues(alpha: 0.8),
                      ),
                    ),
                  ],
                ),
              ),

              Expanded(
                child: ReorderableListView.builder(
                  key: const ValueKey<String>('slots_reorderable_list'),
                  padding: const EdgeInsets.only(top: 4, bottom: 16),
                  buildDefaultDragHandles: false,
                  itemCount: _slots.length,
                  onReorderItem: _onReorderItem,
                  itemBuilder: (context, index) {
                    final slot = _slots[index];
                    return SlotTile(
                      key: ValueKey<String>('slot_row_${slot.slotNumber}'),
                      index: index,
                      slot: slot,
                      profile: _selectedProfile,
                      isBusy: _isBusy,
                      isSelected: index == _selectedSlotIndex,
                      onSelect: () => _selectSlot(index),
                      onAssignWav: () => _assignSingleWav(index),
                      onRename: () => _showRenameDialog(index),
                      onClear: () => _clearSlot(index),
                    );
                  },
                ),
              ),
            ],
          );

          final waveformInspector = IrWaveformPreview(
            slot: selectedSlot,
            shapedPreview: _shapedWaveformPreview,
            rawPreview: _rawWaveformPreview,
            displayMode: _waveformDisplayMode,
            onDisplayModeChanged: (mode) =>
                setState(() => _waveformDisplayMode = mode),
            isLoading: _isLoadingWaveform,
            unavailableReason: _waveformUnavailableReason,
            sourceSummary: _waveformSourceSummary,
            toneShapingActive: !_dspOptions.toneShaping.isBypassed,
            compact: !isWideDesktop,
            isExpanded: _compactWaveformExpanded &&
                viewportConstraints.maxHeight >= 460,
            onToggleExpanded: !isWideDesktop
                ? () => setState(
                      () =>
                          _compactWaveformExpanded = !_compactWaveformExpanded,
                    )
                : null,
          );

          final maxTopHeight = isCompactViewport
              ? viewportConstraints.maxHeight * 0.56
              : (viewportConstraints.maxHeight < 900
                  ? viewportConstraints.maxHeight * 0.74
                  : double.infinity);

          return Column(
            children: <Widget>[
              if (maxTopHeight.isFinite)
                ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: maxTopHeight),
                  child: SingleChildScrollView(child: topControls),
                )
              else
                topControls,
              if ((_isSyncing || _isRestoring) && _syncProgressValue != null)
                LinearProgressIndicator(
                  value: _syncProgressValue,
                  minHeight: 3,
                )
              else if (_isScanning || _isPreparingSync || _isRestoring)
                const LinearProgressIndicator(minHeight: 3),

              if ((_isSyncing || _isRestoring) && _syncProgressMessage != null)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 6,
                  ),
                  color: scheme.primary.withValues(alpha: 0.12),
                  child: Text(
                    _syncProgressMessage!,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.primary,
                    ),
                  ),
                ),

              if (_statusBannerMessage != null)
                _buildAlertBanner(
                  key: const ValueKey<String>('status_banner'),
                  icon: _statusBannerMessage!
                          .toLowerCase()
                          .contains('disconnect')
                      ? Icons.usb_off
                      : Icons.info_outline,
                  color: scheme.secondary,
                  title: _statusBannerMessage!,
                  onDismiss: () => setState(() => _statusBannerMessage = null),
                ),

              if (_errorBannerMessage != null)
                _buildAlertBanner(
                  key: const ValueKey<String>('error_banner'),
                  icon: Icons.error_outline,
                  color: scheme.error,
                  title: _errorBannerMessage!,
                  onDismiss: () => setState(() => _errorBannerMessage = null),
                ),

              if (hasDriveWarnings) _buildDriveWarningBanner(theme, scheme),

              if (_lastSyncResult != null) _buildPostSyncBanner(theme, scheme),

              if (isWideDesktop)
                Expanded(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      Expanded(child: slotListSection),
                      SizedBox(
                        width: 320,
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(0, 10, 16, 16),
                          child: Align(
                            alignment: Alignment.topCenter,
                            child: waveformInspector,
                          ),
                        ),
                      ),
                    ],
                  ),
                )
              else ...<Widget>[
                Expanded(child: slotListSection),
                waveformInspector,
              ],
            ],
          );
        },
      ),
    );
  }

  Widget _buildTopHeader(
    ThemeData theme,
    ColorScheme scheme, {
    bool showSonicIrControls = true,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: const Color(0xFF14171F),
        border: Border(
          bottom: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.35)),
        ),
      ),
      child: Wrap(
        spacing: 12,
        runSpacing: 10,
        crossAxisAlignment: WrapCrossAlignment.center,
        alignment: WrapAlignment.spaceBetween,
        children: <Widget>[
          // Brand + Device Selector
          Wrap(
            spacing: 14,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Container(
                    padding: const EdgeInsets.all(7),
                    decoration: BoxDecoration(
                      color: scheme.primary.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Icon(
                      Icons.graphic_eq,
                      color: scheme.primary,
                      size: 20,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Flexible(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(
                          'Baffle',
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          '${_selectedProfile.sampleRate ~/ 1000 == 44 ? '44.1' : _selectedProfile.sampleRate / 1000} kHz · ${_selectedProfile.bitDepth}-bit Mono · ${_selectedProfile.sampleLength} smp',
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),

              // Hardware Device Profile Dropdown
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  color: const Color(0xFF1D222D),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: scheme.outlineVariant.withValues(alpha: 0.4),
                  ),
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<DeviceProfile>(
                    key: const ValueKey<String>('device_profile_dropdown'),
                    value: _selectedProfile,
                    isDense: true,
                    itemHeight: null,
                    selectedItemBuilder: (context) {
                      return DeviceProfile.allProfiles.map((profile) {
                        return Align(
                          alignment: Alignment.centerLeft,
                          child: Text(
                            profile.name,
                            style: TextStyle(color: scheme.onSurface),
                          ),
                        );
                      }).toList();
                    },
                    items: DeviceProfile.allProfiles.map((profile) {
                      return DropdownMenuItem<DeviceProfile>(
                        value: profile,
                        enabled: !profile.comingSoon,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              profile.name,
                              style: TextStyle(
                                color: profile.comingSoon
                                    ? scheme.onSurfaceVariant
                                    : scheme.onSurface,
                              ),
                            ),
                            if (profile.comingSoon ||
                                !profile.isHardwareVerified) ...<Widget>[
                              const SizedBox(height: 2),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 1.5,
                                ),
                                decoration: BoxDecoration(
                                  color: scheme.surfaceContainerHighest,
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  profile.uiStatusBadge.isNotEmpty
                                      ? profile.uiStatusBadge
                                      : 'Coming soon',
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    color: scheme.onSurfaceVariant,
                                    fontSize: 10,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      );
                    }).toList(),
                    onChanged: _isBusy
                        ? null
                        : (profile) {
                            if (profile != null && !profile.comingSoon) {
                              _coordinator
                                  .suppressCurrentDevicesForManualProfileSwitch();
                              setState(() {
                                _selectedProfile = profile;
                              });
                            }
                          },
                  ),
                ),
              ),
            ],
          ),

          // USB Drive Selector + Manual Path + Browse + Scan + Sync (SonicIR)
          // or concise Scan/Switch + About controls (M-Vave USB-MIDI mode).
          if (!showSonicIrControls)
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                _buildScanSwitchButton(),
                IconButton(
                  key: const ValueKey<String>('about_diagnostics_button'),
                  tooltip: 'About & Diagnostics',
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints.tightFor(
                    width: 36,
                    height: 36,
                  ),
                  padding: EdgeInsets.zero,
                  onPressed: _openAboutDialog,
                  icon: const Icon(Icons.info_outline, size: 20),
                ),
              ],
            )
          else
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              _buildScanSwitchButton(),

              // Detected USB drives dropdown
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  color: const Color(0xFF1D222D),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: scheme.outlineVariant.withValues(alpha: 0.4),
                  ),
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<String>(
                    key: const ValueKey<String>('detected_drives_dropdown'),
                    value: _selectedDrivePath,
                    isDense: true,
                    hint: Text(
                      _isDetectingDrives
                          ? 'Detecting USB...'
                          : _detectedDrives.isEmpty
                              ? 'No USB drives detected'
                              : 'Select USB drive',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    items: _detectedDrives.map((drive) {
                      return DropdownMenuItem<String>(
                        value: drive.path,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Icon(
                              Icons.usb,
                              size: 16,
                              color: drive.looksLikeSonicIr
                                  ? scheme.primary
                                  : scheme.onSurfaceVariant,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              drive.looksLikeSonicIr
                                  ? '${drive.label} [SonicIR]'
                                  : drive.label,
                              style: theme.textTheme.bodySmall,
                            ),
                          ],
                        ),
                      );
                    }).toList(),
                    onChanged: _isBusy
                        ? null
                        : (path) {
                            if (path == null) return;
                            _driveStateEpoch++;
                            DetectedDrive? selected;
                            for (final d in _detectedDrives) {
                              if (d.path == path) {
                                selected = d;
                                break;
                              }
                            }
                            if (selected != null &&
                                (selected.looksLikeSonicIr || selected.isSaf)) {
                              _coordinator.markConnected(
                                DetectedDeviceCandidate.fromSonicIrDrive(
                                  selected,
                                ),
                              );
                            }
                            setState(() {
                              _selectedDrivePath = path;
                              _pathController.text = path;
                            });
                            _scanDrive();
                          },
                  ),
                ),
              ),

              IconButton(
                key: const ValueKey<String>('refresh_drives_button'),
                tooltip: 'Refresh Drives',
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints.tightFor(
                  width: 34,
                  height: 34,
                ),
                padding: EdgeInsets.zero,
                onPressed: (_isBusy || _isDetectingDrives)
                    ? null
                    : () => _refreshDrives(isManualScan: true),
                icon: const Icon(Icons.refresh, size: 18),
              ),

              if (!_isAndroid && _selectedDrivePath != null)
                OutlinedButton.icon(
                  key: const ValueKey<String>('sonicir_disconnect_button'),
                  onPressed: _isBusy ? null : _disconnectSonicIrDrive,
                  icon: const Icon(Icons.link_off, size: 16),
                  label: const Text('Disconnect'),
                ),

              // Manual path field
              SizedBox(
                width: 220,
                child: TextField(
                  key: const ValueKey<String>('drive_path_textfield'),
                  controller: _pathController,
                  enabled: !_isBusy,
                  style: theme.textTheme.bodySmall,
                  decoration: const InputDecoration(
                    isDense: true,
                    hintText: 'Pedal USB drive path...',
                    contentPadding: EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 9,
                    ),
                    border: OutlineInputBorder(),
                  ),
                  onSubmitted: (_) => _scanDrive(),
                ),
              ),

              if (_isDesktop)
                OutlinedButton.icon(
                  key: const ValueKey<String>('browse_folder_button'),
                  onPressed: _isBusy ? null : _browseFolder,
                  icon: const Icon(Icons.folder_open, size: 17),
                  label: const Text('Browse Folder...'),
                ),

              OutlinedButton.icon(
                key: const ValueKey<String>('scan_drive_button'),
                onPressed: _isBusy ? null : _scanDrive,
                icon: const Icon(Icons.search, size: 17),
                label: const Text('Scan Drive'),
              ),

              OutlinedButton.icon(
                key: const ValueKey<String>('sonicir_restore_button'),
                onPressed: _isBusy ? null : _openSonicIrRestoreFlow,
                icon: const Icon(Icons.restore, size: 17),
                label: const Text('Restore Backup...'),
              ),

              OutlinedButton.icon(
                key: const ValueKey<String>('rig_banks_button'),
                onPressed: _isBusy ? null : _openRigBanksDialog,
                icon: const Icon(Icons.library_music_outlined, size: 17),
                label: const Text('Rig Banks'),
              ),

              FilledButton.icon(
                key: const ValueKey<String>('sync_to_pedal_button'),
                onPressed: _isBusy ? null : _syncToPedal,
                icon: const Icon(Icons.sync, size: 18),
                label: const Text('Sync to Pedal'),
              ),

              IconButton(
                key: const ValueKey<String>('about_diagnostics_button'),
                tooltip: 'About & Diagnostics',
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints.tightFor(
                  width: 36,
                  height: 36,
                ),
                padding: EdgeInsets.zero,
                onPressed: _openAboutDialog,
                icon: const Icon(Icons.info_outline, size: 20),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildScanSwitchButton() {
    final candidateCount = _coordinator.lastSnapshot?.candidates.length ?? 0;
    final hasMultiple = candidateCount >= 2;
    return OutlinedButton.icon(
      key: const ValueKey<String>('scan_switch_device_button'),
      onPressed: (_isBusy || _mvaveIsBusy || _isDetectingDrives)
          ? null
          : () => _refreshDrives(isManualScan: true),
      icon: Icon(hasMultiple ? Icons.device_hub : Icons.sensors, size: 16),
      label: Text(
        hasMultiple ? 'Switch Device ($candidateCount)' : 'Scan Devices',
      ),
    );
  }

  Widget _buildAndroidSafControlBar(ThemeData theme, ColorScheme scheme) {
    final saf = _savedSafTree;
    final isPaired = saf != null;
    final isConnected = saf?.connected ?? false;
    final statusColor = isConnected
        ? const Color(0xFF4ADE80)
        : const Color(0xFFFBBF24);

    return Container(
      key: const ValueKey<String>('android_saf_control_bar'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      decoration: BoxDecoration(
        color: const Color(0xFF161B26),
        border: Border(
          bottom: BorderSide(
            color: scheme.outlineVariant.withValues(alpha: 0.35),
          ),
        ),
      ),
      child: Wrap(
        spacing: 10,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        alignment: WrapAlignment.spaceBetween,
        children: <Widget>[
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              Icon(
                isPaired && !isConnected ? Icons.usb_off : Icons.usb,
                size: 18,
                color: isPaired ? statusColor : scheme.primary,
              ),
              Text(
                isPaired ? saf.displayName : 'Android USB-OTG (SAF)',
                style: theme.textTheme.bodySmall?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: scheme.onSurface,
                ),
              ),
              if (isPaired)
                Container(
                  key: const ValueKey<String>('saf_connection_status_badge'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: statusColor.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(
                      color: statusColor.withValues(alpha: 0.5),
                    ),
                  ),
                  child: Text(
                    isConnected ? 'Connected' : 'Disconnected',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: statusColor,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                )
              else
                Text(
                  'Grant folder access to your SonicIR USB drive',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
            ],
          ),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              if (!isPaired)
                FilledButton.tonalIcon(
                  key: const ValueKey<String>('saf_select_drive_button'),
                  onPressed: _isBusy ? null : _pickSafDrive,
                  icon: const Icon(Icons.usb, size: 17),
                  label: const Text('Select SonicIR USB Drive (SAF)'),
                )
              else ...<Widget>[
                OutlinedButton.icon(
                  key: const ValueKey<String>('saf_change_drive_button'),
                  onPressed: _isBusy ? null : _pickSafDrive,
                  icon: const Icon(Icons.swap_horiz, size: 17),
                  label: const Text('Change Drive'),
                ),
                OutlinedButton.icon(
                  key: const ValueKey<String>('saf_disconnect_button'),
                  onPressed: _isBusy ? null : _disconnectSafDrive,
                  icon: Icon(Icons.link_off, size: 17, color: scheme.error),
                  label: Text(
                    'Disconnect SAF',
                    style: TextStyle(color: scheme.error),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildDriveWarningBanner(ThemeData theme, ColorScheme scheme) {
    final parts = <String>[];
    if (_displacedRootWavs.isNotEmpty) {
      parts.add(
        '${_displacedRootWavs.length} unprefixed/extra root WAV(s): ${_displacedRootWavs.join(', ')}',
      );
    }
    if (_corruptFiles.isNotEmpty) {
      parts.add(
        '${_corruptFiles.length} corrupt/0-byte WAV(s): ${_corruptFiles.join(', ')}',
      );
    }

    return Container(
      key: const ValueKey<String>('drive_warning_banner'),
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0x26F59E0B),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0x80F59E0B)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Icon(
            Icons.warning_amber_rounded,
            color: Color(0xFFFBBF24),
            size: 20,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              '${parts.join(' · ')}. These files will be safely archived to _baffle_backup/ on sync so dial slots 01–${_selectedProfile.slotCount} stay aligned.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: const Color(0xFFFDE68A),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPostSyncBanner(ThemeData theme, ColorScheme scheme) {
    final result = _lastSyncResult!;
    return Container(
      key: const ValueKey<String>('post_sync_banner'),
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      decoration: BoxDecoration(
        color: const Color(0x1F22C55E),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0x6622C55E)),
      ),
      child: Row(
        children: <Widget>[
          const Icon(
            Icons.check_circle_outline,
            color: Color(0xFF4ADE80),
            size: 19,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              'Synced ${result.syncedSlotCount} slot(s) · '
              'Backed up ${result.backedUpFileCount} file(s) · '
              '${result.indexFileDeleted ? 'Deleted ${result.deletedIndexFiles.join(', ')}' : 'No FILELIST present'} · '
              'Safely eject USB drive before restarting your SonicIR.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: const Color(0xFFBBF7D0),
              ),
            ),
          ),
          IconButton(
            tooltip: 'Dismiss',
            onPressed: () => setState(() => _lastSyncResult = null),
            icon: const Icon(Icons.close, size: 17, color: Color(0xFFBBF7D0)),
          ),
        ],
      ),
    );
  }

  Widget _buildAlertBanner({
    required Key key,
    required IconData icon,
    required Color color,
    required String title,
    required VoidCallback onDismiss,
  }) {
    return Container(
      key: key,
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.5)),
      ),
      child: Row(
        children: <Widget>[
          Icon(icon, color: color, size: 19),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              title,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: color,
                  ),
            ),
          ),
          IconButton(
            onPressed: onDismiss,
            icon: Icon(Icons.close, size: 17, color: color),
          ),
        ],
      ),
    );
  }
}

class _SummaryRow extends StatelessWidget {
  const _SummaryRow({
    required this.label,
    required this.value,
  });

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: 140,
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

class _RenameSlotDialog extends StatefulWidget {
  const _RenameSlotDialog({
    required this.slot,
    required this.profile,
  });

  final IrSlot slot;
  final DeviceProfile profile;

  @override
  State<_RenameSlotDialog> createState() => _RenameSlotDialogState();
}

class _RenameSlotDialogState extends State<_RenameSlotDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.slot.displayName);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final sanitizedPreview = IrSlot.sanitizeDisplayName(
      _controller.text,
      stripLeadingPrefix: false,
      fallback: 'IR_${widget.slot.formattedSlotNumber}',
    );
    final targetPreview = widget.profile.formatTargetFileName(
      widget.slot.slotNumber,
      sanitizedPreview,
    );

    return AlertDialog(
      title: Text('Rename Slot ${widget.slot.formattedSlotNumber}'),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            TextField(
              key: const ValueKey<String>('rename_dialog_textfield'),
              controller: _controller,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: 'Clean IR Name',
                helperText:
                    r'Illegal FAT32 chars (\ / : * ? " < > |) are stripped.',
                border: OutlineInputBorder(),
              ),
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) => Navigator.of(context).pop(_controller.text),
            ),
            const SizedBox(height: 12),
            Text(
              'Output filename: $targetPreview',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.primary,
                    fontWeight: FontWeight.w600,
                  ),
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
          key: const ValueKey<String>('rename_dialog_save'),
          onPressed: () => Navigator.of(context).pop(_controller.text),
          child: const Text('Save'),
        ),
      ],
    );
  }
}

enum _FolderImportMode {
  fillEmpty,
  replaceAll,
}

class _ImportFolderDialog extends StatelessWidget {
  const _ImportFolderDialog({
    required this.folderPath,
    required this.wavFiles,
    required this.emptySlotCount,
    required this.occupiedSlotCount,
    required this.totalSlotCount,
  });

  final String folderPath;
  final List<String> wavFiles;
  final int emptySlotCount;
  final int occupiedSlotCount;
  final int totalSlotCount;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final folderName = IrSlot.extractBaseName(folderPath);
    final previewFiles = wavFiles.take(8).toList();
    final remainingCount = wavFiles.length - previewFiles.length;

    return AlertDialog(
      key: const ValueKey<String>('import_folder_dialog'),
      title: Text(
        'Import WAVs from "${folderName.isNotEmpty ? folderName : folderPath}"',
      ),
      content: SizedBox(
        width: 440,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              'Found ${wavFiles.length} WAV file(s) in sorted order. '
              'Currently $occupiedSlotCount/$totalSlotCount slot(s) occupied '
              '($emptySlotCount empty).',
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurface,
              ),
            ),
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFF12151D),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: scheme.outlineVariant.withValues(alpha: 0.35),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  ...previewFiles.map(
                    (p) => Padding(
                      padding: const EdgeInsets.symmetric(vertical: 1.5),
                      child: Text(
                        IrSlot.extractBaseName(p),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
                  if (remainingCount > 0)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        '+ $remainingCount more WAV file(s)...',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: scheme.primary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          key: const ValueKey<String>('import_folder_cancel_button'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        if (emptySlotCount > 0)
          OutlinedButton(
            key: const ValueKey<String>('import_folder_fill_empty_button'),
            onPressed: () =>
                Navigator.of(context).pop(_FolderImportMode.fillEmpty),
            child: Text('Fill Empty ($emptySlotCount)'),
          ),
        FilledButton(
          key: const ValueKey<String>('import_folder_replace_all_button'),
          onPressed: () =>
              Navigator.of(context).pop(_FolderImportMode.replaceAll),
          child: const Text('Replace All Slots'),
        ),
      ],
    );
  }
}
