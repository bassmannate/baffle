import 'package:baffle/midi/midi_transport.dart';
import 'package:baffle/services/device_connection_coordinator.dart';
import 'package:baffle/services/diagnostic_logger.dart';
import 'package:baffle/services/usb_drive_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const sonicIrA = DetectedDrive(
    path: '/media/user/SONICIR_A',
    label: 'SONICIR_A',
    looksLikeSonicIr: true,
  );
  const sonicIrB = DetectedDrive(
    path: '/media/user/SONICIR_B',
    label: 'SONICIR_B',
    looksLikeSonicIr: true,
  );
  const genericUsb = DetectedDrive(
    path: '/media/user/GENERIC_USB',
    label: 'GENERIC_USB',
    looksLikeSonicIr: false,
  );
  const mvaveA = MidiPortInfo(
    id: 'hw:1,0,0',
    name: 'SINCO MIDI 1 (hw:1,0,0)',
    isInput: true,
    isOutput: true,
  );
  const mvaveB = MidiPortInfo(
    id: 'hw:2,0,0',
    name: 'USB-Midi 2 (hw:2,0,0)',
    isInput: true,
    isOutput: true,
  );
  const unrelatedMidi = MidiPortInfo(
    id: 'hw:0,0,0',
    name: 'Midi Through Port-0',
    isInput: true,
    isOutput: true,
  );
  const inputOnlyMvave = MidiPortInfo(
    id: 'in:3',
    name: 'SINCO Input Only',
    isInput: true,
    isOutput: false,
  );

  late List<DetectedDrive> drives;
  late List<MidiPortInfo> midiPorts;
  late DiagnosticLogger logger;
  late DeviceConnectionCoordinator coordinator;

  setUp(() {
    drives = <DetectedDrive>[];
    midiPorts = <MidiPortInfo>[];
    logger = DiagnosticLogger(capacity: 100);
    coordinator = DeviceConnectionCoordinator(
      scanUsbDrives: () async => List<DetectedDrive>.from(drives),
      enumerateMidiPorts: () async => List<MidiPortInfo>.from(midiPorts),
      logger: logger,
    );
  });

  test('0 devices stays idle with no dialog or auto-connect', () async {
    drives = <DetectedDrive>[genericUsb];
    midiPorts = <MidiPortInfo>[unrelatedMidi, inputOnlyMvave];

    final decision = await coordinator.poll(
      isBusy: false,
      hasUnsavedEdits: false,
    );

    expect(decision.kind, DeviceCoordinatorActionKind.none);
    expect(decision.snapshot.candidates, isEmpty);
    expect(decision.snapshot.allDrives, hasLength(1));
    expect(decision.targetCandidate, isNull);
    expect(decision.conflictCandidates, isEmpty);
  });

  test('1 SonicIR drive auto-connects even alongside a generic USB drive', () async {
    drives = <DetectedDrive>[genericUsb, sonicIrA];

    final decision = await coordinator.poll(
      isBusy: false,
      hasUnsavedEdits: false,
    );

    expect(decision.kind, DeviceCoordinatorActionKind.autoConnect);
    expect(decision.targetCandidate?.family, DetectedDeviceFamily.sonicIr);
    expect(decision.targetCandidate?.endpoint, sonicIrA.path);
  });

  test('1 matching M-Vave port auto-connects and ignores unrelated/unidirectional ports', () async {
    midiPorts = <MidiPortInfo>[unrelatedMidi, inputOnlyMvave, mvaveA];

    final decision = await coordinator.poll(
      isBusy: false,
      hasUnsavedEdits: false,
    );

    expect(decision.kind, DeviceCoordinatorActionKind.autoConnect);
    expect(decision.targetCandidate?.family, DetectedDeviceFamily.mvaveIrBox);
    expect(decision.targetCandidate?.endpoint, mvaveA.id);
  });

  test('conflict case 1: SonicIR + M-Vave prompts conflict with both', () async {
    drives = <DetectedDrive>[sonicIrA];
    midiPorts = <MidiPortInfo>[mvaveA];

    final decision = await coordinator.poll(
      isBusy: false,
      hasUnsavedEdits: false,
    );

    expect(decision.kind, DeviceCoordinatorActionKind.promptConflict);
    expect(decision.conflictCandidates, hasLength(2));
    expect(
      decision.conflictCandidates.map((c) => c.family).toSet(),
      <DetectedDeviceFamily>{
        DetectedDeviceFamily.sonicIr,
        DetectedDeviceFamily.mvaveIrBox,
      },
    );
  });

  test('conflict case 2: 2 M-Vave endpoints prompts conflict with both', () async {
    midiPorts = <MidiPortInfo>[mvaveA, mvaveB];

    final decision = await coordinator.poll(
      isBusy: false,
      hasUnsavedEdits: false,
    );

    expect(decision.kind, DeviceCoordinatorActionKind.promptConflict);
    expect(decision.conflictCandidates, hasLength(2));
    expect(
      decision.conflictCandidates.map((c) => c.endpoint).toSet(),
      <String>{mvaveA.id, mvaveB.id},
    );
  });

  test('conflict case 3: 2 SonicIR candidate drives prompts conflict with both', () async {
    drives = <DetectedDrive>[sonicIrA, sonicIrB];

    final decision = await coordinator.poll(
      isBusy: false,
      hasUnsavedEdits: false,
    );

    expect(decision.kind, DeviceCoordinatorActionKind.promptConflict);
    expect(decision.conflictCandidates, hasLength(2));
    expect(
      decision.conflictCandidates.map((c) => c.endpoint).toSet(),
      <String>{sonicIrA.path, sonicIrB.path},
    );
  });

  test('deduplicates handled conflict signature until device set changes or manual scan', () async {
    drives = <DetectedDrive>[sonicIrA];
    midiPorts = <MidiPortInfo>[mvaveA];

    final first = await coordinator.poll(isBusy: false, hasUnsavedEdits: false);
    expect(first.kind, DeviceCoordinatorActionKind.promptConflict);

    // Dismiss ("Decide Later")
    coordinator.markConflictHandled(first.snapshot.signature);

    // Repeated polls with same set must NOT re-prompt
    final repeat1 = await coordinator.poll(isBusy: false, hasUnsavedEdits: false);
    final repeat2 = await coordinator.poll(isBusy: false, hasUnsavedEdits: false);
    expect(repeat1.kind, DeviceCoordinatorActionKind.none);
    expect(repeat2.kind, DeviceCoordinatorActionKind.none);

    // Manual scan re-opens conflict prompt
    final manual = await coordinator.poll(
      isBusy: false,
      hasUnsavedEdits: false,
      isManualScan: true,
    );
    expect(manual.kind, DeviceCoordinatorActionKind.promptConflict);

    // Choosing a device also deduplicates on subsequent polls
    coordinator.markConflictHandled(
      manual.snapshot.signature,
      chosen: manual.conflictCandidates.first,
    );
    coordinator.markConnected(manual.conflictCandidates.first);
    final afterChoice = await coordinator.poll(
      isBusy: false,
      hasUnsavedEdits: false,
    );
    expect(afterChoice.kind, DeviceCoordinatorActionKind.none);

    // Adding a third device changes signature and re-prompts
    midiPorts = <MidiPortInfo>[mvaveA, mvaveB];
    final changed = await coordinator.poll(isBusy: false, hasUnsavedEdits: false);
    expect(changed.kind, DeviceCoordinatorActionKind.promptConflict);
    expect(changed.conflictCandidates, hasLength(3));
  });

  test('manual Disconnect suppresses auto-reconnect until replugged or manual scan', () async {
    midiPorts = <MidiPortInfo>[mvaveA];

    final first = await coordinator.poll(isBusy: false, hasUnsavedEdits: false);
    expect(first.kind, DeviceCoordinatorActionKind.autoConnect);
    coordinator.markConnected(first.targetCandidate!);

    coordinator.markManuallyDisconnected();

    // Still plugged in -> stays disconnected
    final poll1 = await coordinator.poll(isBusy: false, hasUnsavedEdits: false);
    final poll2 = await coordinator.poll(isBusy: false, hasUnsavedEdits: false);
    expect(poll1.kind, DeviceCoordinatorActionKind.none);
    expect(poll2.kind, DeviceCoordinatorActionKind.none);

    // Unplug then replug -> auto-connects again
    midiPorts = <MidiPortInfo>[];
    await coordinator.poll(isBusy: false, hasUnsavedEdits: false);
    midiPorts = <MidiPortInfo>[mvaveA];
    final replug = await coordinator.poll(isBusy: false, hasUnsavedEdits: false);
    expect(replug.kind, DeviceCoordinatorActionKind.autoConnect);

    // Manual disconnect followed by manual scan also clears suppression
    coordinator.markConnected(replug.targetCandidate!);
    coordinator.markManuallyDisconnected();
    final manual = await coordinator.poll(
      isBusy: false,
      hasUnsavedEdits: false,
      isManualScan: true,
    );
    expect(manual.kind, DeviceCoordinatorActionKind.autoConnect);
  });

  test('busy and unsaved-edit suppression defers switch/dialog and emits notice once', () async {
    drives = <DetectedDrive>[sonicIrA];
    final first = await coordinator.poll(isBusy: true, hasUnsavedEdits: false);
    expect(first.kind, DeviceCoordinatorActionKind.deferredWhileBusy);
    expect(first.noticeMessage, isNotNull);

    final second = await coordinator.poll(isBusy: true, hasUnsavedEdits: false);
    expect(second.kind, DeviceCoordinatorActionKind.deferredWhileBusy);
    expect(second.noticeMessage, isNull);

    // Becomes idle -> auto-connects cleanly
    final idle = await coordinator.poll(isBusy: false, hasUnsavedEdits: false);
    expect(idle.kind, DeviceCoordinatorActionKind.autoConnect);
    coordinator.markConnected(idle.targetCandidate!);

    // Second device arrives while unsaved edits exist -> deferred
    midiPorts = <MidiPortInfo>[mvaveA];
    final dirty = await coordinator.poll(isBusy: false, hasUnsavedEdits: true);
    expect(dirty.kind, DeviceCoordinatorActionKind.deferredWhileBusy);
    expect(dirty.noticeMessage, isNotNull);
  });

  test('hot-unplug resets signature and avoids switching to remaining device when dirty', () async {
    drives = <DetectedDrive>[sonicIrA];
    midiPorts = <MidiPortInfo>[mvaveA];

    final initial = await coordinator.poll(isBusy: false, hasUnsavedEdits: false);
    final sonicCandidate = initial.conflictCandidates
        .firstWhere((c) => c.family == DetectedDeviceFamily.sonicIr);
    coordinator.markConflictHandled(initial.snapshot.signature, chosen: sonicCandidate);
    coordinator.markConnected(sonicCandidate);

    // Unplug SonicIR while user has unsaved edits -> disconnects cleanly without
    // jumping to remaining M-Vave
    drives = <DetectedDrive>[];
    final unpluggedDirty = await coordinator.poll(
      isBusy: false,
      hasUnsavedEdits: true,
    );
    expect(
      unpluggedDirty.kind,
      DeviceCoordinatorActionKind.activeDeviceDisconnected,
    );
    expect(unpluggedDirty.disconnectedDevice?.id, sonicCandidate.id);
    expect(unpluggedDirty.targetCandidate, isNull);
    expect(coordinator.activeDevice, isNull);

    // Once clean, remaining M-Vave auto-connects
    final cleanNext = await coordinator.poll(
      isBusy: false,
      hasUnsavedEdits: false,
    );
    expect(cleanNext.kind, DeviceCoordinatorActionKind.autoConnect);
    expect(cleanNext.targetCandidate?.endpoint, mvaveA.id);
  });

  test('dialog-open guard suppresses duplicate promptConflict actions', () async {
    drives = <DetectedDrive>[sonicIrA];
    midiPorts = <MidiPortInfo>[mvaveA];

    final decision = await coordinator.poll(
      isBusy: false,
      hasUnsavedEdits: false,
      isConflictDialogOpen: true,
    );
    expect(decision.kind, DeviceCoordinatorActionKind.none);
  });

  test('steady-state polling does not spam DiagnosticLogger', () async {
    drives = <DetectedDrive>[sonicIrA];
    midiPorts = <MidiPortInfo>[mvaveA];

    await coordinator.poll(isBusy: false, hasUnsavedEdits: false);
    final afterTransition = logger.length;
    expect(afterTransition, 2); // 1 USB mount + 1 MIDI port detected

    for (int i = 0; i < 6; i++) {
      await coordinator.poll(isBusy: false, hasUnsavedEdits: false);
    }
    expect(logger.length, afterTransition);
  });
}

