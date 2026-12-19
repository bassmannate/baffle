import 'dart:io';

import 'package:baffle/services/desktop_picker_service.dart';
import 'package:baffle/services/diagnostic_logger.dart';
import 'package:flutter_test/flutter_test.dart';

class _RecordedInvocation {
  const _RecordedInvocation(this.executable, this.arguments);

  final String executable;
  final List<String> arguments;
}

void main() {
  group('DesktopPickerService — Linux', () {
    test('uses zenity for single WAV file selection with filter and initialDirectory', () async {
      final calls = <_RecordedInvocation>[];
      final logger = DiagnosticLogger(capacity: 50);

      final service = DesktopPickerService(
        platformOverride: DesktopPickerPlatform.linux,
        logger: logger,
        processRunner: (executable, arguments) async {
          calls.add(_RecordedInvocation(executable, arguments));
          return ProcessResult(
            1,
            0,
            '  /home/tester/IRs/01 CleanTwin.wav  \n',
            '',
          );
        },
      );

      final result = await service.pickWavFiles(
        allowMultiple: false,
        initialDirectory: '/home/tester/IRs',
      );

      expect(result, <String>['/home/tester/IRs/01 CleanTwin.wav']);
      expect(calls, hasLength(1));
      expect(calls.single.executable, 'zenity');
      expect(calls.single.arguments, contains('--file-selection'));
      expect(
        calls.single.arguments,
        contains('--file-filter=WAV Files (*.wav *.WAV) | *.wav *.WAV'),
      );
      expect(calls.single.arguments, isNot(contains('--multiple')));
      expect(calls.single.arguments, contains('--filename=/home/tester/IRs/'));
      expect(
        logger.entries.any(
          (e) =>
              e.severity == LogSeverity.info &&
              e.message.contains('selected 1 file(s)'),
        ),
        isTrue,
      );
    });

    test('uses zenity for multi-file selection, trimming whitespace and blank lines', () async {
      final calls = <_RecordedInvocation>[];
      final logger = DiagnosticLogger(capacity: 50);

      final service = DesktopPickerService(
        platformOverride: DesktopPickerPlatform.linux,
        logger: logger,
        processRunner: (executable, arguments) async {
          calls.add(_RecordedInvocation(executable, arguments));
          return ProcessResult(
            1,
            0,
            ' /tmp/a.wav \n\n  /tmp/b.WAV\r\n  \n/tmp/c with spaces.wav\n',
            '',
          );
        },
      );

      final result = await service.pickWavFiles(allowMultiple: true);

      expect(result, <String>[
        '/tmp/a.wav',
        '/tmp/b.WAV',
        '/tmp/c with spaces.wav',
      ]);
      expect(calls, hasLength(1));
      expect(calls.single.executable, 'zenity');
      expect(calls.single.arguments, contains('--multiple'));
      expect(calls.single.arguments, contains('--separator=\n'));
      expect(
        logger.entries.any(
          (e) =>
              e.severity == LogSeverity.info &&
              e.message.contains('selected 3 file(s)'),
        ),
        isTrue,
      );
    });

    test('treats zenity cancel exit code 1 as empty list and logs non-error', () async {
      final calls = <_RecordedInvocation>[];
      final logger = DiagnosticLogger(capacity: 50);

      final service = DesktopPickerService(
        platformOverride: DesktopPickerPlatform.linux,
        logger: logger,
        processRunner: (executable, arguments) async {
          calls.add(_RecordedInvocation(executable, arguments));
          return ProcessResult(1, 1, '', '');
        },
      );

      final files = await service.pickWavFiles(allowMultiple: true);
      expect(files, isEmpty);
      // Should NOT fall back to kdialog when zenity ran and user cancelled.
      expect(calls, hasLength(1));
      expect(calls.single.executable, 'zenity');
      expect(
        logger.entries.where((e) => e.severity == LogSeverity.error),
        isEmpty,
      );
      expect(
        logger.entries.any(
          (e) =>
              e.severity == LogSeverity.info &&
              e.message.contains('cancelled'),
        ),
        isTrue,
      );
    });

    test('uses zenity for directory selection and returns null on cancel exit code 1', () async {
      final calls = <_RecordedInvocation>[];
      final logger = DiagnosticLogger(capacity: 50);
      var exitCode = 0;

      final service = DesktopPickerService(
        platformOverride: DesktopPickerPlatform.linux,
        logger: logger,
        processRunner: (executable, arguments) async {
          calls.add(_RecordedInvocation(executable, arguments));
          return ProcessResult(
            1,
            exitCode,
            exitCode == 0 ? '  /media/tester/SONICIR  \n' : '',
            '',
          );
        },
      );

      final picked = await service.pickDirectory(
        initialDirectory: '/media/tester',
        title: 'Choose SonicIR Drive',
      );
      expect(picked, '/media/tester/SONICIR');
      expect(calls.single.executable, 'zenity');
      expect(calls.single.arguments, contains('--directory'));
      expect(calls.single.arguments, contains('--title=Choose SonicIR Drive'));
      expect(calls.single.arguments, contains('--filename=/media/tester/'));

      exitCode = 1;
      final cancelled = await service.pickDirectory();
      expect(cancelled, isNull);
      expect(
        logger.entries.where((e) => e.severity == LogSeverity.error),
        isEmpty,
      );
    });

    test('falls back to kdialog when zenity is missing (ProcessException)', () async {
      final calls = <_RecordedInvocation>[];
      final logger = DiagnosticLogger(capacity: 50);

      final service = DesktopPickerService(
        platformOverride: DesktopPickerPlatform.linux,
        environmentOverride: const <String, String>{'HOME': '/home/kdeuser'},
        logger: logger,
        processRunner: (executable, arguments) async {
          calls.add(_RecordedInvocation(executable, arguments));
          if (executable == 'zenity') {
            throw const ProcessException(
              'zenity',
              <String>[],
              'No such file or directory',
              2,
            );
          }
          if (arguments.contains('--getexistingdirectory')) {
            return ProcessResult(2, 0, '/run/media/kdeuser/SONICIR\n', '');
          }
          return ProcessResult(
            2,
            0,
            '/home/kdeuser/one.wav\n/home/kdeuser/two.WAV\n',
            '',
          );
        },
      );

      final files = await service.pickWavFiles(allowMultiple: true);
      expect(files, <String>['/home/kdeuser/one.wav', '/home/kdeuser/two.WAV']);
      expect(calls.map((c) => c.executable).toList(), <String>[
        'zenity',
        'kdialog',
      ]);
      expect(calls[1].arguments, contains('--getopenfilename'));
      expect(calls[1].arguments, contains('/home/kdeuser'));
      expect(calls[1].arguments, contains('--multiple'));
      expect(calls[1].arguments, contains('--separate-output'));

      final dir = await service.pickDirectory(title: 'Pick Staging Folder');
      expect(dir, '/run/media/kdeuser/SONICIR');
      expect(calls[3].executable, 'kdialog');
      expect(calls[3].arguments, contains('--getexistingdirectory'));
      expect(calls[3].arguments, contains('Pick Staging Folder'));
    });

    test('throws user-friendly DesktopPickerException when neither zenity nor kdialog is installed', () async {
      final calls = <_RecordedInvocation>[];
      final logger = DiagnosticLogger(capacity: 50);

      final service = DesktopPickerService(
        platformOverride: DesktopPickerPlatform.linux,
        logger: logger,
        processRunner: (executable, arguments) async {
          calls.add(_RecordedInvocation(executable, arguments));
          throw ProcessException(
            executable,
            arguments,
            'No such file or directory',
            2,
          );
        },
      );

      await expectLater(
        service.pickWavFiles(),
        throwsA(
          isA<DesktopPickerException>()
              .having((e) => e.isToolMissing, 'isToolMissing', isTrue)
              .having((e) => e.code, 'code', 'NO_PICKER_TOOL')
              .having((e) => e.message, 'message', contains('zenity'))
              .having((e) => e.message, 'message', contains('kdialog'))
              .having((e) => e.message, 'message', contains('manually')),
        ),
      );

      await expectLater(
        service.pickDirectory(),
        throwsA(
          isA<DesktopPickerException>()
              .having((e) => e.isToolMissing, 'isToolMissing', isTrue)
              .having((e) => e.code, 'code', 'NO_PICKER_TOOL'),
        ),
      );

      expect(calls.map((c) => c.executable).toList(), <String>[
        'zenity',
        'kdialog',
        'zenity',
        'kdialog',
      ]);
      expect(
        logger.entries.where((e) => e.severity == LogSeverity.error),
        isNotEmpty,
      );
    });
  });

  group('DesktopPickerService — Windows', () {
    test('uses powershell.exe -NoProfile -NonInteractive -STA with UTF-8, escaping, and multi-select parsing', () async {
      final calls = <_RecordedInvocation>[];
      final logger = DiagnosticLogger(capacity: 50);

      final service = DesktopPickerService(
        platformOverride: DesktopPickerPlatform.windows,
        logger: logger,
        processRunner: (executable, arguments) async {
          calls.add(_RecordedInvocation(executable, arguments));
          return ProcessResult(
            10,
            0,
            "C:\\Users\\O'Neil\\IRs\\01 Mesa.wav\r\nC:\\Users\\O'Neil\\IRs\\02 Twin.WAV\r\n",
            '',
          );
        },
      );

      final files = await service.pickWavFiles(
        allowMultiple: true,
        initialDirectory: r"C:\Users\O'Neil\IRs",
        title: "Choose O'Neil's IRs",
      );

      expect(files, <String>[
        r"C:\Users\O'Neil\IRs\01 Mesa.wav",
        r"C:\Users\O'Neil\IRs\02 Twin.WAV",
      ]);

      expect(calls, hasLength(1));
      expect(calls.single.executable, 'powershell.exe');
      expect(calls.single.arguments.sublist(0, 4), <String>[
        '-NoProfile',
        '-NonInteractive',
        '-STA',
        '-Command',
      ]);

      final script = calls.single.arguments[4];
      expect(
        script,
        contains('[Console]::OutputEncoding = [System.Text.Encoding]::UTF8'),
      );
      expect(script, contains('System.Windows.Forms.OpenFileDialog'));
      expect(
        script,
        contains(
          r"$dialog.Filter = 'WAV Files (*.wav)|*.wav|All Files (*.*)|*.*'",
        ),
      );
      expect(script, contains(r'$dialog.Multiselect = $true'));
      expect(script, contains(r"$dialog.Title = 'Choose O''Neil''s IRs'"));
      expect(
        script,
        contains(r"$dialog.InitialDirectory = 'C:\Users\O''Neil\IRs'"),
      );
      expect(
        logger.entries.any(
          (e) =>
              e.severity == LogSeverity.info &&
              e.message.contains('selected 2 file(s)'),
        ),
        isTrue,
      );
    });

    test('treats empty PowerShell output as cancel (empty list / null) without error log', () async {
      final logger = DiagnosticLogger(capacity: 50);

      final service = DesktopPickerService(
        platformOverride: DesktopPickerPlatform.windows,
        logger: logger,
        processRunner: (executable, arguments) async {
          return ProcessResult(11, 0, '   \r\n', '');
        },
      );

      final files = await service.pickWavFiles(allowMultiple: false);
      final dir = await service.pickDirectory();

      expect(files, isEmpty);
      expect(dir, isNull);
      expect(
        logger.entries.where((e) => e.severity == LogSeverity.error),
        isEmpty,
      );
      expect(
        logger.entries
            .where(
              (e) =>
                  e.severity == LogSeverity.info &&
                  e.message.contains('cancelled'),
            )
            .length,
        2,
      );
    });

    test('uses FolderBrowserDialog with single-quote escaping for Windows pickDirectory', () async {
      final calls = <_RecordedInvocation>[];

      final service = DesktopPickerService(
        platformOverride: DesktopPickerPlatform.windows,
        processRunner: (executable, arguments) async {
          calls.add(_RecordedInvocation(executable, arguments));
          return ProcessResult(12, 0, "E:\\Bob's SonicIR\r\n", '');
        },
      );

      final picked = await service.pickDirectory(
        initialDirectory: r"E:\Bob's SonicIR",
        title: "Select Bob's Pedal",
      );

      expect(picked, r"E:\Bob's SonicIR");
      expect(calls.single.executable, 'powershell.exe');
      expect(calls.single.arguments.sublist(0, 4), <String>[
        '-NoProfile',
        '-NonInteractive',
        '-STA',
        '-Command',
      ]);

      final script = calls.single.arguments[4];
      expect(
        script,
        contains('[Console]::OutputEncoding = [System.Text.Encoding]::UTF8'),
      );
      expect(script, contains('System.Windows.Forms.FolderBrowserDialog'));
      expect(script, contains(r"$dialog.Description = 'Select Bob''s Pedal'"));
      expect(script, contains(r"$dialog.SelectedPath = 'E:\Bob''s SonicIR'"));
    });
  });

  group('DesktopPickerService — Unsupported Platforms & Folder Listing', () {
    test('returns gracefully on Android without invoking any OS process', () async {
      var processInvoked = false;
      final logger = DiagnosticLogger(capacity: 50);

      final service = DesktopPickerService(
        platformOverride: DesktopPickerPlatform.android,
        logger: logger,
        processRunner: (executable, arguments) async {
          processInvoked = true;
          return ProcessResult(1, 0, '', '');
        },
      );

      expect(service.isSupported, isFalse);
      expect(await service.pickWavFiles(), isEmpty);
      expect(await service.pickDirectory(), isNull);
      expect(processInvoked, isFalse);
      expect(
        logger.entries.where((e) => e.severity == LogSeverity.error),
        isEmpty,
      );
    });

    test('listWavFilesInDirectory returns only .wav/.WAV files in sorted order ignoring hidden ._ files', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('baffle_picker_list_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      await File('${tempDir.path}/zeta.WAV').writeAsBytes(<int>[1]);
      await File('${tempDir.path}/Alpha.wav').writeAsBytes(<int>[1]);
      await File('${tempDir.path}/beta.wav').writeAsBytes(<int>[1]);
      await File('${tempDir.path}/._AppleDouble.wav').writeAsBytes(<int>[1]);
      await File('${tempDir.path}/notes.txt').writeAsString('ignore');
      await Directory('${tempDir.path}/nested.wav').create();

      final service = DesktopPickerService(
        platformOverride: DesktopPickerPlatform.linux,
      );

      final wavs = await service.listWavFilesInDirectory(tempDir.path);
      expect(
        wavs,
        <String>[
          '${tempDir.path}/Alpha.wav',
          '${tempDir.path}/beta.wav',
          '${tempDir.path}/zeta.WAV',
        ],
      );
    });
  });
}

