import 'device_profile.dart';

/// Lifecycle status of an Impulse Response dial slot.
enum SlotStatus {
  /// No IR assigned to this slot.
  empty,

  /// Existing valid IR currently stored on the pedal matching its slot filename.
  onPedal,

  /// Local source WAV queued for DSP conversion and sync to the pedal.
  pendingConvert,

  /// Existing valid pedal IR whose slot number or display name has changed.
  renamed,

  /// Existing file on the pedal drive is 0 bytes or fails WAV validation.
  corrupt,
}

/// Alias for [IrSlot] supporting slot-entry terminology.
typedef SlotEntry = IrSlot;

const Object _unset = Object();

/// Immutable state for a single hardware dial slot (1-based).
class IrSlot {
  const IrSlot({
    required this.slotNumber,
    this.displayName = '',
    this.sourceFilePath,
    this.existingDriveFileName,
    this.status = SlotStatus.empty,
    this.errorMessage,
    this.existingFileSizeBytes,
  });

  /// Creates an empty slot for [slotNumber].
  factory IrSlot.empty(int slotNumber) => IrSlot(slotNumber: slotNumber);

  /// 1-based hardware dial slot index (e.g., 1..11 for SonicIR).
  final int slotNumber;

  /// Clean, prefix-free, FAT32/exFAT-safe IR name (without `.wav`).
  final String displayName;

  /// Local filesystem path to a source WAV awaiting conversion (`pendingConvert`).
  final String? sourceFilePath;

  /// Original root filename found on the pedal drive when scanned.
  final String? existingDriveFileName;

  /// Current synchronization status of this slot.
  final SlotStatus status;

  /// Diagnostic details when [status] is [SlotStatus.corrupt].
  final String? errorMessage;

  /// Byte length on the pedal drive when scanned, if applicable.
  final int? existingFileSizeBytes;

  bool get isEmpty => status == SlotStatus.empty;

  bool get isActive =>
      status == SlotStatus.onPedal ||
      status == SlotStatus.pendingConvert ||
      status == SlotStatus.renamed;

  /// Zero-padded two-digit slot label (`"01"`..`"11"`).
  String get formattedSlotNumber => slotNumber.toString().padLeft(2, '0');

  /// Computes the target root filename for [profile], or `null` if inactive.
  String? targetFileName(DeviceProfile profile) {
    if (!isActive) {
      return null;
    }
    final clean = sanitizeDisplayName(
      displayName,
      stripLeadingPrefix: false,
      fallback: 'IR_$formattedSlotNumber',
    );
    return profile.formatTargetFileName(slotNumber, clean);
  }

  /// Returns an updated copy of this slot. Passing `null` to nullable fields
  /// clears them; omitting them retains their current values.
  IrSlot copyWith({
    int? slotNumber,
    String? displayName,
    Object? sourceFilePath = _unset,
    Object? existingDriveFileName = _unset,
    SlotStatus? status,
    Object? errorMessage = _unset,
    Object? existingFileSizeBytes = _unset,
  }) {
    return IrSlot(
      slotNumber: slotNumber ?? this.slotNumber,
      displayName: displayName ?? this.displayName,
      sourceFilePath: identical(sourceFilePath, _unset)
          ? this.sourceFilePath
          : sourceFilePath as String?,
      existingDriveFileName: identical(existingDriveFileName, _unset)
          ? this.existingDriveFileName
          : existingDriveFileName as String?,
      status: status ?? this.status,
      errorMessage: identical(errorMessage, _unset)
          ? this.errorMessage
          : errorMessage as String?,
      existingFileSizeBytes: identical(existingFileSizeBytes, _unset)
          ? this.existingFileSizeBytes
          : existingFileSizeBytes as int?,
    );
  }

  static final RegExp _trailingWavExt = RegExp(r'\.wav$', caseSensitive: false);
  static final RegExp _illegalFat32Chars = RegExp(r'[\\/:*?"<>|\x00-\x1F]');
  static final RegExp _multiWhitespace = RegExp(r'\s+');
  static final RegExp _leadingNumericPrefix = RegExp(
    r'^(?:0\d{2}|\d{1,2})(?:\s*[-_.]\s*|\s+)',
  );
  static final RegExp _trailingDotsOrSpaces = RegExp(r'[.\s]+$');

  /// Extracts the final filename segment from a POSIX or Windows path.
  static String extractBaseName(String filePath) {
    final segments = filePath.split(RegExp(r'[/\\]'));
    for (int i = segments.length - 1; i >= 0; i--) {
      if (segments[i].isNotEmpty) {
        return segments[i];
      }
    }
    return '';
  }

  /// Sanitizes a raw IR name or filename for FAT32/exFAT dial slot storage:
  /// - Trims whitespace and removes any trailing `.wav` extension
  /// - Strips illegal FAT32/exFAT characters (`\ / : * ? " < > |`)
  /// - Optionally strips leading numeric prefixes (`"01 "`, `"12_"`, `"03-"`)
  ///   while preserving cabinet/amp names such as `"4x12 V30"` or `"5150 Lead"`
  static String sanitizeDisplayName(
    String rawName, {
    bool stripLeadingPrefix = true,
    String fallback = '',
  }) {
    String name = rawName.trim();
    name = name.replaceFirst(_trailingWavExt, '');
    name = name.replaceAll(_illegalFat32Chars, '');
    name = name.replaceAll(_multiWhitespace, ' ').trim();

    if (stripLeadingPrefix) {
      while (_leadingNumericPrefix.hasMatch(name)) {
        final stripped = name.replaceFirst(_leadingNumericPrefix, '').trim();
        if (stripped.isEmpty) {
          break;
        }
        name = stripped;
      }
    }

    name = name.replaceAll(_trailingDotsOrSpaces, '').trim();
    if (name.isEmpty) {
      return fallback;
    }
    return name;
  }

  /// Extracts the basename from [filePath] and returns a sanitized display name
  /// with any prior numeric prefix removed.
  static String sanitizeFromFilePath(
    String filePath, {
    String fallback = 'Untitled',
  }) {
    final baseName = extractBaseName(filePath);
    return sanitizeDisplayName(
      baseName,
      stripLeadingPrefix: true,
      fallback: fallback,
    );
  }
}

