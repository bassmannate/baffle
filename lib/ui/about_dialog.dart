import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/app_info.dart';
import '../models/device_profile.dart';
import '../services/diagnostic_logger.dart';
import '../services/platform_paths.dart';

/// About & Tester Diagnostics dialog displaying app metadata, environment info,
/// supported hardware specifications, live ring-buffer diagnostic logs, and
/// clipboard/file export actions.
class AboutDiagnosticsDialog extends StatefulWidget {
  const AboutDiagnosticsDialog({
    super.key,
    this.logger,
    this.activeProfile = DeviceProfile.defaultProfile,
    this.detectedDrives = const <String>[],
    this.activeDrivePath,
    this.logExportDirectoryOverride,
    this.nowProvider,
  });

  final DiagnosticLogger? logger;
  final DeviceProfile activeProfile;
  final List<String> detectedDrives;
  final String? activeDrivePath;
  final Directory? logExportDirectoryOverride;
  final DateTime Function()? nowProvider;

  @override
  State<AboutDiagnosticsDialog> createState() => _AboutDiagnosticsDialogState();
}

class _AboutDiagnosticsDialogState extends State<AboutDiagnosticsDialog> {
  late final DiagnosticLogger _logger;
  final ScrollController _logScrollController = ScrollController();
  bool _isSavingLog = false;

  @override
  void initState() {
    super.initState();
    _logger = widget.logger ?? DiagnosticLogger.instance;
    _logger.addListener(_onLoggerChanged);
  }

  @override
  void dispose() {
    _logger.removeListener(_onLoggerChanged);
    _logScrollController.dispose();
    super.dispose();
  }

  void _onLoggerChanged() {
    if (!mounted) return;
    setState(() {});
  }

  void _showSnackBar(String message, {bool isError = false}) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) {
      return;
    }
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: isError ? Theme.of(context).colorScheme.error : null,
      ),
    );
  }

  Future<void> _copyRepoUrl() async {
    await Clipboard.setData(const ClipboardData(text: AppInfo.repoUrl));
    if (!mounted) return;
    _showSnackBar('Copied repository URL: ${AppInfo.repoUrl}');
  }

  Future<void> _copyLogsToClipboard() async {
    final report = _logger.exportReport(
      activeProfile: widget.activeProfile,
      detectedDrives: widget.detectedDrives,
      activeDrivePath: widget.activeDrivePath,
    );
    await Clipboard.setData(ClipboardData(text: report));
    if (!mounted) return;
    _showSnackBar('Diagnostic logs copied to clipboard.');
  }

  Future<void> _saveLogFile() async {
    if (_isSavingLog) return;
    setState(() => _isSavingLog = true);
    try {
      final exportDir = await PlatformPaths.resolveLogExportDirectory(
        directoryOverride: widget.logExportDirectoryOverride,
      );
      if (!await exportDir.exists()) {
        await exportDir.create(recursive: true);
      }

      final now = (widget.nowProvider ?? DateTime.now)();
      final fileName = _logger.buildLogFileName(now);
      final outPath = PlatformPaths.joinPath(exportDir.path, fileName);
      final report = _logger.exportReport(
        activeProfile: widget.activeProfile,
        detectedDrives: widget.detectedDrives,
        activeDrivePath: widget.activeDrivePath,
      );

      final outFile = File(outPath);
      await outFile.writeAsString(report, flush: true);

      _logger.info(
        LogCategory.app,
        'Exported diagnostic log file to "$outPath".',
      );

      if (!mounted) return;
      _showSnackBar('Saved diagnostic log to $outPath');
    } catch (e) {
      _logger.error(LogCategory.app, 'Failed to save diagnostic log file: $e');
      if (!mounted) return;
      _showSnackBar('Failed to save log file: $e', isError: true);
    } finally {
      if (mounted) {
        setState(() => _isSavingLog = false);
      }
    }
  }

  void _clearLogs() {
    _logger.clear();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final entries = _logger.entries;
    final buildMode = kReleaseMode
        ? 'release'
        : kProfileMode
            ? 'profile'
            : 'debug';

    return Dialog(
      key: const ValueKey<String>('about_diagnostics_dialog'),
      backgroundColor: const Color(0xFF171B24),
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 780, maxHeight: 720),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              // Header row: App title, version, repo URL + Copy Repo URL button
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: scheme.primary.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(
                      Icons.graphic_eq,
                      color: scheme.primary,
                      size: 24,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Wrap(
                          spacing: 8,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: <Widget>[
                            Text(
                              AppInfo.appName,
                              style: theme.textTheme.titleLarge?.copyWith(
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: scheme.primary.withValues(alpha: 0.16),
                                borderRadius: BorderRadius.circular(999),
                                border: Border.all(
                                  color: scheme.primary.withValues(alpha: 0.4),
                                ),
                              ),
                              child: Text(
                                'v${AppInfo.appVersion}',
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: scheme.primary,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: <Widget>[
                            SelectableText(
                              AppInfo.repoUrl,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: scheme.secondary,
                              ),
                            ),
                            OutlinedButton.icon(
                              key: const ValueKey<String>(
                                'copy_repo_url_button',
                              ),
                              style: OutlinedButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 4,
                                ),
                              ),
                              onPressed: _copyRepoUrl,
                              icon: const Icon(Icons.copy, size: 14),
                              label: const Text('Copy Repo URL'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: 'Close',
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const SizedBox(height: 14),

              // Scrollable metadata + hardware specs + live log viewer
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      // Environment Info section
                      _SectionCard(
                        title: 'Environment Info',
                        icon: Icons.computer,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            _InfoLine(
                              label: 'Operating System',
                              value:
                                  '${Platform.operatingSystem} (${Platform.operatingSystemVersion})',
                            ),
                            _InfoLine(
                              label: 'Dart / Flutter',
                              value:
                                  '${Platform.version.split('\n').first} · Flutter $buildMode (${defaultTargetPlatform.name})',
                            ),
                            _InfoLine(
                              label: 'App ID',
                              value: AppInfo.appId,
                            ),
                            _InfoLine(
                              label: 'Active Profile',
                              value:
                                  '${widget.activeProfile.name} (${widget.detectedDrives.length} USB drive(s) detected)',
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),

                      // Supported Hardware Specs section
                      _SectionCard(
                        title: 'Supported Hardware Specs',
                        icon: Icons.memory,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            _HardwareSpecRow(
                              name: DeviceProfile.sonicakeSonicIr.name,
                              badge: 'Verified · Active',
                              badgeColor: const Color(0xFF4ADE80),
                              details:
                                  '11 slots (01–11), 44.1 kHz / 24-bit Mono WAV, '
                                  '1,024 samples (3,116 bytes), FILELIST removal on sync, optional baked HPF/LPF/EQ.',
                            ),
                            const SizedBox(height: 6),
                            _HardwareSpecRow(
                              name: DeviceProfile.mvaveIrBox.name,
                              badge: DeviceProfile.mvaveIrBox.uiStatusBadge,
                              badgeColor: const Color(0xFFFBBF24),
                              details:
                                  '32 slots (01–32), 44.1 kHz / 24-bit Mono, '
                                  '2,048 samples over USB-MIDI SysEx; read, inspect, slot-switch & '
                                  '32-slot backup active (5C-2A), upload/save unlocks in 5C-2B.',
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),

                      // Live Diagnostic Log Viewer header
                      Row(
                        children: <Widget>[
                          Icon(
                            Icons.terminal,
                            size: 16,
                            color: scheme.primary,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            'Live Diagnostic Log (${entries.length}/${_logger.capacity})',
                            style: theme.textTheme.labelLarge?.copyWith(
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const Spacer(),
                          TextButton.icon(
                            key: const ValueKey<String>('clear_logs_button'),
                            onPressed: entries.isEmpty ? null : _clearLogs,
                            icon: const Icon(
                              Icons.delete_sweep_outlined,
                              size: 16,
                            ),
                            label: const Text('Clear Logs'),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),

                      // Monospace scrollable log box
                      Container(
                        key: const ValueKey<String>('diagnostic_log_viewer'),
                        height: 200,
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: const Color(0xFF0C0E14),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: scheme.outlineVariant.withValues(alpha: 0.4),
                          ),
                        ),
                        child: entries.isEmpty
                            ? Center(
                                child: Text(
                                  'No diagnostic log entries recorded yet.',
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: scheme.onSurfaceVariant,
                                    fontFamily: 'monospace',
                                  ),
                                ),
                              )
                            : Scrollbar(
                                controller: _logScrollController,
                                thumbVisibility: true,
                                child: ListView.builder(
                                  controller: _logScrollController,
                                  itemCount: entries.length,
                                  itemBuilder: (context, index) {
                                    final entry = entries[index];
                                    return Padding(
                                      padding: const EdgeInsets.symmetric(
                                        vertical: 1.5,
                                      ),
                                      child: SelectableText(
                                        entry.formatLine(),
                                        style: TextStyle(
                                          fontFamily: 'monospace',
                                          fontSize: 11.5,
                                          height: 1.35,
                                          color: _severityColor(
                                            entry.severity,
                                            scheme,
                                          ),
                                        ),
                                      ),
                                    );
                                  },
                                ),
                              ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),

              // Tester Export Actions + Close button
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: <Widget>[
                      OutlinedButton.icon(
                        key: const ValueKey<String>('copy_logs_button'),
                        onPressed: _copyLogsToClipboard,
                        icon: const Icon(Icons.content_copy, size: 16),
                        label: const Text('Copy Logs to Clipboard'),
                      ),
                      FilledButton.tonalIcon(
                        key: const ValueKey<String>('save_log_file_button'),
                        onPressed: _isSavingLog ? null : _saveLogFile,
                        icon: const Icon(Icons.save_alt, size: 16),
                        label: Text(
                          _isSavingLog
                              ? 'Saving...'
                              : 'Save Log File (.log)',
                        ),
                      ),
                    ],
                  ),
                  FilledButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('Close'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  static Color _severityColor(LogSeverity severity, ColorScheme scheme) {
    return switch (severity) {
      LogSeverity.error => scheme.error,
      LogSeverity.warn => const Color(0xFFFBBF24),
      LogSeverity.info => const Color(0xFFE2E8F0),
      LogSeverity.debug => const Color(0xFF94A3B8),
    };
  }
}

class _SectionCard extends StatelessWidget {
  const _SectionCard({
    required this.title,
    required this.icon,
    required this.child,
  });

  final String title;
  final IconData icon;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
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
              Icon(icon, size: 16, color: scheme.primary),
              const SizedBox(width: 6),
              Text(
                title,
                style: theme.textTheme.labelLarge?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          child,
        ],
      ),
    );
  }
}

class _InfoLine extends StatelessWidget {
  const _InfoLine({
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
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: 132,
            child: Text(
              label,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
          Expanded(
            child: SelectableText(
              value,
              style: theme.textTheme.bodySmall?.copyWith(
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _HardwareSpecRow extends StatelessWidget {
  const _HardwareSpecRow({
    required this.name,
    required this.badge,
    required this.badgeColor,
    required this.details,
  });

  final String name;
  final String badge;
  final Color badgeColor;
  final String details;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            Text(
              name,
              style: theme.textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              decoration: BoxDecoration(
                color: badgeColor.withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: badgeColor.withValues(alpha: 0.45)),
              ),
              child: Text(
                badge,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: badgeColor,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 2),
        Text(
          details,
          style: theme.textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

