// Unified, hardware-free device detection and connection coordinator for both
// Sonicake SonicIR USB mass-storage drives and M-Vave IR Box USB-MIDI ports.
//
// Enforces state-transition-only logging, multi-device conflict deduplication,
// manual Disconnect suppression, busy/dirty-session protection, and clean
// hot-unplug handling.

import '../midi/midi_transport.dart';
import '../models/device_profile.dart';
import 'diagnostic_logger.dart';
import 'saf_bridge.dart';
import 'usb_drive_service.dart';

/// Scans currently mounted/available USB drives (including Android SAF).
typedef SonicIrDriveScanner = Future<List<DetectedDrive>> Function();

/// Reads persisted Android SAF USB-OTG tree metadata, if any.
typedef SafTreeReader = Future<SafTreeInfo?> Function();

/// Read-only enumeration of available OS MIDI ports (must not disturb open handles).
typedef MidiPortEnumerator = Future<List<MidiPortInfo>> Function();

/// Hardware family represented by a [DetectedDeviceCandidate].
enum DetectedDeviceFamily {
  sonicIr,
  mvaveIrBox,
}

/// Canonical representation of a single detected SonicIR drive or M-Vave
/// USB-MIDI endpoint suitable for auto-connection and conflict selection.
class DetectedDeviceCandidate {
  const DetectedDeviceCandidate({
    required this.id,
    required this.family,
    required this.displayLabel,
    required this.endpoint,
    required this.detail,
    this.drive,
    this.midiPort,
  });

  /// Builds a candidate from a SonicIR [DetectedDrive].
  factory DetectedDeviceCandidate.fromSonicIrDrive(DetectedDrive drive) {
    final detail = drive.isSaf
        ? 'Android SAF · 11 slots · 44.1 kHz / 24-bit Mono'
        : 'USB Mass Storage · 11 slots · 44.1 kHz / 24-bit Mono';
    final cleanLabel = drive.label.trim().isNotEmpty
        ? drive.label.trim()
        : drive.path;
    return DetectedDeviceCandidate(
      id: 'sonicir:${drive.path}',
      family: DetectedDeviceFamily.sonicIr,
      displayLabel: cleanLabel,
      endpoint: drive.path,
      detail: detail,
      drive: drive,
    );
  }

  /// Builds a candidate from a bidirectional M-Vave [MidiPortInfo].
  factory DetectedDeviceCandidate.fromMvavePort(MidiPortInfo port) {
    final cleanName = port.name.trim().isNotEmpty ? port.name.trim() : port.id;
    return DetectedDeviceCandidate(
      id: 'mvave:${port.id}',
      family: DetectedDeviceFamily.mvaveIrBox,
      displayLabel: cleanName,
      endpoint: port.id,
      detail: 'USB-MIDI · Read-only auto-connect · 32 slots',
      midiPort: port,
    );
  }

  /// Stable unique ID (`sonicir:<path>` or `mvave:<portId>`).
  final String id;

  /// Hardware family (SonicIR USB storage or M-Vave USB-MIDI).
  final DetectedDeviceFamily family;

  /// Primary human-readable label.
  final String displayLabel;

  /// Filesystem path, SAF URI, or OS MIDI port ID.
  final String endpoint;

  /// Distinguishing secondary detail shown in the conflict dialog.
  final String detail;

  /// Backing USB drive metadata when [family] is [DetectedDeviceFamily.sonicIr].
  final DetectedDrive? drive;

  /// Backing MIDI port metadata when [family] is [DetectedDeviceFamily.mvaveIrBox].
  final MidiPortInfo? midiPort;

  /// Matching [DeviceProfile] for this candidate.
  DeviceProfile get profile => family == DetectedDeviceFamily.sonicIr
      ? DeviceProfile.sonicakeSonicIr
      : DeviceProfile.mvaveIrBox;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DetectedDeviceCandidate &&
          runtimeType == other.runtimeType &&
          id == other.id &&
          family == other.family &&
          displayLabel == other.displayLabel &&
          endpoint == other.endpoint;

  @override
  int get hashCode => Object.hash(id, family, displayLabel, endpoint);

  @override
  String toString() =>
      'DetectedDeviceCandidate(id: $id, family: ${family.name}, label: $displayLabel)';
}

/// Snapshot produced by a single unified poll of USB drives and MIDI ports.
class DevicePollSnapshot {
  const DevicePollSnapshot({
    required this.allDrives,
    required this.savedSafTree,
    required this.allBidirectionalMidiPorts,
    required this.candidates,
    required this.signature,
  });

  /// All detected USB drives (including generic non-SonicIR drives for manual selection).
  final List<DetectedDrive> allDrives;

  /// Persisted Android SAF tree status when running on Android, otherwise `null`.
  final SafTreeInfo? savedSafTree;

  /// All discovered bidirectional OS MIDI ports.
  final List<MidiPortInfo> allBidirectionalMidiPorts;

  /// Filtered candidate devices (SonicIR drives + likely M-Vave MIDI endpoints).
  final List<DetectedDeviceCandidate> candidates;

  /// Canonical sorted candidate ID signature (`id1|id2|...`, empty when 0).
  final String signature;
}

/// Outcome action produced by [DeviceConnectionCoordinator.poll].
enum DeviceCoordinatorActionKind {
  none,
  autoConnect,
  promptConflict,
  activeDeviceDisconnected,
  deferredWhileBusy,
}

/// Action decision returned from [DeviceConnectionCoordinator.poll].
class DeviceCoordinatorDecision {
  const DeviceCoordinatorDecision({
    required this.kind,
    required this.snapshot,
    this.targetCandidate,
    this.conflictCandidates = const <DetectedDeviceCandidate>[],
    this.disconnectedDevice,
    this.noticeMessage,
  });

  final DeviceCoordinatorActionKind kind;
  final DevicePollSnapshot snapshot;
  final DetectedDeviceCandidate? targetCandidate;
  final List<DetectedDeviceCandidate> conflictCandidates;
  final DetectedDeviceCandidate? disconnectedDevice;
  final String? noticeMessage;
}

/// Coordinates unified detection, auto-connection, conflict resolution,
/// manual Disconnect suppression, and hot-unplug transitions across SonicIR
/// USB storage drives and M-Vave IR Box USB-MIDI ports.
class DeviceConnectionCoordinator {
  DeviceConnectionCoordinator({
    required SonicIrDriveScanner scanUsbDrives,
    required MidiPortEnumerator enumerateMidiPorts,
    SafTreeReader? readSavedSafTree,
    DiagnosticLogger? logger,
  })  : _scanUsbDrives = scanUsbDrives,
        _enumerateMidiPorts = enumerateMidiPorts,
        _readSavedSafTree = readSavedSafTree,
        _logger = logger ?? DiagnosticLogger.instance;

  final SonicIrDriveScanner _scanUsbDrives;
  final MidiPortEnumerator _enumerateMidiPorts;
  final SafTreeReader? _readSavedSafTree;
  final DiagnosticLogger _logger;

  DetectedDeviceCandidate? _activeDevice;
  DevicePollSnapshot? _lastSnapshot;

  // Previous poll state for transition-only logging.
  List<DetectedDrive> _lastAllDrives = const <DetectedDrive>[];
  Map<String, MidiPortInfo> _lastMvavePortsById = <String, MidiPortInfo>{};

  // Deduplication and suppression state.
  String _lastSignature = '';
  int _lastCandidateCount = 0;
  String? _handledConflictSignature;
  String? _lastDeferredNoticeSignature;
  final Set<String> _suppressedDeviceIds = <String>{};

  /// Currently connected candidate device tracked by the coordinator.
  DetectedDeviceCandidate? get activeDevice => _activeDevice;

  /// Latest unified poll snapshot, or `null` before the first poll.
  DevicePollSnapshot? get lastSnapshot => _lastSnapshot;

  /// Builds the canonical sorted signature string for [candidates].
  static String buildSignature(Iterable<DetectedDeviceCandidate> candidates) {
    final ids = candidates.map((c) => c.id).toSet().toList()..sort();
    return ids.join('|');
  }

  /// Marks [candidate] as actively connected and clears any suppression on it.
  void markConnected(DetectedDeviceCandidate candidate) {
    _activeDevice = candidate;
    _suppressedDeviceIds.remove(candidate.id);
    if (_lastCandidateCount >= 2 && _lastSignature.isNotEmpty) {
      _handledConflictSignature = _lastSignature;
    }
  }

  /// Marks a user-initiated Disconnect so the device stays disconnected until
  /// unplugged and replugged or manually reconnected/scanned.
  void markManuallyDisconnected({String? deviceId}) {
    final targetId = deviceId ?? _activeDevice?.id;
    _activeDevice = null;
    if (targetId != null && targetId.isNotEmpty) {
      _suppressedDeviceIds.add(targetId);
    }
    if (_lastCandidateCount >= 2 && _lastSignature.isNotEmpty) {
      _handledConflictSignature = _lastSignature;
    }
  }

  /// Suppresses auto-connect retries for [deviceId] after an automatic open
  /// attempt fails (e.g., busy MIDI port) until replugged or manually retried.
  void markAutoConnectFailed(String deviceId) {
    if (deviceId.isNotEmpty) {
      _suppressedDeviceIds.add(deviceId);
    }
  }

  /// Records that the conflict dialog for [signature] was resolved by choosing
  /// [chosen] or dismissed ("Decide Later").
  void markConflictHandled(
    String signature, {
    DetectedDeviceCandidate? chosen,
  }) {
    _handledConflictSignature = signature;
    if (chosen != null) {
      _suppressedDeviceIds.remove(chosen.id);
    }
  }

  /// Clears active device tracking without adding manual suppression (e.g.,
  /// after an unexpected transport disconnect event).
  void clearActiveDevice() {
    _activeDevice = null;
  }

  /// Suppresses currently attached candidates after the user manually switches
  /// hardware profiles so background polling does not immediately switch back.
  void suppressCurrentDevicesForManualProfileSwitch() {
    _activeDevice = null;
    final snapshot = _lastSnapshot;
    if (snapshot != null) {
      for (final candidate in snapshot.candidates) {
        _suppressedDeviceIds.add(candidate.id);
      }
      if (snapshot.candidates.length >= 2) {
        _handledConflictSignature = snapshot.signature;
      }
    }
  }

  /// Polls USB drives and MIDI ports once, logs only state transitions, and
  /// returns the next action the UI should take.
  Future<DeviceCoordinatorDecision> poll({
    required bool isBusy,
    required bool hasUnsavedEdits,
    bool isManualScan = false,
    bool isConflictDialogOpen = false,
  }) async {
    final savedSaf =
        _readSavedSafTree != null ? await _readSavedSafTree() : null;
    final rawDrives = await _scanUsbDrives();
    final allDrives = UsbDriveService.sortDetectedDrives(rawDrives);

    final rawMidiPorts = await _enumerateMidiPorts();
    final bidirMidiPorts = rawMidiPorts
        .where((p) => p.isInput && p.isOutput)
        .toList(growable: false);
    final mvavePorts = MvavePortMatcher.prioritizePorts(
      bidirMidiPorts
          .where((p) => MvavePortMatcher.isLikelyMvavePortName(p.name))
          .toList(growable: false),
    );

    final candidates = <DetectedDeviceCandidate>[
      for (final drive in allDrives)
        if (drive.looksLikeSonicIr || drive.isSaf)
          DetectedDeviceCandidate.fromSonicIrDrive(drive),
      for (final port in mvavePorts)
        DetectedDeviceCandidate.fromMvavePort(port),
    ];

    final signature = buildSignature(candidates);
    final snapshot = DevicePollSnapshot(
      allDrives: allDrives,
      savedSafTree: savedSaf,
      allBidirectionalMidiPorts: bidirMidiPorts,
      candidates: candidates,
      signature: signature,
    );

    _logTransitions(allDrives: allDrives, mvavePorts: mvavePorts);
    _lastAllDrives = allDrives;
    _lastMvavePortsById = <String, MidiPortInfo>{
      for (final port in mvavePorts) port.id: port,
    };
    _lastSnapshot = snapshot;

    final currentCandidateIds = candidates.map((c) => c.id).toSet();

    // Unplugging a previously suppressed device clears its suppression so
    // replugging it later allows automatic connection again.
    _suppressedDeviceIds.removeWhere((id) => !currentCandidateIds.contains(id));

    if (signature != _lastSignature) {
      _handledConflictSignature = null;
      _lastDeferredNoticeSignature = null;
      _lastSignature = signature;
      _lastCandidateCount = candidates.length;
    }

    if (isManualScan) {
      _handledConflictSignature = null;
      _suppressedDeviceIds.clear();
      _lastDeferredNoticeSignature = null;
    }

    final blockedByActivity = isBusy || hasUnsavedEdits;

    // 1. Hot-unplug check for the currently connected device.
    final active = _activeDevice;
    if (active != null && !currentCandidateIds.contains(active.id)) {
      _logger.warn(
        active.family == DetectedDeviceFamily.sonicIr
            ? LogCategory.usb
            : LogCategory.midi,
        'Active device disconnected: ${active.displayLabel} (${active.endpoint}).',
      );
      _activeDevice = null;
      _handledConflictSignature = null;

      DetectedDeviceCandidate? nextSingle;
      List<DetectedDeviceCandidate> nextConflict = const <DetectedDeviceCandidate>[];
      if (!blockedByActivity) {
        if (candidates.length == 1 &&
            !_suppressedDeviceIds.contains(candidates.first.id)) {
          nextSingle = candidates.first;
        } else if (candidates.length >= 2 && !isConflictDialogOpen) {
          nextConflict = candidates;
        }
      }

      return DeviceCoordinatorDecision(
        kind: DeviceCoordinatorActionKind.activeDeviceDisconnected,
        snapshot: snapshot,
        disconnectedDevice: active,
        targetCandidate: nextSingle,
        conflictCandidates: nextConflict,
      );
    }

    // 2. Active device is still present.
    if (active != null) {
      if (candidates.length >= 2 &&
          (isManualScan ||
              (!isConflictDialogOpen &&
                  _handledConflictSignature != signature))) {
        if (blockedByActivity && !isManualScan) {
          return _defer(
            snapshot,
            'Multiple devices detected (${candidates.length}). '
            'Finish or save your current work to switch devices.',
          );
        }
        return DeviceCoordinatorDecision(
          kind: DeviceCoordinatorActionKind.promptConflict,
          snapshot: snapshot,
          conflictCandidates: candidates,
        );
      }
      return DeviceCoordinatorDecision(
        kind: DeviceCoordinatorActionKind.none,
        snapshot: snapshot,
      );
    }

    // 3. No active device connected.
    if (candidates.isEmpty) {
      return DeviceCoordinatorDecision(
        kind: DeviceCoordinatorActionKind.none,
        snapshot: snapshot,
      );
    }

    if (candidates.length == 1) {
      final candidate = candidates.first;
      if (!isManualScan && _suppressedDeviceIds.contains(candidate.id)) {
        return DeviceCoordinatorDecision(
          kind: DeviceCoordinatorActionKind.none,
          snapshot: snapshot,
        );
      }
      if (blockedByActivity) {
        return _defer(
          snapshot,
          'Detected ${candidate.displayLabel}. Finish or save your current work '
          'before switching automatically.',
        );
      }
      return DeviceCoordinatorDecision(
        kind: DeviceCoordinatorActionKind.autoConnect,
        snapshot: snapshot,
        targetCandidate: candidate,
      );
    }

    // 4. Two or more candidate devices detected simultaneously.
    if (isConflictDialogOpen) {
      return DeviceCoordinatorDecision(
        kind: DeviceCoordinatorActionKind.none,
        snapshot: snapshot,
      );
    }
    if (!isManualScan && _handledConflictSignature == signature) {
      return DeviceCoordinatorDecision(
        kind: DeviceCoordinatorActionKind.none,
        snapshot: snapshot,
      );
    }
    if (blockedByActivity) {
      return _defer(
        snapshot,
        '${candidates.length} devices detected. Finish or save your current work '
        'or click Switch Device to choose.',
      );
    }
    return DeviceCoordinatorDecision(
      kind: DeviceCoordinatorActionKind.promptConflict,
      snapshot: snapshot,
      conflictCandidates: candidates,
    );
  }

  DeviceCoordinatorDecision _defer(
    DevicePollSnapshot snapshot,
    String message,
  ) {
    final shouldEmitNotice = _lastDeferredNoticeSignature != snapshot.signature;
    _lastDeferredNoticeSignature = snapshot.signature;
    return DeviceCoordinatorDecision(
      kind: DeviceCoordinatorActionKind.deferredWhileBusy,
      snapshot: snapshot,
      noticeMessage: shouldEmitNotice ? message : null,
    );
  }

  void _logTransitions({
    required List<DetectedDrive> allDrives,
    required List<MidiPortInfo> mvavePorts,
  }) {
    final prevDrivePaths = _lastAllDrives.map((d) => d.path).toSet();
    final currDrivePaths = allDrives.map((d) => d.path).toSet();
    for (final drive in allDrives) {
      if (!prevDrivePaths.contains(drive.path)) {
        _logger.info(
          LogCategory.usb,
          'USB drive mounted: ${drive.label}'
          '${drive.looksLikeSonicIr ? ' [SonicIR]' : ''} (${drive.path})',
        );
      }
    }
    for (final drive in _lastAllDrives) {
      if (!currDrivePaths.contains(drive.path)) {
        _logger.info(
          LogCategory.usb,
          'USB drive unmounted: ${drive.label} (${drive.path})',
        );
      }
    }

    final currMidiById = <String, MidiPortInfo>{
      for (final port in mvavePorts) port.id: port,
    };
    for (final port in mvavePorts) {
      if (!_lastMvavePortsById.containsKey(port.id)) {
        _logger.info(
          LogCategory.midi,
          'M-Vave USB-MIDI port detected: ${port.name} (${port.id}).',
        );
      }
    }
    for (final prev in _lastMvavePortsById.values) {
      if (!currMidiById.containsKey(prev.id)) {
        _logger.info(
          LogCategory.midi,
          'M-Vave USB-MIDI port removed: ${prev.name} (${prev.id}).',
        );
      }
    }
  }
}

