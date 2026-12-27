import 'dart:io';

import 'package:test/test.dart';

/// Wiring for NEO-375: at start-up the save sync engine's switch is read once
/// the database is open and before anything could sync, and the account's
/// mark is sent from a session already restored, without holding up the
/// start.
void main() {
  final main = File('lib/main.dart').readAsStringSync();
  final start = main.indexOf('void main() async {');
  final run = main.substring(start, main.indexOf('\n}\n', start));

  int at(String text) {
    final index = run.indexOf(text);
    expect(index, isNot(-1), reason: '$text not found');
    expect(run.indexOf(text, index + 1), -1, reason: '$text found twice');
    return index;
  }

  test('the switch is read after the database opens, before any provider '
      'that syncs', () {
    final load = at('await SaveSyncEngineSwitch.instance.load();');
    expect(load, greaterThan(at('await sqliteConfigProvider.initialize();')));
    expect(load, greaterThan(at('await OpenGameGuard.instance.load();')));
    expect(load, lessThan(at('NeoSyncProvider(neoSyncService)')));
    expect(load, lessThan(at('await OpenGameReturn.checkLaunchDownloads();')));
  });

  test('a failure to read it doesn\'t stop the start', () {
    expect(
      run,
      matches(
        RegExp(
          r'try \{\s*await SaveSyncEngineSwitch\.instance\.load\(\);\s*\} '
          r'catch \(e\) \{\s*log\.e\(',
        ),
      ),
    );
  });

  test('the account is marked once the session is restored and the switch '
      'read, not waited for', () {
    final attach = at('SaveSyncEngineMark(authService).attach();');
    expect(attach, greaterThan(at('await authService.initialize();')));
    expect(
      attach,
      greaterThan(at('await SaveSyncEngineSwitch.instance.load();')),
    );
    expect(attach, lessThan(at('runApp(\n    MyApp(')));
  });
}
