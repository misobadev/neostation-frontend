import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/repositories/save_sync_engine_repository.dart';
import 'package:neostation/services/save_sync_engine_switch.dart';
import 'package:shared_preferences/shared_preferences.dart';

// NEO-375: a save sync engine switch the disk refused is not on, neither for
// the rest of the session nor later. The preferences keep a value they
// failed to write in memory; on Linux and Windows, where they are one file,
// the next write of any other setting then stores it after all.

const _key = 'flutter.save_sync_engine_on';

/// The preferences' platform side, as one file: every value is held in memory,
/// and a write that lands stores all of them.
class _OneFile {
  final Map<String, Object> held = {};
  Map<String, Object> onDisk = {};
  bool refuse = true;

  /// A refused write fails with an error rather than answering false.
  bool withError = false;

  /// When set, a write is held in memory but not answered until it completes.
  Completer<void>? hold;

  Future<Object?> answer(MethodCall call) async {
    final arguments = (call.arguments as Map?) ?? const {};
    final key = arguments['key'] as String?;
    switch (call.method) {
      case 'getAll' || 'getAllWithParameters':
        return {...held};
      case 'remove':
        held.remove(key);
      default:
        held[key!] = arguments['value'] as Object;
    }
    await hold?.future;
    if (refuse && withError) throw PlatformException(code: 'disk full');
    if (refuse) return false;
    onDisk = {...held};
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.flutter.io/shared_preferences');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late _OneFile file;

  setUp(() {
    file = _OneFile();
    messenger.setMockMethodCallHandler(channel, file.answer);
    SharedPreferences.resetStatic();
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    SharedPreferences.resetStatic();
  });

  SaveSyncEngineSwitch build({bool hasRun = false}) =>
      SaveSyncEngineSwitch(engineHasRun: () async => hasRun);

  for (final withError in [false, true]) {
    group(withError ? 'a write that fails' : 'a write that is refused', () {
      setUp(() => file.withError = withError);

      test('leaves the switch off, now and after a later load', () async {
        final engine = build();
        expect(await engine.turnOn(), isFalse);
        expect(engine.isOn, isFalse);
        expect(await SaveSyncEngineRepository.isOn(), isFalse);
        await engine.load();
        expect(engine.isOn, isFalse);
      });

      test('is not stored by the next setting saved', () async {
        final engine = build();
        await engine.turnOn();

        file.refuse = false;
        await (await SharedPreferences.getInstance()).setBool('other', true);
        expect(file.onDisk.keys, ['flutter.other']);

        expect(await engine.turnOn(), isTrue);
        expect(file.onDisk[_key], isTrue);
      });

      test('keeps a switch found in the record on for the session, not '
          'stored', () async {
        final engine = build(hasRun: true);
        await engine.load();
        expect(engine.isOn, isTrue);
        expect(file.held, isEmpty);
      });
    });
  }

  test('a load while a write that fails is under way doesn\'t read it as '
      'on', () async {
    final hold = file.hold = Completer<void>();
    final engine = build();
    final other = build();
    final turning = [engine.turnOn(), other.turnOn()];
    await pumpEventQueue();
    expect(
      (await SharedPreferences.getInstance()).getBool('save_sync_engine_on'),
      isTrue,
      reason: 'what the preferences say meanwhile',
    );
    final loading = engine.load();
    await pumpEventQueue();
    expect(engine.isOn, isFalse);
    hold.complete();
    await loading;
    expect(await Future.wait(turning), [false, false]);
    expect(engine.isOn, isFalse);
    expect(other.isOn, isFalse);
  });

  test('a load that overlaps a write that fails never reads it as on, however '
      'they fall', () async {
    for (var gap = 0; gap < 12; gap++) {
      file = _OneFile();
      messenger.setMockMethodCallHandler(channel, file.answer);
      SharedPreferences.resetStatic();
      final engine = build();
      final loading = engine.load();
      for (var i = 0; i < gap; i++) {
        await Future<void>.microtask(() {});
      }
      expect(await engine.turnOn(), isFalse, reason: 'gap $gap');
      await loading;
      expect(engine.isOn, isFalse, reason: 'gap $gap');
    }
  });

  test('a switch already stored is left alone by a write that would '
      'fail', () async {
    file.held[_key] = true;
    expect(await SaveSyncEngineRepository.saveOn(), isTrue);
    expect(file.held[_key], isTrue);
  });
}
