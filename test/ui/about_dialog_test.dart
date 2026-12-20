import 'dart:io';
import 'dart:typed_data';

import 'package:baffle/core/app_info.dart';
import 'package:baffle/dsp/wav_codec.dart';
import 'package:baffle/main.dart';
import 'package:baffle/services/diagnostic_logger.dart';
import 'package:baffle/services/rig_bank_service.dart';
import 'package:baffle/services/usb_drive_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _makeValidSonicIrWav({double marker = 0.4}) {
  const encoder = WavEncoder();
  final samples = Float64List(1024);
  samples[0] = marker;
  return encoder.encode(samples, sampleRate: 44100);
}

void main() {
  late Directory tempRoot;
  late Directory logExportDir;
  late Directory banksDir;
  late Directory driveDir;
  String? capturedClipboardText;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('baffle_about_ui_test_');
    logExportDir = await Directory('${tempRoot.path}/exports').create();
    banksDir = await Directory('${tempRoot.path}/banks').create();
    driveDir = await Directory('${tempRoot.path}/SONICIR').create();
    capturedClipboardText = null;

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        final args = call.arguments as Map<dynamic, dynamic>?;
        capturedClipboardText = args?['text'] as String?;
        return null;
      }
      if (call.method == 'Clipboard.getData') {
        return <String, dynamic>{'text': capturedClipboardText};
      }
      return null;
    });
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  void configureDesktopViewport(WidgetTester tester) {
    tester.view.physicalSize = const Size(1400, 950);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  Future<void> pumpUntilIdle(WidgetTester tester) async {
    await tester.pump();
    for (int i = 0; i < 40; i++) {
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      await tester.pump();
    }
    await tester.pumpAndSettle();
  }

  testWidgets('About & Diagnostics dialog displays specs, copies logs to clipboard, clears logs, and saves .log file', (tester) async {
    configureDesktopViewport(tester);

    final logger = DiagnosticLogger(
      capacity: 100,
      nowProvider: () => DateTime(2026, 12, 13, 18, 15, 0),
    );
    logger.info(LogCategory.usb, 'Sample tester mount event');

    final driveService = UsbDriveService(
      logger: logger,
      driveDetectorOverride: () async => const <DetectedDrive>[],
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: driveService,
        rigBankService: RigBankService(
          baseDirectoryOverride: banksDir,
          logger: logger,
        ),
        logger: logger,
        logExportDirectoryOverride: logExportDir,
        enableDrivePolling: false,
      ),
    );
    await tester.pumpAndSettle();

    // Open About & Diagnostics dialog from top header button
    await tester.tap(find.byKey(const ValueKey<String>('about_diagnostics_button')));
    await tester.pumpAndSettle();

    final dialog = find.byKey(const ValueKey<String>('about_diagnostics_dialog'));
    expect(dialog, findsOneWidget);

    // App title, version, repo URL
    expect(find.descendant(of: dialog, matching: find.text(AppInfo.appName)), findsOneWidget);
    expect(find.descendant(of: dialog, matching: find.text('v${AppInfo.appVersion}')), findsOneWidget);
    expect(find.descendant(of: dialog, matching: find.text(AppInfo.repoUrl)), findsOneWidget);

    // Hardware specs
    expect(find.descendant(of: dialog, matching: find.textContaining('1,024 samples')), findsOneWidget);
    expect(find.descendant(of: dialog, matching: find.textContaining('3,116 bytes')), findsOneWidget);
    expect(find.descendant(of: dialog, matching: find.textContaining('FILELIST removal on sync')), findsOneWidget);
    expect(find.descendant(of: dialog, matching: find.textContaining('2,048 samples')), findsOneWidget);
    expect(
      find.descendant(
        of: dialog,
        matching: find.text('Placeholder — pending hardware verification'),
      ),
      findsOneWidget,
    );

    // Live diagnostic log viewer contains our logged entry
    expect(find.textContaining('Sample tester mount event'), findsOneWidget);

    // Copy Repo URL
    await tester.tap(find.byKey(const ValueKey<String>('copy_repo_url_button')));
    await tester.pumpAndSettle();
    expect(capturedClipboardText, AppInfo.repoUrl);

    // Copy Logs to Clipboard
    await tester.tap(find.byKey(const ValueKey<String>('copy_logs_button')));
    await tester.pumpAndSettle();
    expect(capturedClipboardText, isNotNull);
    expect(capturedClipboardText, contains('Baffle Diagnostic Report'));
    expect(capturedClipboardText, contains('Sample tester mount event'));
    expect(capturedClipboardText, contains(Platform.operatingSystem));
    expect(find.text('Diagnostic logs copied to clipboard.'), findsOneWidget);

    // Save Log File (.log)
    await tester.tap(find.byKey(const ValueKey<String>('save_log_file_button')));
    await pumpUntilIdle(tester);

    final exportedFiles = logExportDir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.log'))
        .toList();
    expect(exportedFiles, hasLength(1));
    final savedFile = exportedFiles.first;
    expect(
      savedFile.path,
      matches(RegExp(r'baffle_diagnostics_\d{8}_\d{6}\.log$')),
    );
    final savedContent = savedFile.readAsStringSync();
    expect(savedContent, contains('Baffle Diagnostic Report'));
    expect(savedContent, contains('Sample tester mount event'));
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.textContaining(savedFile.path),
      ),
      findsOneWidget,
    );

    // Clear Logs
    await tester.tap(find.byKey(const ValueKey<String>('clear_logs_button')));
    await tester.pumpAndSettle();
    expect(logger.isEmpty, isTrue);
    expect(find.text('No diagnostic log entries recorded yet.'), findsOneWidget);
  }, timeout: const Timeout(Duration(seconds: 15)));

  testWidgets('routine unchanged 2-second hotplug polls do not flood DiagnosticLogger', (tester) async {
    configureDesktopViewport(tester);

    File('${driveDir.path}/01 PollCab.wav')
        .writeAsBytesSync(_makeValidSonicIrWav());

    var connectedDrives = <DetectedDrive>[];
    final logger = DiagnosticLogger(capacity: 100);
    final driveService = UsbDriveService(
      logger: logger,
      driveDetectorOverride: () async => List<DetectedDrive>.from(connectedDrives),
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: driveService,
        rigBankService: RigBankService(
          baseDirectoryOverride: banksDir,
          logger: logger,
        ),
        logger: logger,
        enableDrivePolling: true,
      ),
    );
    await tester.pumpAndSettle();

    final countAfterStartup = logger.length;

    // Fire 5 unchanged 2-second poll ticks — log count must remain flat
    for (int i = 0; i < 5; i++) {
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
    }
    expect(logger.length, countAfterStartup);

    // Mount drive -> state transition IS logged
    connectedDrives = <DetectedDrive>[
      DetectedDrive(
        path: driveDir.path,
        label: 'SONICIR',
        looksLikeSonicIr: true,
      ),
    ];
    await tester.pump(const Duration(seconds: 2));
    await pumpUntilIdle(tester);

    expect(
      logger.entries.any(
        (e) =>
            e.category == LogCategory.usb &&
            e.message.contains('USB drive mounted'),
      ),
      isTrue,
    );

    final countWhileConnected = logger.length;

    // Fire 4 unchanged poll ticks while mounted -> log count must remain flat
    for (int i = 0; i < 4; i++) {
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
    }
    expect(logger.length, countWhileConnected);

    // Unmount drive -> state transition IS logged
    connectedDrives = <DetectedDrive>[];
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();

    expect(
      logger.entries.any(
        (e) =>
            e.category == LogCategory.usb &&
            e.message.contains('USB drive unmounted'),
      ),
      isTrue,
    );
  }, timeout: const Timeout(Duration(seconds: 15)));

  testWidgets('Rig Banks dialog saves, renames, loads, and deletes a Rig Bank from UI', (tester) async {
    configureDesktopViewport(tester);

    File('${driveDir.path}/01 JazzCab.wav')
        .writeAsBytesSync(_makeValidSonicIrWav(marker: 0.3));

    final logger = DiagnosticLogger(capacity: 100);
    final driveService = UsbDriveService(
      logger: logger,
      driveDetectorOverride: () async => <DetectedDrive>[
        DetectedDrive(
          path: driveDir.path,
          label: 'SONICIR',
          looksLikeSonicIr: true,
        ),
      ],
    );
    final rigBankService = RigBankService(
      baseDirectoryOverride: banksDir,
      logger: logger,
    );

    await tester.pumpWidget(
      BaffleApp(
        driveService: driveService,
        rigBankService: rigBankService,
        logger: logger,
        enableDrivePolling: false,
      ),
    );
    await pumpUntilIdle(tester);
    expect(find.text('JazzCab'), findsOneWidget);

    // Open Rig Banks dialog
    await tester.tap(find.byKey(const ValueKey<String>('rig_banks_button')));
    await pumpUntilIdle(tester);
    expect(find.byKey(const ValueKey<String>('rig_bank_dialog')), findsOneWidget);

    // Save current arrangement
    await tester.enterText(
      find.byKey(const ValueKey<String>('rig_bank_name_field')),
      'Jazz Club',
    );
    await tester.enterText(
      find.byKey(const ValueKey<String>('rig_bank_notes_field')),
      'Warm clean tones',
    );
    await tester.tap(find.byKey(const ValueKey<String>('save_rig_bank_button')));
    await pumpUntilIdle(tester);

    expect(find.byKey(const ValueKey<String>('bank_tile_jazz_club')), findsOneWidget);
    expect(find.text('Jazz Club'), findsOneWidget);
    expect(find.text('Warm clean tones'), findsOneWidget);

    // Rename saved bank
    await tester.tap(find.byKey(const ValueKey<String>('rename_bank_jazz_club')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey<String>('rename_bank_name_field')),
      'Smooth Jazz Rig',
    );
    await tester.tap(find.byKey(const ValueKey<String>('rename_bank_save_button')));
    await pumpUntilIdle(tester);
    expect(find.text('Smooth Jazz Rig'), findsOneWidget);

    // Load bank into active slot editor
    await tester.tap(find.byKey(const ValueKey<String>('load_bank_jazz_club')));
    await pumpUntilIdle(tester);
    expect(find.byKey(const ValueKey<String>('rig_bank_dialog')), findsNothing);
    expect(find.text('JazzCab'), findsOneWidget);
    expect(find.text('Ready'), findsOneWidget);

    // Re-open Rig Banks dialog and delete the bank
    await tester.tap(find.byKey(const ValueKey<String>('rig_banks_button')));
    await pumpUntilIdle(tester);
    await tester.tap(find.byKey(const ValueKey<String>('delete_bank_jazz_club')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('confirm_delete_bank_button')));
    await pumpUntilIdle(tester);

    expect(find.byKey(const ValueKey<String>('bank_tile_jazz_club')), findsNothing);
    expect(find.text('No Rig Banks saved yet.'), findsOneWidget);
  }, timeout: const Timeout(Duration(seconds: 20)));
}
