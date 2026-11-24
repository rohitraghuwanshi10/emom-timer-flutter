import 'package:flutter_test/flutter_test.dart';
import 'package:emom_timer_flutter/services/app_version.dart';

void main() {
  test('tag and label combine version and commit', () {
    AppVersion.versionForTesting = '1.1.0';
    expect(AppVersion.tagFor('1.1.0', 'b9b9830'), '1.1.0+b9b9830');
    expect(AppVersion.tag, '1.1.0+${AppVersion.gitSha}');
    expect(AppVersion.label, '1.1.0 (${AppVersion.gitSha})');
  });

  test('commit defaults to dev without --dart-define', () {
    expect(AppVersion.gitSha, 'dev');
  });
}
