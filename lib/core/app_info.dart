/// Single-source-of-truth application metadata constants for Baffle.
abstract final class AppInfo {
  /// Human-readable application name.
  static const String appName = 'Baffle';

  /// Application version matching `pubspec.yaml`.
  static const String appVersion = '0.5.0+4';

  /// Reverse-DNS application identifier (matches Android applicationId).
  static const String appId = 'io.github.bassmannate.baffle';

  /// Public source repository URL.
  static const String repoUrl = 'https://github.com/bassmannate/baffle';

  /// Platform MethodChannel name for lightweight OS path lookups on Android.
  static const String platformChannelName = '$appId/platform';
}

