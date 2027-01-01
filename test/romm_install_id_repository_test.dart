import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/repositories/romm_install_id_repository.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_romm_server.dart';

/// NEO-286: the id an install registers with RomM under. One that isn't kept
/// would make every start a new device in RomM.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('plugins.flutter.io/shared_preferences');
  const key = 'flutter.$installIdPref';
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final shape = matches(RegExp(r'^[0-9a-f]{32}$'));
  late _Preferences preferences;

  void startWith(Map<String, Object> stored) {
    preferences = _Preferences(stored);
    messenger.setMockMethodCallHandler(channel, preferences.answer);
    SharedPreferences.resetStatic();
  }

  setUp(() => startWith({}));

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    SharedPreferences.resetStatic();
  });

  test('is made once and kept', () async {
    final made = await RommInstallIdRepository.getOrCreate();

    expect(made, shape);
    expect(preferences.stored[key], made);
    startWith(preferences.stored);
    expect(await RommInstallIdRepository.getOrCreate(), made);
  });

  test('is one for everyone asking at once', () async {
    final ids = await Future.wait([
      for (var i = 0; i < 5; i++) RommInstallIdRepository.getOrCreate(),
    ]);

    expect(ids.toSet(), hasLength(1));
    expect(preferences.stored[key], ids.first);
    expect(preferences.writes, 1);
  });

  test('is none for everyone asking while it can\'t be stored', () async {
    preferences.failWrite = true;

    final ids = await Future.wait([
      for (var i = 0; i < 5; i++) RommInstallIdRepository.getOrCreate(),
    ]);

    expect(ids.toSet(), {null});
  });

  test('differs between installs', () async {
    final ids = <String?>{};
    for (var i = 0; i < 20; i++) {
      startWith({});
      ids.add(await RommInstallIdRepository.getOrCreate());
    }
    expect(ids, hasLength(20));
  });

  test('something else in its place is replaced', () async {
    for (final odd in ['', 'neostation', '${installA}0', 'G' * 32]) {
      startWith({key: odd});

      final id = await RommInstallIdRepository.getOrCreate();

      expect(id, shape, reason: '"$odd"');
      expect(preferences.stored[key], id);
    }
  });

  test('is none when it can\'t be read', () async {
    preferences.failRead = true;

    expect(await RommInstallIdRepository.getOrCreate(), isNull);
    expect(preferences.writes, 0);
  });

  for (final throws in [false, true]) {
    test('is none while it can\'t be stored '
        '(${throws ? 'an error' : 'refused'})', () async {
      preferences
        ..failWrite = true
        ..throws = throws;

      expect(await RommInstallIdRepository.getOrCreate(), isNull);
      expect(
        await RommInstallIdRepository.getOrCreate(),
        isNull,
        reason: 'the preferences keep a failed write in memory',
      );

      preferences.failWrite = false;
      final id = await RommInstallIdRepository.getOrCreate();
      expect(id, shape);
      expect(preferences.stored[key], id);
    });
  }
}

/// Preferences that may not be readable, or not keep what is written.
class _Preferences {
  _Preferences(Map<String, Object> stored) : stored = {...stored};

  final Map<String, Object> stored;
  bool failRead = false;
  bool failWrite = false;

  /// A failed write is an error, not only a refusal.
  bool throws = false;
  int writes = 0;

  Future<Object?> answer(MethodCall call) async {
    if (call.method.startsWith('getAll')) {
      if (failRead) throw PlatformException(code: 'unreadable');
      return Map.of(stored);
    }
    final arguments = call.arguments as Map;
    final key = arguments['key'] as String;
    if (call.method == 'remove') {
      stored.remove(key);
      return true;
    }
    writes++;
    if (failWrite && throws) throw PlatformException(code: 'disk full');
    if (failWrite) return false;
    stored[key] = arguments['value'] as Object;
    return true;
  }
}
