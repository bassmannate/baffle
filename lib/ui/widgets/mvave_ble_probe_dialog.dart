import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../midi/mvave_ble_bridge.dart';
import '../../services/diagnostic_logger.dart';

/// Android-only dialog for running the Milestone 7B strictly read-only M-Vave
/// IR Box BLE hardware probe (`0x11` query + 544 B name table + 128 B slot 01).
class MvaveBleProbeDialog extends StatefulWidget {
  const MvaveBleProbeDialog({
    super.key,
    this.bridge,
    this.logger,
    this.scanDuration = const Duration(seconds: 12),
  });

  final MvaveBleBridge? bridge;
  final DiagnosticLogger? logger;
  final Duration scanDuration;

  @override
  State<MvaveBleProbeDialog> createState() => _MvaveBleProbeDialogState();
}

class _MvaveBleProbeDialogState extends State<MvaveBleProbeDialog> {
  late final DiagnosticLogger _logger;
  late final MvaveBleBridge _bridge;
  late final bool _ownsBridge;

  StreamSubscription<MvaveBleScanDevice>? _scanSub;
  Timer? _scanUiTimer;

  final Map<String, MvaveBleScanDevice> _discovered = <String, MvaveBleScanDevice>{};
  final List<String> _progressLines = <String>[];

  bool _isCheckingStatus = true;
  bool _isSupported = false;
  bool _hasPermissions = false;
  bool _isBluetoothEnabled = false;
  bool _isRequestingPermissions = false;

  bool _isScanning = false;
  bool _showAllDevices = false;
  bool _isProbing = false;
  bool _copied = false;

  MvaveBleScanDevice? _lastProbedDevice;
  MvaveBleProbeReport? _report;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    _logger = widget.logger ?? DiagnosticLogger.instance;
    _ownsBridge = widget.bridge == null;
    _bridge = widget.bridge ?? MvaveBleBridge(logger: _logger);
    _scanSub = _bridge.onScanResult.listen(_onScanResult);
    unawaited(_refreshEnvironmentStatus());
  }

  @override
  void dispose() {
    _scanUiTimer?.cancel();
    _scanUiTimer = null;
    unawaited(_scanSub?.cancel());
    _scanSub = null;
    if (_ownsBridge) {
      unawaited(_bridge.dispose());
    } else {
      unawaited(_bridge.stopScan());
    }
    super.dispose();
  }

  Future<void> _refreshEnvironmentStatus() async {
    if (!mounted) return;
    setState(() {
      _isCheckingStatus = true;
      _errorMessage = null;
    });
    try {
      final supported = await _bridge.isSupported();
      final hasPerms = supported ? await _bridge.hasPermissions() : false;
      final btEnabled = supported ? await _bridge.isBluetoothEnabled() : false;
      if (!mounted) return;
      setState(() {
        _isSupported = supported;
        _hasPermissions = hasPerms;
        _isBluetoothEnabled = btEnabled;
        _isCheckingStatus = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isCheckingStatus = false;
        _errorMessage = 'Failed to check BLE status: $e';
      });
    }
  }

  Future<void> _requestPermissions() async {
    if (_isRequestingPermissions) return;
    setState(() {
      _isRequestingPermissions = true;
      _errorMessage = null;
    });
    try {
      final granted = await _bridge.requestPermissions();
      final btEnabled = await _bridge.isBluetoothEnabled();
      if (!mounted) return;
      setState(() {
        _hasPermissions = granted;
        _isBluetoothEnabled = btEnabled;
        _isRequestingPermissions = false;
        if (!granted) {
          _errorMessage =
              'Bluetooth permissions were denied. Grant Nearby Devices / '
              'Bluetooth permission in Android settings to scan.';
        }
      });
    } on MvaveBleException catch (e) {
      if (!mounted) return;
      setState(() {
        _isRequestingPermissions = false;
        _errorMessage = e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isRequestingPermissions = false;
        _errorMessage = 'Permission request failed: $e';
      });
    }
  }

  void _onScanResult(MvaveBleScanDevice device) {
    if (!mounted) return;
    setState(() {
      _discovered[device.address] = device;
    });
  }

  Future<void> _startScan() async {
    if (_isScanning || _isProbing) return;

    final btEnabled = await _bridge.isBluetoothEnabled();
    if (!mounted) return;
    if (!btEnabled) {
      setState(() {
        _isBluetoothEnabled = false;
        _errorMessage =
            'Bluetooth is turned off. Enable Bluetooth in Android settings, '
            'then tap Refresh Status.';
      });
      return;
    }

    setState(() {
      _isBluetoothEnabled = true;
      _isScanning = true;
      _errorMessage = null;
      _discovered.clear();
    });

    try {
      await _bridge.startScan(timeout: widget.scanDuration);
      _scanUiTimer?.cancel();
      _scanUiTimer = Timer(widget.scanDuration, () {
        if (mounted && _isScanning) {
          setState(() => _isScanning = false);
        }
      });
    } on MvaveBleException catch (e) {
      if (!mounted) return;
      setState(() {
        _isScanning = false;
        _errorMessage = e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isScanning = false;
        _errorMessage = 'Failed to start BLE scan: $e';
      });
    }
  }

  Future<void> _stopScan() async {
    _scanUiTimer?.cancel();
    _scanUiTimer = null;
    if (_isScanning) {
      setState(() => _isScanning = false);
    }
    await _bridge.stopScan();
  }

  Future<void> _runProbe(MvaveBleScanDevice device) async {
    if (_isProbing) return;
    await _stopScan();
    if (!mounted) return;

    setState(() {
      _isProbing = true;
      _copied = false;
      _errorMessage = null;
      _report = null;
      _lastProbedDevice = device;
      _progressLines
        ..clear()
        ..add('Starting strictly read-only BLE probe on ${device.displayName} [${device.address}]...');
    });

    try {
      final report = await runMvaveBleProbe(
        bridge: _bridge,
        address: device.address,
        scannedDevice: device,
        logger: _logger,
        onProgress: (line) {
          if (!mounted) return;
          setState(() {
            _progressLines.add(line);
          });
        },
      );
      if (!mounted) return;
      setState(() {
        _report = report;
        _isProbing = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMessage = 'Probe failed unexpectedly: $e';
        _isProbing = false;
      });
    }
  }

  Future<void> _copyReport() async {
    final report = _report;
    if (report == null) return;
    await Clipboard.setData(ClipboardData(text: report.formatPlainTextReport()));
    if (!mounted) return;
    setState(() => _copied = true);
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.showSnackBar(
      const SnackBar(
        content: Text('BLE probe report copied to clipboard.'),
        duration: Duration(seconds: 2),
      ),
    );
  }

  List<MvaveBleScanDevice> _visibleSortedDevices() {
    final all = _discovered.values.toList();
    all.sort((a, b) {
      if (a.isLikelyMvaveDevice != b.isLikelyMvaveDevice) {
        return a.isLikelyMvaveDevice ? -1 : 1;
      }
      if (a.advertisesAe40 != b.advertisesAe40) {
        return a.advertisesAe40 ? -1 : 1;
      }
      final rssiCmp = b.rssi.compareTo(a.rssi);
      if (rssiCmp != 0) return rssiCmp;
      return a.displayName.compareTo(b.displayName);
    });
    if (_showAllDevices) {
      return all;
    }
    return all.where((d) => d.isLikelyMvaveDevice).toList();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final screenWidth = MediaQuery.sizeOf(context).width;
    final dialogWidth = math.min(540.0, math.max(280.0, screenWidth - 48.0));

    final visibleDevices = _visibleSortedDevices();
    final totalFound = _discovered.length;
    final matchedFound = _discovered.values.where((d) => d.isLikelyMvaveDevice).length;

    return PopScope(
      canPop: !_isProbing,
      child: AlertDialog(
        title: const Row(
          children: <Widget>[
            Icon(Icons.bluetooth_searching, size: 20),
            SizedBox(width: 8),
            Expanded(
              child: Text('BLE Probe (Read-Only)'),
            ),
          ],
        ),
        content: SizedBox(
          width: dialogWidth,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest.withValues(alpha: 0.45),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: scheme.outlineVariant.withValues(alpha: 0.4),
                    ),
                  ),
                  child: Text(
                    'Strictly read-only hardware probe (0x11 query, 544 B name '
                    'table, 128 B slot 01 flash header). Zero writes, saves, or '
                    'OTA access. Keep USB unplugged while probing.',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                if (_isCheckingStatus)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 12),
                    child: LinearProgressIndicator(),
                  )
                else if (!_isSupported)
                  Text(
                    'Bluetooth LE is not supported on this device.',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: scheme.error,
                    ),
                  )
                else if (!_hasPermissions) ...<Widget>[
                  Text(
                    'Bluetooth permissions are required to scan and connect to '
                    'your M-Vave IR Box over BLE.',
                    style: theme.textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: <Widget>[
                      FilledButton.icon(
                        key: const ValueKey<String>('ble_probe_grant_permissions_button'),
                        onPressed: _isRequestingPermissions ? null : _requestPermissions,
                        icon: const Icon(Icons.security, size: 17),
                        label: Text(
                          _isRequestingPermissions
                              ? 'Requesting...'
                              : 'Grant Bluetooth Permissions',
                        ),
                      ),
                      OutlinedButton.icon(
                        onPressed: _refreshEnvironmentStatus,
                        icon: const Icon(Icons.refresh, size: 17),
                        label: const Text('Refresh Status'),
                      ),
                    ],
                  ),
                ] else if (!_isBluetoothEnabled) ...<Widget>[
                  Text(
                    'Bluetooth is turned off. Turn on Bluetooth in Android '
                    'settings, then tap Refresh Status.',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: const Color(0xFFFBBF24),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: OutlinedButton.icon(
                      key: const ValueKey<String>('ble_probe_refresh_bt_button'),
                      onPressed: _refreshEnvironmentStatus,
                      icon: const Icon(Icons.refresh, size: 17),
                      label: const Text('Refresh Status'),
                    ),
                  ),
                ] else ...<Widget>[
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      FilledButton.icon(
                        key: const ValueKey<String>('ble_probe_scan_button'),
                        onPressed: _isProbing
                            ? null
                            : (_isScanning ? _stopScan : _startScan),
                        icon: Icon(
                          _isScanning ? Icons.stop : Icons.search,
                          size: 17,
                        ),
                        label: Text(
                          _isScanning
                              ? 'Stop Scan'
                              : 'Scan (${widget.scanDuration.inSeconds}s)',
                        ),
                      ),
                      FilterChip(
                        key: const ValueKey<String>('ble_probe_show_all_toggle'),
                        label: Text('Show all BLE ($totalFound)'),
                        selected: _showAllDevices,
                        onSelected: _isProbing
                            ? null
                            : (selected) => setState(() => _showAllDevices = selected),
                      ),
                    ],
                  ),
                  if (_isScanning) ...<Widget>[
                    const SizedBox(height: 8),
                    const LinearProgressIndicator(),
                  ],
                  const SizedBox(height: 10),
                  if (!_isProbing && _report == null) ...<Widget>[
                    if (visibleDevices.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Text(
                          _isScanning
                              ? 'Scanning for IR-BOX / SINCO / M-VAVE / ae40...'
                              : (totalFound > 0 && matchedFound == 0
                                  ? 'No M-Vave matches found ($totalFound other BLE device(s) seen). '
                                    'Enable "Show all BLE" to inspect all nearby devices.'
                                  : 'Tap Scan and select your IR-BOX to run the read-only probe.'),
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      )
                    else
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 220),
                        child: ListView.separated(
                          shrinkWrap: true,
                          itemCount: visibleDevices.length,
                          separatorBuilder: (_, __) => Divider(
                            height: 1,
                            color: scheme.outlineVariant.withValues(alpha: 0.35),
                          ),
                          itemBuilder: (context, index) {
                            final d = visibleDevices[index];
                            return ListTile(
                              dense: true,
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              leading: Icon(
                                d.isLikelyMvaveDevice
                                    ? Icons.bluetooth_connected
                                    : Icons.bluetooth,
                                size: 18,
                                color: d.isLikelyMvaveDevice
                                    ? const Color(0xFF4ADE80)
                                    : scheme.onSurfaceVariant,
                              ),
                              title: Text(
                                d.isLikelyMvaveDevice
                                    ? '${d.displayName} ★'
                                    : d.displayName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  fontWeight: d.isLikelyMvaveDevice
                                      ? FontWeight.w700
                                      : FontWeight.w400,
                                ),
                              ),
                              subtitle: Text(
                                '${d.address} · ${d.rssi} dBm'
                                '${d.advertisesAe40 ? ' · ae40 ADV' : ''}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                              trailing: const Icon(Icons.play_arrow, size: 18),
                              onTap: () => _runProbe(d),
                            );
                          },
                        ),
                      ),
                  ],
                ],
                if (_errorMessage != null) ...<Widget>[
                  const SizedBox(height: 10),
                  Text(
                    _errorMessage!,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.error,
                    ),
                  ),
                ],
                if (_isProbing) ...<Widget>[
                  const SizedBox(height: 10),
                  const LinearProgressIndicator(),
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.all(8),
                    constraints: const BoxConstraints(maxHeight: 220),
                    decoration: BoxDecoration(
                      color: const Color(0xFF0E1117),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: scheme.outlineVariant.withValues(alpha: 0.4),
                      ),
                    ),
                    child: SingleChildScrollView(
                      reverse: true,
                      child: Text(
                        _progressLines.join('\n'),
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontFamily: 'monospace',
                          fontSize: 11,
                        ),
                      ),
                    ),
                  ),
                ],
                if (!_isProbing && _report != null) ...<Widget>[
                  const SizedBox(height: 10),
                  Row(
                    children: <Widget>[
                      Icon(
                        _report!.allChecksPassed
                            ? Icons.check_circle
                            : Icons.warning_amber_rounded,
                        size: 18,
                        color: _report!.allChecksPassed
                            ? const Color(0xFF4ADE80)
                            : const Color(0xFFFBBF24),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          _report!.allChecksPassed
                              ? 'Probe complete: all read-only checks passed'
                              : 'Probe complete with warnings/errors (see report)',
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.all(8),
                    constraints: const BoxConstraints(maxHeight: 260),
                    decoration: BoxDecoration(
                      color: const Color(0xFF0E1117),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: scheme.outlineVariant.withValues(alpha: 0.45),
                      ),
                    ),
                    child: SingleChildScrollView(
                      child: SelectableText(
                        _report!.formatPlainTextReport(),
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontFamily: 'monospace',
                          fontSize: 11,
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: <Widget>[
          if (!_isProbing && _lastProbedDevice != null && _report != null)
            OutlinedButton.icon(
              key: const ValueKey<String>('ble_probe_rerun_button'),
              onPressed: () => _runProbe(_lastProbedDevice!),
              icon: const Icon(Icons.replay, size: 16),
              label: const Text('Re-run'),
            ),
          if (!_isProbing && _report != null)
            FilledButton.tonalIcon(
              key: const ValueKey<String>('ble_probe_copy_report_button'),
              onPressed: _copyReport,
              icon: Icon(_copied ? Icons.check : Icons.copy, size: 16),
              label: Text(_copied ? 'Copied' : 'Copy Report'),
            ),
          TextButton(
            key: const ValueKey<String>('ble_probe_close_button'),
            onPressed: _isProbing
                ? null
                : () async {
                    await _stopScan();
                    if (context.mounted) {
                      Navigator.of(context).pop();
                    }
                  },
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }
}

