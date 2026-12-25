import 'dart:collection';
import 'dart:io';

import '../core/app_info.dart';
import '../models/device_profile.dart';

/// Severity level for a diagnostic log entry.
enum LogSeverity {
  debug('DEBUG'),
  info('INFO'),
  warn('WARN'),
  error('ERROR');

  const LogSeverity(this.label);

  final String label;
}

/// Functional subsystem category for a diagnostic log entry.
enum LogCategory {
  usb('USB'),
  dsp('DSP'),
  sync('SYNC'),
  bank('BANK'),
  midi('MIDI'),
  app('APP');

  const LogCategory(this.label);

  final String label;
}

/// Single immutable entry stored in [DiagnosticLogger]'s bounded ring buffer.
class DiagnosticLogEntry {
  const DiagnosticLogEntry({
    required this.timestamp,
    required this.severity,
    required this.category,
    required this.message,
  });

  final DateTime timestamp;
  final LogSeverity severity;
  final LogCategory category;
  final String message;

  /// Formats this entry as a single chronological plain-text log line.
  String formatLine() {
    final ts = timestamp.toIso8601String();
    final sev = severity.label.padRight(5);
    final cat = category.label.padRight(4);
    return '[$ts] [$sev] [$cat] $message';
  }

  @override
  String toString() => formatLine();
}

/// Bounded ring-buffer diagnostic logger for long-running Baffle sessions.
///
/// Pure Dart (no Flutter dependency) so it can be injected directly into
/// `lib/dsp/` and `lib/services/` while still notifying UI listeners on updates.
class DiagnosticLogger {
  DiagnosticLogger({
    int capacity = defaultCapacity,
    DateTime Function()? nowProvider,
  })  : assert(capacity > 0, 'DiagnosticLogger capacity must be positive.'),
        capacity = capacity > 0 ? capacity : defaultCapacity,
        _nowProvider = nowProvider ?? DateTime.now;

  /// Default ring-buffer capacity keeping memory usage bounded over long sessions.
  static const int defaultCapacity = 500;

  /// Shared process-wide singleton instance.
  static final DiagnosticLogger instance = DiagnosticLogger();

  /// Maximum number of log entries retained before oldest entries are evicted.
  final int capacity;

  final DateTime Function() _nowProvider;
  final Queue<DiagnosticLogEntry> _buffer = Queue<DiagnosticLogEntry>();
  final List<void Function()> _listeners = <void Function()>[];

  /// Returns an unmodifiable chronological snapshot of buffered entries
  /// (oldest first, newest last).
  List<DiagnosticLogEntry> get entries =>
      List<DiagnosticLogEntry>.unmodifiable(_buffer);

  /// Current number of buffered log entries.
  int get length => _buffer.length;

  /// Whether the ring buffer currently holds no entries.
  bool get isEmpty => _buffer.isEmpty;

  /// Registers a callback invoked whenever entries are added or cleared.
  void addListener(void Function() listener) {
    if (!_listeners.contains(listener)) {
      _listeners.add(listener);
    }
  }

  /// Unregisters a previously added listener callback.
  void removeListener(void Function() listener) {
    _listeners.remove(listener);
  }

  void _notifyListeners() {
    if (_listeners.isEmpty) {
      return;
    }
    final snapshot = List<void Function()>.of(_listeners);
    for (final listener in snapshot) {
      listener();
    }
  }

  /// Appends a log entry, evicting the oldest entry if [capacity] is reached.
  void log(
    LogSeverity severity,
    LogCategory category,
    String message,
  ) {
    if (_buffer.length >= capacity) {
      _buffer.removeFirst();
    }
    _buffer.addLast(
      DiagnosticLogEntry(
        timestamp: _nowProvider(),
        severity: severity,
        category: category,
        message: message,
      ),
    );
    _notifyListeners();
  }

  /// Convenience helper for [LogSeverity.debug].
  void debug(LogCategory category, String message) =>
      log(LogSeverity.debug, category, message);

  /// Convenience helper for [LogSeverity.info].
  void info(LogCategory category, String message) =>
      log(LogSeverity.info, category, message);

  /// Convenience helper for [LogSeverity.warn].
  void warn(LogCategory category, String message) =>
      log(LogSeverity.warn, category, message);

  /// Convenience helper for [LogSeverity.error].
  void error(LogCategory category, String message) =>
      log(LogSeverity.error, category, message);

  /// Clears all buffered log entries.
  void clear() {
    if (_buffer.isEmpty) {
      return;
    }
    _buffer.clear();
    _notifyListeners();
  }

  /// Builds a formatted plain-text diagnostic report containing environment
  /// metadata, active hardware profile, detected drives summary, and
  /// chronological ring-buffer log entries.
  String exportReport({
    DeviceProfile activeProfile = DeviceProfile.defaultProfile,
    List<String> detectedDrives = const <String>[],
    String? activeDrivePath,
  }) {
    final now = _nowProvider();
    final sb = StringBuffer()
      ..writeln('============================================================')
      ..writeln('${AppInfo.appName} Diagnostic Report')
      ..writeln('============================================================')
      ..writeln('App Name      : ${AppInfo.appName}')
      ..writeln('App Version   : ${AppInfo.appVersion}')
      ..writeln('App ID        : ${AppInfo.appId}')
      ..writeln('Repository    : ${AppInfo.repoUrl}')
      ..writeln('Generated At  : ${now.toIso8601String()}')
      ..writeln('OS            : ${Platform.operatingSystem}')
      ..writeln('OS Version    : ${Platform.operatingSystemVersion}')
      ..writeln('Dart Runtime  : ${Platform.version}')
      ..writeln('------------------------------------------------------------')
      ..writeln('Active Profile: ${activeProfile.name} (${activeProfile.id})')
      ..writeln(
        'Profile Specs : ${activeProfile.slotCount} slots, '
        '${activeProfile.sampleRate} Hz, ${activeProfile.bitDepth}-bit, '
        '${activeProfile.channels}ch, ${activeProfile.sampleLength} samples '
        '(${activeProfile.expectedWavByteSize} bytes)',
      )
      ..writeln(
        'Active Drive  : '
        '${(activeDrivePath != null && activeDrivePath.isNotEmpty) ? activeDrivePath : 'None selected'}',
      )
      ..writeln('Detected Drives (${detectedDrives.length}):');

    if (detectedDrives.isEmpty) {
      sb.writeln('  (none detected)');
    } else {
      for (final drive in detectedDrives) {
        sb.writeln('  - $drive');
      }
    }

    sb
      ..writeln('------------------------------------------------------------')
      ..writeln('Diagnostic Log (${_buffer.length}/$capacity entries):')
      ..writeln('------------------------------------------------------------');

    if (_buffer.isEmpty) {
      sb.writeln('(no log entries)');
    } else {
      for (final entry in _buffer) {
        sb.writeln(entry.formatLine());
      }
    }

    return sb.toString();
  }

  /// Generates a timestamped diagnostic log filename:
  /// `baffle_diagnostics_YYYYMMDD_HHMMSS.log`.
  String buildLogFileName([DateTime? timestamp]) {
    final t = timestamp ?? _nowProvider();
    final stamp = '${t.year.toString().padLeft(4, '0')}'
        '${t.month.toString().padLeft(2, '0')}'
        '${t.day.toString().padLeft(2, '0')}_'
        '${t.hour.toString().padLeft(2, '0')}'
        '${t.minute.toString().padLeft(2, '0')}'
        '${t.second.toString().padLeft(2, '0')}';
    return 'baffle_diagnostics_$stamp.log';
  }
}

