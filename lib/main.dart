import 'dart:io';

import 'package:flutter/material.dart';

import 'services/device_connection_coordinator.dart';
import 'services/diagnostic_logger.dart';
import 'services/file_drop_service.dart';
import 'services/mvave_backup_service.dart';
import 'services/rig_bank_service.dart';
import 'services/usb_drive_service.dart';
import 'ui/mvave_manager_view.dart';
import 'ui/slot_manager_screen.dart';

void main() {
  runApp(const BaffleApp());
}

/// Root Flutter application widget for Baffle.
class BaffleApp extends StatelessWidget {
  const BaffleApp({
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
  Widget build(BuildContext context) {
    const colorScheme = ColorScheme.dark(
      primary: Color(0xFFF59E0B),
      onPrimary: Color(0xFF1A1200),
      secondary: Color(0xFF38BDF8),
      onSecondary: Color(0xFF061B29),
      surface: Color(0xFF14171F),
      onSurface: Color(0xFFF1F5F9),
      onSurfaceVariant: Color(0xFF94A3B8),
      outlineVariant: Color(0xFF334155),
      error: Color(0xFFF87171),
      errorContainer: Color(0xFF450A0A),
    );

    return MaterialApp(
      title: 'Baffle — IR Converter & Pedal Manager',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.dark,
      darkTheme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        colorScheme: colorScheme,
        scaffoldBackgroundColor: const Color(0xFF0F1117),
        dialogTheme: const DialogThemeData(
          backgroundColor: Color(0xFF1A1E28),
        ),
      ),
      home: SlotManagerScreen(
        driveService: driveService,
        rigBankService: rigBankService,
        fileDropService: fileDropService,
        directoryCheckOverride: directoryCheckOverride,
        logger: logger,
        logExportDirectoryOverride: logExportDirectoryOverride,
        enableDrivePolling: enableDrivePolling,
        isAndroidOverride: isAndroidOverride,
        mvaveTransportFactory: mvaveTransportFactory,
        mvaveClientFactory: mvaveClientFactory,
        mvaveBackupService: mvaveBackupService,
        mvaveBackupBaseDirectoryOverride: mvaveBackupBaseDirectoryOverride,
        midiPortEnumerator: midiPortEnumerator,
        deviceCoordinator: deviceCoordinator,
      ),
    );
  }
}
