import 'package:flutter_test/flutter_test.dart';
import 'package:gamepads/gamepads.dart';
import 'package:neostation/utils/gamepad_translator.dart';

/// The macOS plugin names each input by its place on the standard gamepad
/// layout, the same names the Windows plugin sends (#926). Before, it sent
/// Apple's icon names ("a.circle", "xmark.circle"...), which matched nothing,
/// so every macOS controller was ignored.
void main() {
  late GamepadEventTranslator translator;

  setUp(() {
    GamepadEventTranslator.debugOperatingSystem = 'macos';
    translator = GamepadEventTranslator();
  });
  tearDown(() => GamepadEventTranslator.debugOperatingSystem = null);

  TranslatedGamepadEvent? send(
    String key,
    double value, {
    KeyType type = KeyType.button,
  }) => translator.translateEvent(
    GamepadEvent(
      gamepadId: '0',
      timestamp: 0,
      type: type,
      key: key,
      value: value,
    ),
  );

  test('every button the plugin names is recognised', () {
    const buttons = {
      'a': GamepadInputType.buttonA,
      'b': GamepadInputType.buttonB,
      'x': GamepadInputType.buttonX,
      'y': GamepadInputType.buttonY,
      'leftshoulder': GamepadInputType.buttonLB,
      'rightshoulder': GamepadInputType.buttonRB,
      'menu': GamepadInputType.buttonStart,
      'view': GamepadInputType.buttonSelect,
      'home': GamepadInputType.buttonHome,
      'leftthumbstick': GamepadInputType.leftStickButton,
      'rightthumbstick': GamepadInputType.rightStickButton,
      'dpadup': GamepadInputType.dpadUp,
      'dpaddown': GamepadInputType.dpadDown,
      'dpadleft': GamepadInputType.dpadLeft,
      'dpadright': GamepadInputType.dpadRight,
    };
    for (final MapEntry(:key, :value) in buttons.entries) {
      final press = send(key, 1);
      expect(press?.inputType, value, reason: key);
      expect(press?.isPressed, isTrue, reason: key);
      final release = send(key, 0);
      expect(release?.isReleased, isTrue, reason: key);
    }
  });

  test('analog triggers press past halfway', () {
    expect(send('lefttrigger', 0.3, type: KeyType.analog), isNull);
    final press = send('lefttrigger', 0.8, type: KeyType.analog);
    expect(press?.inputType, GamepadInputType.buttonLT);
    expect(press?.isPressed, isTrue);
  });

  test('the left stick ignores a small push and keeps +Y as up', () {
    expect(send('leftthumbsticky', 0.1, type: KeyType.analog), isNull);
    final up = send('leftthumbsticky', 0.9, type: KeyType.analog);
    expect(up?.inputType, GamepadInputType.leftStickY);
    expect(up?.value, 0.9);
    expect(up?.isPressed, isTrue);
    final centre = send('leftthumbsticky', 0, type: KeyType.analog);
    expect(centre?.isReleased, isTrue);
  });

  test('the D-pad sends all four directions; only the pressed one fires', () {
    final events = [
      send('dpadup', 0),
      send('dpaddown', 0),
      send('dpadleft', 0),
      send('dpadright', 1),
    ].whereType<TranslatedGamepadEvent>().toList();
    expect(events.map((e) => e.inputType), [GamepadInputType.dpadRight]);
  });

  test("Apple's icon names, which the old plugin sent, stay unknown", () {
    expect(send('a.circle', 1), isNull);
    expect(send('xmark.circle', 1), isNull);
  });
}
