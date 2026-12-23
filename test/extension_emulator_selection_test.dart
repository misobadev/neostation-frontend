import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/core_emulator_model.dart';
import 'package:neostation/services/game/game_launch_service.dart';

void main() {
  CoreEmulatorModel emulator(
    String id, {
    Set<String> extensions = const {},
    bool installed = false,
  }) => CoreEmulatorModel(
    uniqueId: id,
    osId: 1,
    systemId: 'ps3',
    name: id,
    isStandalone: true,
    isDefault: false,
    isretroAchievementsCompatible: false,
    isInstalled: installed,
    supportedExtensions: extensions,
  );

  test('keeps legacy wildcard behaviour when no emulator declares formats', () {
    final result = GameLaunchService.selectEmulatorForExtension(
      extension: 'iso',
      emulators: [emulator('a'), emulator('b')],
      preferredId: 'a',
      explicitChoice: false,
    );

    expect(result.uniqueId, 'a');
    expect(result.unsupported, isFalse);
    expect(result.explicitMismatch, isFalse);
  });

  test('uses the preferred emulator when it supports the format', () {
    final result = GameLaunchService.selectEmulatorForExtension(
      extension: 'iso',
      emulators: [
        emulator('iso-only', extensions: {'iso'}),
        emulator('pkg', extensions: {'pkg'}),
      ],
      preferredId: 'iso-only',
      explicitChoice: true,
    );

    expect(result.uniqueId, 'iso-only');
    expect(result.explicitMismatch, isFalse);
  });

  test('refuses an explicit choice that cannot launch the format', () {
    final result = GameLaunchService.selectEmulatorForExtension(
      extension: 'pkg',
      emulators: [
        emulator('iso-only', extensions: {'iso'}),
        emulator('pkg', extensions: {'pkg'}),
      ],
      preferredId: 'iso-only',
      explicitChoice: true,
    );

    expect(result.explicitMismatch, isTrue);
    expect(result.uniqueId, 'iso-only');
  });

  test('falls through to a matching emulator for an automatic choice', () {
    final result = GameLaunchService.selectEmulatorForExtension(
      extension: 'pkg',
      emulators: [
        emulator('iso-only', extensions: {'iso'}),
        emulator('pkg-installed', extensions: {'pkg'}, installed: true),
      ],
      preferredId: 'iso-only',
      explicitChoice: false,
    );

    expect(result.uniqueId, 'pkg-installed');
    expect(result.explicitMismatch, isFalse);
  });

  test('reports unsupported when no emulator declares the format', () {
    final result = GameLaunchService.selectEmulatorForExtension(
      extension: 'pkg',
      emulators: [
        emulator('iso-only', extensions: {'iso'}),
      ],
      preferredId: null,
      explicitChoice: false,
    );

    expect(result.unsupported, isTrue);
    expect(result.uniqueId, isNull);
  });

  test('empty declarations are wildcards, not exclusions', () {
    final result = GameLaunchService.selectEmulatorForExtension(
      extension: 'folder',
      emulators: [
        emulator('legacy'),
        emulator('iso-only', extensions: {'iso'}),
      ],
      preferredId: null,
      explicitChoice: false,
    );

    expect(result.uniqueId, 'legacy');
    expect(result.unsupported, isFalse);
  });

  test('prefers an installed match over an uninstalled one', () {
    final result = GameLaunchService.selectEmulatorForExtension(
      extension: 'iso',
      emulators: [
        emulator('first', extensions: {'iso'}),
        emulator('installed', extensions: {'iso'}, installed: true),
      ],
      preferredId: null,
      explicitChoice: false,
    );

    expect(result.uniqueId, 'installed');
  });

  test('an emulator that names the format beats an installed wildcard', () {
    final result = GameLaunchService.selectEmulatorForExtension(
      extension: 'pcgame',
      emulators: [
        emulator('wildcard', installed: true),
        emulator('steam', extensions: {'steam'}, installed: true),
        emulator('custom', extensions: {'pcgame'}, installed: true),
      ],
      preferredId: 'steam',
      explicitChoice: false,
    );

    expect(result.uniqueId, 'custom');
  });

  test('a system default gives way to an emulator that names the format', () {
    final result = GameLaunchService.selectEmulatorForExtension(
      extension: 'pcgame',
      emulators: [
        emulator('steam', extensions: {'steam'}, installed: true),
        emulator('custom', extensions: {'pcgame'}, installed: true),
      ],
      preferredId: 'steam',
      explicitChoice: true,
      yieldsToNamedMatch: true,
    );

    expect(result.uniqueId, 'custom');
    expect(result.explicitMismatch, isFalse);
  });

  test('a system default still fails when only wildcards could take it', () {
    final result = GameLaunchService.selectEmulatorForExtension(
      extension: 'exe',
      emulators: [
        emulator('steam', extensions: {'steam'}, installed: true),
        emulator('wildcard', installed: true),
      ],
      preferredId: 'steam',
      explicitChoice: true,
      yieldsToNamedMatch: true,
    );

    expect(result.explicitMismatch, isTrue);
  });

  test('a per-game choice never gives way, even to a named match', () {
    final result = GameLaunchService.selectEmulatorForExtension(
      extension: 'pcgame',
      emulators: [
        emulator('steam', extensions: {'steam'}, installed: true),
        emulator('custom', extensions: {'pcgame'}, installed: true),
      ],
      preferredId: 'steam',
      explicitChoice: true,
    );

    expect(result.explicitMismatch, isTrue);
    expect(result.uniqueId, 'steam');
  });

  group('GameNative Frontend Sync files reach the matching store', () {
    // GameNative writes one file per game, named by store
    // (FrontendSyncManager.extensionFor): .steam, .epic, .gog, .amazon and
    // .pcgame for custom games. Each must launch with its own game_source.
    const expected = {
      'steam': 'app.gamenative.steam',
      'steamappid': 'app.gamenative.steam',
      'epic': 'app.gamenative.epic',
      'gog': 'app.gamenative.gog',
      'amazon': 'app.gamenative.amazon',
      'pcgame': 'app.gamenative.custom',
      'customgame': 'app.gamenative.custom',
    };

    for (final system in ['steam', 'windows']) {
      final json = jsonDecode(
        File('assets/systems/$system.json').readAsStringSync(),
      ) as Map<String, dynamic>;
      final systemExtensions = ((json['system'] as Map)['extensions'] as List)
          .cast<String>()
          .toSet();
      // Every Android emulator counts as installed, so the rule has to pick
      // the store's own entry over Winlator, GameHub and DroidDeck.
      final emulators = [
        for (final e in (json['emulators'] as List).cast<Map>())
          if ((e['platforms'] as Map).containsKey('android'))
            emulator(
              e['unique_id'] as String,
              extensions: ((e['extensions'] as List?) ?? const [])
                  .cast<String>()
                  .toSet(),
              installed: true,
            ),
      ];

      for (final entry in expected.entries) {
        test('$system: .${entry.key}', () {
          expect(systemExtensions, contains(entry.key));
          final result = GameLaunchService.selectEmulatorForExtension(
            extension: entry.key,
            emulators: emulators,
            preferredId: '$system.app.gamenative.steam',
            explicitChoice: true,
            yieldsToNamedMatch: true,
          );
          expect(result.uniqueId, '$system.${entry.value}');
          expect(result.explicitMismatch, isFalse);
        });
      }
    }
  });
}
