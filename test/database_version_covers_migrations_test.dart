import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// The database version a build opens with has to reach every migration it
// carries: a migration numbered above it never runs, and its columns are
// missing on every device that upgrades.
void main() {
  test('the database version is at least the highest migration', () {
    final service = File('lib/data/datasources/sqlite_service.dart')
        .readAsStringSync();
    final migrations = File('lib/data/datasources/sqlite_migrations.dart')
        .readAsStringSync();
    final version = int.parse(
      RegExp(r'static const int _databaseVersion = (\d+);')
          .firstMatch(service)!
          .group(1)!,
    );
    final cases = RegExp(
      r'^\s+case (\d+):\s*$',
      multiLine: true,
    ).allMatches(migrations).map((m) => int.parse(m.group(1)!)).toList();

    expect(cases, contains(202), reason: 'NeoSync seen cloud versions');
    expect(cases, contains(203), reason: 'save-sync record');
    expect(cases, contains(205), reason: 'NeoSync on the save-sync record');
    expect(cases, contains(208), reason: 'RomM on the save-sync record');
    expect(cases, contains(209), reason: 'Switch update/DLC classification');
    expect(cases, contains(212), reason: 'server row of a state version seen');
    expect(cases, contains(214), reason: 'hide the carousel name bar');
    expect(
      version,
      greaterThanOrEqualTo(cases.reduce((a, b) => a > b ? a : b)),
    );
  });
}
