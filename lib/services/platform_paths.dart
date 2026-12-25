import 'dart:io';

import 'package:flutter/services.dart';

import '../core/app_info.dart';

/// Zero-dependency cross-platform directory resolver for Rig Bank storage and
/// diagnostic log exports on Linux, Windows, macOS, and Android.
abstract final class PlatformPaths {
  static const MethodChannel _channel = MethodChannel(
    AppInfo.platformChannelName,
  );

  /// Resolves the default directory where local Rig Banks are stored:
  /// - **Linux**: `$XDG_DATA_HOME/baffle/banks` (fallback `$HOME/.local/share/baffle/banks`)
  /// - **Windows**: `%APPDATA%\baffle\banks`
  /// - **Android**: `<appFilesDir>/banks` via `MethodChannel('io.github.bassmannate.baffle/platform')`
  ///   with a safe `Directory.systemTemp` fallback when invoked in tests.
  static Future<Directory> resolveRigBanksDirectory({
    Directory? baseDirectoryOverride,
  }) async {
    if (baseDirectoryOverride != null) {
      return baseDirectoryOverride;
    }

    if (Platform.isLinux) {
      final xdgDataHome = Platform.environment['XDG_DATA_HOME']?.trim();
      if (xdgDataHome != null && xdgDataHome.isNotEmpty) {
        return Directory(joinPath(joinPath(xdgDataHome, 'baffle'), 'banks'));
      }
      final home = Platform.environment['HOME']?.trim();
      if (home != null && home.isNotEmpty) {
        return Directory(
          joinPath(
            joinPath(joinPath(joinPath(home, '.local'), 'share'), 'baffle'),
            'banks',
          ),
        );
      }
      return Directory(
        joinPath(joinPath(Directory.systemTemp.path, 'baffle'), 'banks'),
      );
    }

    if (Platform.isWindows) {
      final appData = Platform.environment['APPDATA']?.trim();
      if (appData != null && appData.isNotEmpty) {
        return Directory(joinPath(joinPath(appData, 'baffle'), 'banks'));
      }
      final userProfile = Platform.environment['USERPROFILE']?.trim();
      if (userProfile != null && userProfile.isNotEmpty) {
        return Directory(
          joinPath(
            joinPath(
              joinPath(joinPath(userProfile, 'AppData'), 'Roaming'),
              'baffle',
            ),
            'banks',
          ),
        );
      }
      return Directory(
        joinPath(joinPath(Directory.systemTemp.path, 'baffle'), 'banks'),
      );
    }

    if (Platform.isAndroid) {
      final appFilesDir = await _invokeAndroidPathMethod('getAppFilesDir');
      if (appFilesDir != null && appFilesDir.isNotEmpty) {
        return Directory(joinPath(appFilesDir, 'banks'));
      }
      return Directory(
        joinPath(joinPath(Directory.systemTemp.path, 'baffle'), 'banks'),
      );
    }

    if (Platform.isMacOS) {
      final home = Platform.environment['HOME']?.trim();
      if (home != null && home.isNotEmpty) {
        return Directory(
          joinPath(
            joinPath(
              joinPath(joinPath(home, 'Library'), 'Application Support'),
              'baffle',
            ),
            'banks',
          ),
        );
      }
    }

    return Directory(
      joinPath(joinPath(Directory.systemTemp.path, 'baffle'), 'banks'),
    );
  }

  /// Resolves the local-only directory where M-Vave IR Box 32-slot backups are
  /// stored:
  /// - **Linux**: `$XDG_DATA_HOME/baffle/mvave_backups` (fallback
  ///   `$HOME/.local/share/baffle/mvave_backups`)
  /// - **Windows**: `%APPDATA%\baffle\mvave_backups`
  /// - **Android**: `<appFilesDir>/mvave_backups` via platform channel with
  ///   `Directory.systemTemp` fallback in tests.
  static Future<Directory> resolveMvaveBackupsDirectory({
    Directory? baseDirectoryOverride,
  }) async {
    if (baseDirectoryOverride != null) {
      return baseDirectoryOverride;
    }

    if (Platform.isLinux) {
      final xdgDataHome = Platform.environment['XDG_DATA_HOME']?.trim();
      if (xdgDataHome != null && xdgDataHome.isNotEmpty) {
        return Directory(
          joinPath(joinPath(xdgDataHome, 'baffle'), 'mvave_backups'),
        );
      }
      final home = Platform.environment['HOME']?.trim();
      if (home != null && home.isNotEmpty) {
        return Directory(
          joinPath(
            joinPath(joinPath(joinPath(home, '.local'), 'share'), 'baffle'),
            'mvave_backups',
          ),
        );
      }
      return Directory(
        joinPath(
          joinPath(Directory.systemTemp.path, 'baffle'),
          'mvave_backups',
        ),
      );
    }

    if (Platform.isWindows) {
      final appData = Platform.environment['APPDATA']?.trim();
      if (appData != null && appData.isNotEmpty) {
        return Directory(
          joinPath(joinPath(appData, 'baffle'), 'mvave_backups'),
        );
      }
      final userProfile = Platform.environment['USERPROFILE']?.trim();
      if (userProfile != null && userProfile.isNotEmpty) {
        return Directory(
          joinPath(
            joinPath(
              joinPath(joinPath(userProfile, 'AppData'), 'Roaming'),
              'baffle',
            ),
            'mvave_backups',
          ),
        );
      }
      return Directory(
        joinPath(
          joinPath(Directory.systemTemp.path, 'baffle'),
          'mvave_backups',
        ),
      );
    }

    if (Platform.isAndroid) {
      final appFilesDir = await _invokeAndroidPathMethod('getAppFilesDir');
      if (appFilesDir != null && appFilesDir.isNotEmpty) {
        return Directory(joinPath(appFilesDir, 'mvave_backups'));
      }
      return Directory(
        joinPath(
          joinPath(Directory.systemTemp.path, 'baffle'),
          'mvave_backups',
        ),
      );
    }

    if (Platform.isMacOS) {
      final home = Platform.environment['HOME']?.trim();
      if (home != null && home.isNotEmpty) {
        return Directory(
          joinPath(
            joinPath(
              joinPath(joinPath(home, 'Library'), 'Application Support'),
              'baffle',
            ),
            'mvave_backups',
          ),
        );
      }
    }

    return Directory(
      joinPath(joinPath(Directory.systemTemp.path, 'baffle'), 'mvave_backups'),
    );
  }

  /// Resolves a user-accessible directory for exporting `.log` diagnostic files:
  /// - **Linux/macOS**: `$HOME/Downloads` (if present) or `$HOME`
  /// - **Windows**: `%USERPROFILE%\Downloads` (if present) or `%APPDATA%\baffle\logs`
  /// - **Android**: external/app files directory via `MethodChannel` with safe fallback.
  static Future<Directory> resolveLogExportDirectory({
    Directory? directoryOverride,
  }) async {
    if (directoryOverride != null) {
      if (!await directoryOverride.exists()) {
        await directoryOverride.create(recursive: true);
      }
      return directoryOverride;
    }

    if (Platform.isLinux || Platform.isMacOS) {
      final home = Platform.environment['HOME']?.trim();
      if (home != null && home.isNotEmpty) {
        final downloads = Directory(joinPath(home, 'Downloads'));
        if (await downloads.exists()) {
          return downloads;
        }
        final homeDir = Directory(home);
        if (await homeDir.exists()) {
          return homeDir;
        }
      }
      return Directory.systemTemp;
    }

    if (Platform.isWindows) {
      final userProfile = Platform.environment['USERPROFILE']?.trim();
      if (userProfile != null && userProfile.isNotEmpty) {
        final downloads = Directory(joinPath(userProfile, 'Downloads'));
        if (await downloads.exists()) {
          return downloads;
        }
      }
      final appData = Platform.environment['APPDATA']?.trim();
      if (appData != null && appData.isNotEmpty) {
        final logsDir = Directory(
          joinPath(joinPath(appData, 'baffle'), 'logs'),
        );
        if (!await logsDir.exists()) {
          await logsDir.create(recursive: true);
        }
        return logsDir;
      }
      if (userProfile != null && userProfile.isNotEmpty) {
        return Directory(userProfile);
      }
      return Directory.systemTemp;
    }

    if (Platform.isAndroid) {
      final exportDir = await _invokeAndroidPathMethod('getLogExportDir') ??
          await _invokeAndroidPathMethod('getAppFilesDir');
      if (exportDir != null && exportDir.isNotEmpty) {
        final dir = Directory(exportDir);
        if (!await dir.exists()) {
          await dir.create(recursive: true);
        }
        return dir;
      }
      return Directory.systemTemp;
    }

    return Directory.systemTemp;
  }

  static Future<String?> _invokeAndroidPathMethod(String method) async {
    try {
      return await _channel.invokeMethod<String>(method);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Joins [parent] and [child] respecting Windows or POSIX path separators.
  static String joinPath(String parent, String child) {
    if (parent.isEmpty) {
      return child;
    }
    if (parent.endsWith('/') || parent.endsWith('\\')) {
      return '$parent$child';
    }
    final sep = parent.contains('\\') && !parent.contains('/')
        ? '\\'
        : Platform.pathSeparator;
    return '$parent$sep$child';
  }
}

