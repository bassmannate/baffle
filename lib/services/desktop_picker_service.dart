import 'dart:io';

import '../models/ir_slot.dart';
import 'diagnostic_logger.dart';

/// Injectable process execution callback matching `Process.run(executable, arguments)`.
typedef ProcessRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments,
);

/// Target platform enum for [DesktopPickerService] enabling deterministic tests.
enum DesktopPickerPlatform {
  linux,
  windows,
  macos,
  android,
  other,
}

/// Typed exception thrown when a native desktop file/folder picker fails or no
/// supported dialog tool (`zenity` / `kdialog` on Linux, `powershell.exe` on
/// Windows) is available.
class DesktopPickerException implements Exception {
  const DesktopPickerException(
    this.message, {
    required this.code,
    this.isToolMissing = false,
  });

  final String message;
  final String code;
  final bool isToolMissing;

  @override
  String toString() => 'DesktopPickerException [$code]: $message';
}

/// Zero-dependency `dart:io` native file & directory picker for Linux and Windows.
///
/// - **Linux**: Prefers `zenity`; falls back to `kdialog` if `zenity` is not
///   installed. Throws [DesktopPickerException] with installation instructions
///   when neither tool is available.
/// - **Windows**: Invokes `powershell.exe -NoProfile -NonInteractive -STA` with
///   UTF-8 output encoding and `System.Windows.Forms` dialogs.
/// - **Android / other platforms**: Gracefully returns an empty list / `null`
///   without throwing (Android uses `SafBridge` / SAF instead).
class DesktopPickerService {
  DesktopPickerService({
    ProcessRunner? processRunner,
    DesktopPickerPlatform? platformOverride,
    Map<String, String>? environmentOverride,
    DiagnosticLogger? logger,
  })  : _processRunner = processRunner ?? _defaultProcessRunner,
        _platformOverride = platformOverride,
        _environmentOverride = environmentOverride,
        _logger = logger ?? DiagnosticLogger.instance;

  final ProcessRunner _processRunner;
  final DesktopPickerPlatform? _platformOverride;
  final Map<String, String>? _environmentOverride;
  final DiagnosticLogger _logger;

  static Future<ProcessResult> _defaultProcessRunner(
    String executable,
    List<String> arguments,
  ) {
    return Process.run(executable, arguments);
  }

  /// Active platform resolved from [platformOverride] or `dart:io` [Platform].
  DesktopPickerPlatform get platform {
    if (_platformOverride != null) {
      return _platformOverride;
    }
    if (Platform.isLinux) return DesktopPickerPlatform.linux;
    if (Platform.isWindows) return DesktopPickerPlatform.windows;
    if (Platform.isMacOS) return DesktopPickerPlatform.macos;
    if (Platform.isAndroid) return DesktopPickerPlatform.android;
    return DesktopPickerPlatform.other;
  }

  /// Whether this service supports native desktop dialogs on [platform].
  bool get isSupported =>
      platform == DesktopPickerPlatform.linux ||
      platform == DesktopPickerPlatform.windows;

  Map<String, String> get _env => _environmentOverride ?? Platform.environment;

  String get _linuxHomeDir {
    final home = _env['HOME']?.trim();
    return (home != null && home.isNotEmpty) ? home : '/';
  }

  /// Escapes a string for safe interpolation inside a PowerShell single-quoted
  /// literal (`'...'`), doubling single quotes and normalizing newlines.
  static String escapePowerShellSingleQuoted(String value) {
    return value
        .replaceAll('\r', '')
        .replaceAll('\n', ' ')
        .replaceAll("'", "''");
  }

  /// Opens a native desktop file dialog filtered to `.wav` / `.WAV` files.
  ///
  /// Returns an empty list on user cancellation or unsupported platforms
  /// (such as Android, which continues to use SAF).
  Future<List<String>> pickWavFiles({
    bool allowMultiple = true,
    String? initialDirectory,
    String? title,
  }) async {
    final activePlatform = platform;
    if (!isSupported) {
      _logger.debug(
        LogCategory.app,
        'Desktop WAV picker skipped on unsupported platform (${activePlatform.name}).',
      );
      return const <String>[];
    }

    final trimmedInitial = _normalizeOptionalString(initialDirectory);
    final effectiveTitle = _normalizeOptionalString(title) ??
        (allowMultiple ? 'Select IR WAV Files' : 'Select IR WAV File');

    _logger.debug(
      LogCategory.app,
      'Opening desktop WAV picker (${activePlatform.name}, '
      'allowMultiple=$allowMultiple'
      '${trimmedInitial != null ? ', initialDirectory="$trimmedInitial"' : ''}).',
    );

    if (activePlatform == DesktopPickerPlatform.linux) {
      return _pickWavFilesLinux(
        allowMultiple: allowMultiple,
        initialDirectory: trimmedInitial,
        title: effectiveTitle,
      );
    }

    return _pickWavFilesWindows(
      allowMultiple: allowMultiple,
      initialDirectory: trimmedInitial,
      title: effectiveTitle,
    );
  }

  /// Opens a native desktop directory selection dialog.
  ///
  /// Returns `null` on user cancellation or unsupported platforms (such as
  /// Android, which continues to use SAF).
  Future<String?> pickDirectory({
    String? initialDirectory,
    String? title,
  }) async {
    final activePlatform = platform;
    if (!isSupported) {
      _logger.debug(
        LogCategory.app,
        'Desktop directory picker skipped on unsupported platform (${activePlatform.name}).',
      );
      return null;
    }

    final trimmedInitial = _normalizeOptionalString(initialDirectory);
    final effectiveTitle =
        _normalizeOptionalString(title) ?? 'Select Folder';

    _logger.debug(
      LogCategory.app,
      'Opening desktop directory picker (${activePlatform.name}, '
      'title="$effectiveTitle"'
      '${trimmedInitial != null ? ', initialDirectory="$trimmedInitial"' : ''}).',
    );

    if (activePlatform == DesktopPickerPlatform.linux) {
      return _pickDirectoryLinux(
        initialDirectory: trimmedInitial,
        title: effectiveTitle,
      );
    }

    return _pickDirectoryWindows(
      initialDirectory: trimmedInitial,
      title: effectiveTitle,
    );
  }

  /// Scans [directoryPath] for immediate `.wav`/`.WAV` files (ignoring OS
  /// metadata entries like `._*`) and returns their full paths in deterministic
  /// case-insensitive alphabetical order.
  Future<List<String>> listWavFilesInDirectory(String directoryPath) async {
    final dir = Directory(directoryPath);
    if (!await dir.exists()) {
      throw FileSystemException(
        'Selected folder does not exist.',
        directoryPath,
      );
    }

    final files = <File>[];
    await for (final entity in dir.list(recursive: false, followLinks: false)) {
      if (entity is! File) {
        continue;
      }
      final name = IrSlot.extractBaseName(entity.path);
      if (name.isEmpty || name.startsWith('._')) {
        continue;
      }
      if (name.toLowerCase().endsWith('.wav')) {
        files.add(entity);
      }
    }

    files.sort((a, b) {
      final aName = IrSlot.extractBaseName(a.path);
      final bName = IrSlot.extractBaseName(b.path);
      final ci = aName.toLowerCase().compareTo(bName.toLowerCase());
      return ci != 0 ? ci : aName.compareTo(bName);
    });

    final paths = files.map((f) => f.path).toList();
    _logger.info(
      LogCategory.app,
      'Found ${paths.length} WAV file(s) in folder "$directoryPath".',
    );
    return paths;
  }

  Future<List<String>> _pickWavFilesLinux({
    required bool allowMultiple,
    required String? initialDirectory,
    required String title,
  }) async {
    final zenityArgs = <String>[
      '--file-selection',
      '--title=$title',
      '--file-filter=WAV Files (*.wav *.WAV) | *.wav *.WAV',
      if (allowMultiple) '--multiple',
      if (allowMultiple) '--separator=\n',
      if (initialDirectory != null)
        '--filename=${_ensureTrailingSeparator(initialDirectory, '/')}',
    ];

    final zenityOutcome = await _tryLinuxPickerCommand('zenity', zenityArgs);
    if (!zenityOutcome.toolMissing) {
      return _finalizeFileSelection(
        toolName: 'zenity',
        outcome: zenityOutcome,
      );
    }

    _logger.debug(
      LogCategory.app,
      'zenity is not installed; falling back to kdialog for WAV picker.',
    );

    final kdialogArgs = <String>[
      '--getopenfilename',
      initialDirectory ?? _linuxHomeDir,
      '*.wav *.WAV | WAV Files',
      if (allowMultiple) '--multiple',
      if (allowMultiple) '--separate-output',
      '--title',
      title,
    ];

    final kdialogOutcome = await _tryLinuxPickerCommand('kdialog', kdialogArgs);
    if (kdialogOutcome.toolMissing) {
      const errorMessage =
          'No native Linux file dialog found (tried zenity and kdialog). '
          'Install one (e.g. "sudo apt install zenity" or "sudo apt install kdialog") '
          'or enter a folder path manually.';
      _logger.error(LogCategory.app, errorMessage);
      throw const DesktopPickerException(
        errorMessage,
        code: 'NO_PICKER_TOOL',
        isToolMissing: true,
      );
    }

    return _finalizeFileSelection(
      toolName: 'kdialog',
      outcome: kdialogOutcome,
    );
  }

  Future<String?> _pickDirectoryLinux({
    required String? initialDirectory,
    required String title,
  }) async {
    final zenityArgs = <String>[
      '--file-selection',
      '--directory',
      '--title=$title',
      if (initialDirectory != null)
        '--filename=${_ensureTrailingSeparator(initialDirectory, '/')}',
    ];

    final zenityOutcome = await _tryLinuxPickerCommand('zenity', zenityArgs);
    if (!zenityOutcome.toolMissing) {
      return _finalizeDirectorySelection(
        toolName: 'zenity',
        outcome: zenityOutcome,
      );
    }

    _logger.debug(
      LogCategory.app,
      'zenity is not installed; falling back to kdialog for directory picker.',
    );

    final kdialogArgs = <String>[
      '--getexistingdirectory',
      initialDirectory ?? _linuxHomeDir,
      '--title',
      title,
    ];

    final kdialogOutcome = await _tryLinuxPickerCommand('kdialog', kdialogArgs);
    if (kdialogOutcome.toolMissing) {
      const errorMessage =
          'No native Linux folder dialog found (tried zenity and kdialog). '
          'Install one (e.g. "sudo apt install zenity" or "sudo apt install kdialog") '
          'or enter a folder path manually.';
      _logger.error(LogCategory.app, errorMessage);
      throw const DesktopPickerException(
        errorMessage,
        code: 'NO_PICKER_TOOL',
        isToolMissing: true,
      );
    }

    return _finalizeDirectorySelection(
      toolName: 'kdialog',
      outcome: kdialogOutcome,
    );
  }

  Future<List<String>> _pickWavFilesWindows({
    required bool allowMultiple,
    required String? initialDirectory,
    required String title,
  }) async {
    final escapedTitle = escapePowerShellSingleQuoted(title);
    final escapedInitial = initialDirectory != null
        ? escapePowerShellSingleQuoted(initialDirectory)
        : '';
    final multiSelect = allowMultiple ? r'$true' : r'$false';

    final script = StringBuffer()
      ..writeln('[Console]::OutputEncoding = [System.Text.Encoding]::UTF8')
      ..writeln('Add-Type -AssemblyName System.Windows.Forms')
      ..writeln(r'$dialog = New-Object System.Windows.Forms.OpenFileDialog')
      ..writeln("\$dialog.Title = '$escapedTitle'")
      ..writeln(
        r"$dialog.Filter = 'WAV Files (*.wav)|*.wav|All Files (*.*)|*.*'",
      )
      ..writeln('\$dialog.Multiselect = $multiSelect');
    if (escapedInitial.isNotEmpty) {
      script.writeln("\$dialog.InitialDirectory = '$escapedInitial'");
    }
    script
      ..writeln(
        r'if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {',
      )
      ..writeln(r'  $dialog.FileNames | ForEach-Object { Write-Output $_ }')
      ..writeln('}');

    final outcome = await _runWindowsPowerShell(script.toString());
    return _finalizeFileSelection(
      toolName: 'powershell.exe',
      outcome: outcome,
    );
  }

  Future<String?> _pickDirectoryWindows({
    required String? initialDirectory,
    required String title,
  }) async {
    final escapedTitle = escapePowerShellSingleQuoted(title);
    final escapedInitial = initialDirectory != null
        ? escapePowerShellSingleQuoted(initialDirectory)
        : '';

    final script = StringBuffer()
      ..writeln('[Console]::OutputEncoding = [System.Text.Encoding]::UTF8')
      ..writeln('Add-Type -AssemblyName System.Windows.Forms')
      ..writeln(
        r'$dialog = New-Object System.Windows.Forms.FolderBrowserDialog',
      )
      ..writeln("\$dialog.Description = '$escapedTitle'");
    if (escapedInitial.isNotEmpty) {
      script.writeln("\$dialog.SelectedPath = '$escapedInitial'");
    }
    script
      ..writeln(
        r'if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {',
      )
      ..writeln(r'  Write-Output $dialog.SelectedPath')
      ..writeln('}');

    final outcome = await _runWindowsPowerShell(script.toString());
    return _finalizeDirectorySelection(
      toolName: 'powershell.exe',
      outcome: outcome,
    );
  }

  Future<_PickerCommandOutcome> _tryLinuxPickerCommand(
    String executable,
    List<String> arguments,
  ) async {
    try {
      final result = await _processRunner(executable, arguments);
      if (result.exitCode == 127) {
        return const _PickerCommandOutcome.toolMissing();
      }
      if (result.exitCode == 1) {
        return const _PickerCommandOutcome.cancelled();
      }
      if (result.exitCode != 0) {
        final stderrText = result.stderr.toString().trim();
        final message =
            '$executable exited with code ${result.exitCode}'
            '${stderrText.isNotEmpty ? ': $stderrText' : '.'}';
        _logger.error(LogCategory.app, 'Desktop picker error: $message');
        throw DesktopPickerException(message, code: 'PICKER_FAILED');
      }
      return _PickerCommandOutcome.success(result.stdout.toString());
    } on ProcessException {
      return const _PickerCommandOutcome.toolMissing();
    }
  }

  Future<_PickerCommandOutcome> _runWindowsPowerShell(String script) async {
    try {
      final result = await _processRunner(
        'powershell.exe',
        <String>[
          '-NoProfile',
          '-NonInteractive',
          '-STA',
          '-Command',
          script,
        ],
      );
      if (result.exitCode == 1) {
        return const _PickerCommandOutcome.cancelled();
      }
      if (result.exitCode != 0) {
        final stderrText = result.stderr.toString().trim();
        final message =
            'Windows picker (powershell.exe) failed with exit code '
            '${result.exitCode}'
            '${stderrText.isNotEmpty ? ': $stderrText' : '.'}';
        _logger.error(LogCategory.app, message);
        throw DesktopPickerException(message, code: 'PICKER_FAILED');
      }
      final stdoutText = result.stdout.toString();
      if (stdoutText.trim().isEmpty) {
        return const _PickerCommandOutcome.cancelled();
      }
      return _PickerCommandOutcome.success(stdoutText);
    } on ProcessException catch (e) {
      final message =
          'Could not launch Windows file picker (powershell.exe): ${e.message}. '
          'You can enter a folder path manually.';
      _logger.error(LogCategory.app, message);
      throw DesktopPickerException(
        message,
        code: 'NO_PICKER_TOOL',
        isToolMissing: true,
      );
    }
  }

  List<String> _finalizeFileSelection({
    required String toolName,
    required _PickerCommandOutcome outcome,
  }) {
    if (outcome.cancelled) {
      _logger.info(
        LogCategory.app,
        'Desktop WAV picker ($toolName) cancelled by user.',
      );
      return const <String>[];
    }

    final paths = outcome.stdout
        .split(RegExp(r'[\r\n]+'))
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();

    if (paths.isEmpty) {
      _logger.info(
        LogCategory.app,
        'Desktop WAV picker ($toolName) returned no selection.',
      );
      return const <String>[];
    }

    _logger.info(
      LogCategory.app,
      'Desktop WAV picker ($toolName) selected ${paths.length} file(s).',
    );
    return paths;
  }

  String? _finalizeDirectorySelection({
    required String toolName,
    required _PickerCommandOutcome outcome,
  }) {
    if (outcome.cancelled) {
      _logger.info(
        LogCategory.app,
        'Desktop directory picker ($toolName) cancelled by user.',
      );
      return null;
    }

    final lines = outcome.stdout
        .split(RegExp(r'[\r\n]+'))
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();

    if (lines.isEmpty) {
      _logger.info(
        LogCategory.app,
        'Desktop directory picker ($toolName) returned no selection.',
      );
      return null;
    }

    final selected = lines.first;
    _logger.info(
      LogCategory.app,
      'Desktop directory picker ($toolName) selected "$selected".',
    );
    return selected;
  }

  static String? _normalizeOptionalString(String? value) {
    final trimmed = value?.trim();
    return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
  }

  static String _ensureTrailingSeparator(String dir, String sep) {
    return dir.endsWith(sep) ? dir : '$dir$sep';
  }
}

class _PickerCommandOutcome {
  const _PickerCommandOutcome.success(this.stdout)
      : cancelled = false,
        toolMissing = false;

  const _PickerCommandOutcome.cancelled()
      : stdout = '',
        cancelled = true,
        toolMissing = false;

  const _PickerCommandOutcome.toolMissing()
      : stdout = '',
        cancelled = false,
        toolMissing = true;

  final String stdout;
  final bool cancelled;
  final bool toolMissing;
}

