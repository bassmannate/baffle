/// Hardware target profile describing an Impulse Response loader pedal's
/// audio format constraints, slot layout, filename conventions, and transport.
class DeviceProfile {
  const DeviceProfile({
    required this.id,
    required this.name,
    required this.manufacturer,
    required this.sampleRate,
    required this.bitDepth,
    required this.channels,
    required this.sampleLength,
    required this.slotCount,
    this.zeroPadSlotPrefix = true,
    this.slotPrefixSeparator = ' ',
    this.indexFilesToDelete = const <String>[],
    this.supportsUsbMassStorage = true,
    this.supportsBakedToneShaping = true,
    this.hardwareCompanionToneControls = false,
    this.isHardwareVerified = false,
    this.verificationNote = '',
    this.comingSoon = false,
    this.description = '',
  });

  /// Stable identifier for this hardware profile.
  final String id;

  /// Human-readable pedal name displayed in the UI.
  final String name;

  /// Hardware manufacturer name.
  final String manufacturer;

  /// Required output WAV sample rate in Hz (e.g., 44100).
  final int sampleRate;

  /// Required output WAV bit depth (e.g., 24).
  final int bitDepth;

  /// Required channel count (1 for mono).
  final int channels;

  /// Required Impulse Response sample frame length (e.g., 1024 or 2048).
  final int sampleLength;

  /// Number of selectable IR dial/preset slots on the device.
  final int slotCount;

  /// Whether slot numbers are zero-padded to two digits (e.g., `01`..`11`).
  final bool zeroPadSlotPrefix;

  /// Separator inserted between the slot number and clean IR name.
  final String slotPrefixSeparator;

  /// Root index/cache filenames deleted on sync to trigger pedal re-indexing.
  final List<String> indexFilesToDelete;

  /// Whether this pedal exposes a USB mass-storage volume for IR syncing.
  final bool supportsUsbMassStorage;

  /// Whether Baffle can pre-bake optional HPF/LPF/3-band EQ tone shaping into
  /// exported IR WAVs for this target.
  final bool supportsBakedToneShaping;

  /// Whether the target hardware concept includes companion/on-device tone
  /// controls (e.g., HPF/LPF/EQ) whose protocol may be supported in future
  /// releases once hardware-verified.
  final bool hardwareCompanionToneControls;

  /// True only when slot count, filename conventions, index cache behavior,
  /// and transport have been confirmed against real hardware.
  final bool isHardwareVerified;

  /// Human-readable hardware verification status note for UI and diagnostics.
  final String verificationNote;

  /// Whether support for this device is planned for a future release.
  final bool comingSoon;

  /// Short summary of the target format and transport.
  final String description;

  /// Expected exact byte size of an encoded standard 44-byte-header PCM WAV
  /// matching this profile (`3116` bytes for Sonicake SonicIR).
  int get expectedWavByteSize => 44 + sampleLength * channels * (bitDepth ~/ 8);

  /// Formats the slot prefix for [slotNumber] (`"01 "` through `"11 "` on SonicIR).
  String formatSlotPrefix(int slotNumber) {
    if (slotNumber < 1 || slotNumber > slotCount) {
      throw RangeError.range(slotNumber, 1, slotCount, 'slotNumber');
    }
    final numPart =
        zeroPadSlotPrefix ? slotNumber.toString().padLeft(2, '0') : '$slotNumber';
    return '$numPart$slotPrefixSeparator';
  }

  /// Formats the full target root filename for [slotNumber] and [cleanName].
  String formatTargetFileName(int slotNumber, String cleanName) {
    final trimmed = cleanName.trim();
    final safeName = trimmed.isEmpty ? 'IR_$slotNumber' : trimmed;
    return '${formatSlotPrefix(slotNumber)}$safeName.wav';
  }

  /// Active default profile for Sonicake SonicIR (11 dial slots, USB mass storage).
  static const DeviceProfile sonicakeSonicIr = DeviceProfile(
    id: 'sonicake_sonic_ir',
    name: 'Sonicake SonicIR',
    manufacturer: 'Sonicake',
    sampleRate: 44100,
    bitDepth: 24,
    channels: 1,
    sampleLength: 1024,
    slotCount: 11,
    zeroPadSlotPrefix: true,
    slotPrefixSeparator: ' ',
    indexFilesToDelete: <String>['FILELIST'],
    supportsUsbMassStorage: true,
    supportsBakedToneShaping: true,
    hardwareCompanionToneControls: false,
    isHardwareVerified: true,
    verificationNote: 'Hardware-verified USB mass-storage profile.',
    comingSoon: false,
    description: '11 slots · 44.1 kHz / 24-bit Mono / 1024 smp · USB Drive',
  );

  /// Unverified placeholder profile for M-Vave IR Box.
  ///
  /// Only the 2048-sample / 44.1 kHz target placeholder and companion
  /// HPF/LPF/EQ concept are modeled here. Slot count, filename prefix, volume
  /// label, index filename, and USB/BLE/MIDI transport remain unverified and
  /// pending direct hardware confirmation.
  static const DeviceProfile mvaveIrBox = DeviceProfile(
    id: 'mvave_ir_box',
    name: 'M-Vave IR Box',
    manufacturer: 'M-Vave',
    sampleRate: 44100,
    bitDepth: 24,
    channels: 1,
    sampleLength: 2048,
    slotCount: 32, // Placeholder only — pending hardware confirmation.
    zeroPadSlotPrefix: true, // Placeholder only — pending hardware confirmation.
    slotPrefixSeparator: ' ', // Placeholder only — pending hardware confirmation.
    indexFilesToDelete: <String>[], // Pending hardware confirmation.
    supportsUsbMassStorage: false, // Transport protocol pending confirmation.
    supportsBakedToneShaping: true,
    hardwareCompanionToneControls: true,
    isHardwareVerified: false,
    verificationNote:
        'Placeholder — pending hardware verification (slot count, naming, volume label, index file, and USB/BLE/MIDI protocol unconfirmed).',
    comingSoon: true,
    description:
        'Placeholder — pending hardware verification · 44.1 kHz / 24-bit Mono / 2048 smp target · companion HPF / LPF / EQ concept',
  );

  /// All registered hardware profiles in UI display order.
  static const List<DeviceProfile> allProfiles = <DeviceProfile>[
    sonicakeSonicIr,
    mvaveIrBox,
  ];

  /// Default active hardware profile.
  static const DeviceProfile defaultProfile = sonicakeSonicIr;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DeviceProfile &&
          runtimeType == other.runtimeType &&
          id == other.id;

  @override
  int get hashCode => id.hashCode;
}

