import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';

/// App version shown in Profile and stamped on every saved workout, so data
/// can be traced to the code that recorded it.
///
/// The marketing version comes from pubspec.yaml. The commit is injected at
/// build time: `--dart-define=GIT_SHA=$(git rev-parse --short HEAD)`; builds
/// without it report `dev`.
class AppVersion {
  static const String gitSha = String.fromEnvironment('GIT_SHA', defaultValue: 'dev');

  static String _version = 'unknown';

  static Future<void> init() async {
    try {
      _version = (await PackageInfo.fromPlatform()).version;
    } catch (e) {
      debugPrint('AppVersion: could not read package info: $e');
    }
  }

  /// Stored on workouts, e.g. `1.1.0+b9b9830`.
  static String get tag => tagFor(_version, gitSha);

  /// Shown to the user, e.g. `1.1.0 (b9b9830)`.
  static String get label => '$_version ($gitSha)';

  @visibleForTesting
  static String tagFor(String version, String sha) => '$version+$sha';

  @visibleForTesting
  static set versionForTesting(String v) => _version = v;
}
