import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../midi/method_channel_mvave_transport.dart';
import '../../midi/mvave_read_benchmark.dart';

/// Callback that executes a read-only M-Vave `readChunkSize` benchmark.
typedef MvaveBenchmarkRunner = Future<MvaveReadBenchmarkReport> Function({
  void Function(String status)? onProgress,
});

/// Compact dialog displaying live progress and results for the read-only
/// M-Vave `readChunkSize` benchmark, with one-click Copy Report.
class MvaveReadBenchmarkDialog extends StatefulWidget {
  const MvaveReadBenchmarkDialog({
    super.key,
    this.onRun,
    this.initialReport,
  }) : assert(
          onRun != null || initialReport != null,
          'Provide either onRun or initialReport.',
        );

  final MvaveBenchmarkRunner? onRun;
  final MvaveReadBenchmarkReport? initialReport;

  @override
  State<MvaveReadBenchmarkDialog> createState() =>
      _MvaveReadBenchmarkDialogState();
}

class _MvaveReadBenchmarkDialogState extends State<MvaveReadBenchmarkDialog> {
  bool _isRunning = false;
  String _progressText = 'Preparing read-only benchmark...';
  MvaveReadBenchmarkReport? _report;
  String? _runError;
  bool _copied = false;

  @override
  void initState() {
    super.initState();
    if (widget.initialReport != null) {
      _report = widget.initialReport;
    } else {
      _startBenchmark();
    }
  }

  Future<void> _startBenchmark() async {
    final runner = widget.onRun;
    if (runner == null) {
      return;
    }
    setState(() {
      _isRunning = true;
      _runError = null;
      _copied = false;
      _progressText = 'Starting read-only benchmark...';
    });
    try {
      final report = await runner(
        onProgress: (status) {
          if (mounted) {
            setState(() => _progressText = status);
          }
        },
      );
      if (mounted) {
        setState(() {
          _report = report;
          _isRunning = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _runError = e.toString();
          _isRunning = false;
        });
      }
    }
  }

  Future<void> _copyReport() async {
    final report = _report;
    if (report == null) {
      return;
    }
    await Clipboard.setData(ClipboardData(text: report.formatPlainTextReport()));
    if (!mounted) {
      return;
    }
    setState(() => _copied = true);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final report = _report;

    return PopScope(
      canPop: !_isRunning,
      child: AlertDialog(
        title: const Row(
          children: <Widget>[
            Icon(Icons.speed, size: 20),
            SizedBox(width: 8),
            Expanded(
              child: Text('M-Vave Read Chunk Benchmark (Read-Only)'),
            ),
          ],
        ),
        content: SizedBox(
          width: 560,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                if (_isRunning) ...<Widget>[
                  const LinearProgressIndicator(),
                  const SizedBox(height: 12),
                  Text(
                    _progressText,
                    style: theme.textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Strictly read-only (0x23 READ). Zero writes, saves, or refreshes.',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ] else if (_runError != null) ...<Widget>[
                  Text(
                    'Benchmark failed: $_runError',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: scheme.error,
                    ),
                  ),
                ] else if (report != null) ...<Widget>[
                  Text(
                    'Slot ${report.displaySlotLabel} (wire ${report.wireSlot}) • '
                    'Native SysEx ceiling ${report.nativeSysExCeilingBytes} B • '
                    'Default chunk ${MethodChannelMvaveTransport.defaultReadChunkSize} B',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 6),
                  if (!report.baselineOk)
                    Text(
                      report.baselineError ??
                          'Baseline read failed (${report.baselineByteLength} B).',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: scheme.error,
                      ),
                    )
                  else ...<Widget>[
                    Text(
                      'Baseline (${report.baselineChunkSize} B): '
                      '${report.baselineElapsedMs.toStringAsFixed(1)} ms • '
                      'CRC32 ${formatCrc32Hex(report.baselineCrc32)}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 12),
                    _buildResultsTable(theme, scheme, report),
                  ],
                ],
              ],
            ),
          ),
        ),
        actions: <Widget>[
          if (!_isRunning && report != null)
            FilledButton.tonalIcon(
              key: const ValueKey<String>(
                'mvave_benchmark_copy_report_button',
              ),
              onPressed: _copyReport,
              icon: Icon(_copied ? Icons.check : Icons.copy, size: 16),
              label: Text(_copied ? 'Copied' : 'Copy Report'),
            ),
          TextButton(
            key: const ValueKey<String>('mvave_benchmark_close_button'),
            onPressed: _isRunning ? null : () => Navigator.of(context).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Widget _buildResultsTable(
    ThemeData theme,
    ColorScheme scheme,
    MvaveReadBenchmarkReport report,
  ) {
    final headerStyle = theme.textTheme.labelSmall?.copyWith(
      fontWeight: FontWeight.w700,
      color: scheme.onSurfaceVariant,
    );
    final cellStyle = theme.textTheme.bodySmall;

    return Table(
      columnWidths: const <int, TableColumnWidth>{
        0: IntrinsicColumnWidth(),
        1: IntrinsicColumnWidth(),
        2: FlexColumnWidth(1.1),
        3: FlexColumnWidth(1.1),
        4: IntrinsicColumnWidth(),
      },
      border: TableBorder(
        horizontalInside: BorderSide(
          color: scheme.outlineVariant.withValues(alpha: 0.45),
        ),
      ),
      children: <TableRow>[
        TableRow(
          children: <Widget>[
            _cell('Chunk B', headerStyle),
            _cell('Status', headerStyle),
            _cell('Avg ms', headerStyle, align: TextAlign.right),
            _cell('B/s', headerStyle, align: TextAlign.right),
            _cell('Match', headerStyle, align: TextAlign.right),
          ],
        ),
        for (final r in report.results)
          TableRow(
            children: <Widget>[
              _cell('${r.chunkSize}', cellStyle),
              _cell(
                r.statusLabel,
                cellStyle?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: r.passed ? const Color(0xFF4ADE80) : scheme.error,
                ),
              ),
              _cell(
                r.averageElapsedMs.toStringAsFixed(1),
                cellStyle,
                align: TextAlign.right,
              ),
              _cell(
                r.averageBytesPerSecond.toStringAsFixed(0),
                cellStyle,
                align: TextAlign.right,
              ),
              _cell(
                r.matchLabel,
                cellStyle?.copyWith(
                  color: r.exactByteMatch ? null : scheme.error,
                ),
                align: TextAlign.right,
              ),
            ],
          ),
      ],
    );
  }

  Widget _cell(
    String text,
    TextStyle? style, {
    TextAlign align = TextAlign.left,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      child: Text(text, style: style, textAlign: align),
    );
  }
}

