import 'package:baffle/main.dart';
import 'package:baffle/services/usb_drive_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('BaffleApp renders SonicIR slot manager workspace', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final service = UsbDriveService(
      driveDetectorOverride: () async => const <DetectedDrive>[],
    );

    await tester.pumpWidget(
      BaffleApp(driveService: service, enableDrivePolling: false),
    );
    await tester.pumpAndSettle();

    expect(find.text('Baffle'), findsOneWidget);
    expect(find.text('Sonicake SonicIR'), findsOneWidget);
    expect(find.text('Sync to Pedal'), findsOneWidget);
  });
}
