import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:gamepads/gamepads.dart';
import 'package:neostation/services/logger_service.dart';

import 'gamepad_glyphs.dart';
import 'gamepad_mapping.dart' hide GamepadConnectionType;

/// Standardized gamepad input types supported by NeoStation.
enum GamepadInputType {
  dpadUp,
  dpadDown,
  dpadLeft,
  dpadRight,

  buttonA,
  buttonB,
  buttonX,
  buttonY,

  buttonLB,
  buttonRB,
  buttonLT,
  buttonRT,

  buttonStart,
  buttonSelect,
  buttonHome,

  leftStickX,
  leftStickY,
  rightStickX,
  rightStickY,

  leftStickButton,
  rightStickButton,

  /// Fallback for unrecognized inputs.
  unknown,
}

/// Represents a standardized gamepad event with additional metadata for processing.
class TranslatedGamepadEvent {
  /// The abstract input type (e.g., buttonA, dpadUp).
  final GamepadInputType inputType;

  /// The raw value of the input (0.0 to 1.0 for digital, -1.0 to 1.0 for analog).
  final double value;

  /// The original hardware key identifier.
  final String originalKey;

  /// Unique identifier for the gamepad device.
  final String gamepadId;

  /// Timestamp when the event occurred.
  final DateTime timestamp;

  /// Indicates if this event represents a new press action.
  final bool isPressed;

  /// Indicates if this event represents a release action.
  final bool isReleased;

  const TranslatedGamepadEvent({
    required this.inputType,
    required this.value,
    required this.originalKey,
    required this.gamepadId,
    required this.timestamp,
    required this.isPressed,
    required this.isReleased,
  });

  @override
  String toString() {
    final state = isPressed
        ? 'PRESSED'
        : isReleased
        ? 'RELEASED'
        : 'UNKNOWN';
    return 'GamepadEvent(${inputType.name}, value: $value, state: $state, original: $originalKey)';
  }
}

/// Android's Menu key. Many generic Bluetooth pads, and Amazon's Fire TV game
/// controller, send it for their ≡ / Start button instead of
/// `KEYCODE_BUTTON_START`; it arrives action-encoded like the button keycodes.
const String _androidMenuKey = 'keycode_menu';

/// Translates raw hardware gamepad events into standardized [TranslatedGamepadEvent] objects.
///
/// This class handles platform-specific quirks, mapping detections, and input normalization
/// to provide a consistent interface for the application.
class GamepadEventTranslator {
  static final _log = LoggerService.instance;

  // Constructor is internal; instances are managed by the application logic.
  GamepadEventTranslator();

  /// The operating system whose controller quirks are translated — Android's
  /// keycode buttons, Linux's axis layout, Windows' GameInput keys. Tests set
  /// it to exercise another platform's path; null means the one the app runs on.
  @visibleForTesting
  static String? debugOperatingSystem;

  static String get _os => debugOperatingSystem ?? Platform.operatingSystem;
  static bool get _isAndroid => _os == 'android';
  static bool get _isLinux => _os == 'linux';
  static bool get _isWindows => _os == 'windows';
  static bool get _isMacOS => _os == 'macos';

  /// Platforms whose plugin names each input by its place on a standard
  /// Xbox-layout gamepad ("a", "dpadup", "leftthumbstickx"...): Windows'
  /// GameInput, and Apple's GameController framework on macOS.
  static bool get _usesNamedKeys => _isWindows || _isMacOS;

  final GamepadMappingDetector _mappingDetector = GamepadMappingDetector();

  /// State cache used to determine press and release transitions.
  final Map<String, Map<GamepadInputType, double>> _previousStates = {};

  /// The keys holding each trigger down, per gamepad.
  final Map<String, Map<GamepadInputType, Set<String>>> _pressedTriggerKeys =
      {};

  /// The last active direction per gamepad and key, so a centred hat or a
  /// released D-pad key reports the direction it lets go of. Per gamepad: with
  /// two pads connected, one pad's hat must not overwrite another's, or the
  /// first pad's release is lost and its D-pad stays held.
  final Map<String, GamepadInputType> _lastDirectionByKey = {};

  /// Connection type metadata per gamepad (e.g., Bluetooth, USB).
  final Map<String, GamepadConnectionType> _connectionTypeCache = {};

  /// System hardware information (VID/PID) used for mapping identification.
  final Map<String, Map<String, dynamic>> _systemInfoCache = {};

  /// Gamepad device names used for profile matching.
  final Map<String, String> _gamepadNameCache = {};

  /// Gamepads whose hat has been pressed, so the D-pad key presses Android
  /// also sends for it can be dropped as duplicates.
  final Map<String, bool> _gamepadUsesAxisHat = {};

  /// Translates a raw [GamepadEvent] into a standardized [TranslatedGamepadEvent].
  ///
  /// Returns null if the event is unrecognized or filtered (e.g., duplicates).
  TranslatedGamepadEvent? translateEvent(GamepadEvent rawEvent) {
    try {
      final gamepadId = rawEvent.gamepadId;
      final key = rawEvent.key.toLowerCase();
      var value = rawEvent.value;
      final timestamp = DateTime.now();
      final eventType = rawEvent.type;

      // ANDROID: D-pad deduplication.
      // When a controller reports via axis_hat, keycode_dpad PRESS events (ACTION_DOWN,
      // raw value=0.0) are filtered to prevent duplicate navigation.
      // RELEASE events (ACTION_UP, raw value=1.0) are allowed through as a safety net:
      // some controllers/drivers omit the axis_hat neutral event on release, which would
      // leave repeat timers running forever if the keycode_dpad release is also filtered.
      if (_isAndroid) {
        if (key == 'axis_hat_x' || key == 'axis_hat_y') {
          // Only a pressed hat counts (±1, the values read as a direction).
          // A motion event carries every axis, so a pad whose D-pad is keys
          // reports its absent hat at 0 on its first motion event, and marking
          // it then would drop every press of its D-pad.
          if (value.abs() == 1.0) _gamepadUsesAxisHat[gamepadId] = true;
        } else if (key.startsWith('keycode_dpad_') &&
            _gamepadUsesAxisHat[gamepadId] == true) {
          // value == 0.0 is ACTION_DOWN (press) — filter it to avoid duplicates.
          // value == 1.0 is ACTION_UP (release) — let it through as a release safety net.
          if (value == 0.0) return null;
        }
      }

      // Retrieve the specific mapping for this device, prioritizing VID/PID if available.
      final mapping = _mappingDetector.getMappingForGamepad(
        gamepadId,
        'Unknown',
        _systemInfoCache[gamepadId],
      );

      // Initialize state tracking for new devices.
      _previousStates.putIfAbsent(gamepadId, () => {});
      final previousState = _previousStates[gamepadId]!;

      // Map the raw key to a standardized input type based on platform and mapping.
      final inputType = _translateToInputType(
        key,
        value,
        mapping,
        gamepadId,
        eventType,
      );

      // Android keycode buttons: ACTION_DOWN=0.0 (pressed), ACTION_UP=1.0
      // (released). Standardize to 1.0 = pressed / 0.0 = released so they fire
      // on press rather than release. Applied to the dpad and every button —
      // face, shoulders, triggers, Start, stick clicks, Mode — all of which
      // otherwise fired their action on release instead of press. Select is
      // the exception: it is a chord modifier whose edges GamepadNavigation
      // reads as they arrive (see its Select handling).
      final isAndroidKeycodeButton =
          _isAndroid &&
          ((key.startsWith('keycode_button_') &&
                  key != 'keycode_button_select') ||
              key == _androidMenuKey);

      if (_isAndroid &&
          (key.startsWith('keycode_dpad_') || isAndroidKeycodeButton)) {
        value = (value == 0.0) ? 1.0 : 0.0;
      }

      // A held shoulder button arrives as a stream of auto-repeat ACTION_DOWNs.
      // Like the d-pad, those repeats are surfaced as continuous press events
      // so holding L1/R1 keeps walking the tabs; the consumer paces them (see
      // the shoulder pacing in GamepadNavigation). Without this the repeats
      // were swallowed as "already pressed" and the hold stalled.
      final isAndroidShoulderKeycode =
          _isAndroid &&
          (key == 'keycode_button_l1' || key == 'keycode_button_r1');

      // LINUX: Invert Y-axis for analog sticks to follow standard conventions.
      if (_isLinux &&
          (inputType == GamepadInputType.leftStickY ||
              inputType == GamepadInputType.rightStickY)) {
        value = -value;
      }

      // Normalize axis values for non-standard controllers (e.g., MagicX).
      value = _normalizeAxisValue(gamepadId, inputType, value);

      if (inputType == GamepadInputType.unknown) {
        return null;
      }

      final isTrigger = GamepadEventTranslator.isTrigger(inputType);

      // LINUX: joydev scales every axis to [-32767, 32767], so an analog
      // trigger rests at -32767. Bring it to [0, 1] like the other platforms.
      if (_isLinux && isTrigger && eventType == KeyType.analog) {
        value = (value / 32767 + 1) / 2;
      }

      final previousValue = previousState[inputType] ?? 0.0;

      final isAnalog =
          inputType == GamepadInputType.leftStickX ||
          inputType == GamepadInputType.leftStickY ||
          inputType == GamepadInputType.rightStickX ||
          inputType == GamepadInputType.rightStickY;

      final isDpadInput = GamepadEventTranslator.isDirectionalInput(inputType);

      var wasPressed = isDpadInput
          ? _isDpadPressed(previousValue, isAnalog: isAnalog)
          : previousValue > 0.5;
      var isNowPressed = isDpadInput
          ? _isDpadPressed(value, isAnalog: isAnalog)
          : value > 0.5;
      // This key's own state, which the dropped-release recovery below reads.
      var keyWasPressed = wasPressed;
      var keyIsPressed = isNowPressed;

      // A trigger can report through an axis and a button at once (Android's
      // AXIS_LTRIGGER and KEYCODE_BUTTON_L2, a DualShock's ABS_Z and BTN_TL2
      // on Linux), interleaved in any order. It is down while any of them is,
      // so one pull is one press. An axis lets go well below where it pressed,
      // so a trigger held near the threshold does not chatter.
      if (isTrigger) {
        final keys = _pressedTriggerKeys
            .putIfAbsent(gamepadId, () => {})
            .putIfAbsent(inputType, () => {});
        wasPressed = keys.isNotEmpty;
        keyWasPressed = keys.contains(key);
        keyIsPressed = value > (keyWasPressed ? 0.3 : 0.5);
        if (keyIsPressed) {
          keys.add(key);
        } else {
          keys.remove(key);
        }
        isNowPressed = keys.isNotEmpty;
      }

      // Recover from a dropped ACTION_UP: when a release never arrives,
      // [previousState] stays stuck "pressed" and edge detection would swallow
      // every later press. Android numbers a held key's ACTION_DOWNs: 0 for the
      // physical press, 1 and up for the auto-repeats that follow it (the first
      // after the long-press timeout, 400 ms by default and up to 1.5 s by user
      // setting). So a DOWN with no repeat count while still "pressed" is a new
      // press, and an auto-repeat never is — a time gap cannot tell them apart.
      final forcePress =
          isAndroidKeycodeButton &&
          keyIsPressed &&
          keyWasPressed &&
          rawEvent.repeat == 0;

      // An auto-repeat is never a new press — not even when the stored state no
      // longer knows the button is down, which happens when a navigation layer
      // is (re)activated mid-hold and clears the button states: B closing a
      // dialog would otherwise have its next repeat close the screen beneath.
      // Held shoulder buttons still walk the tabs through [isRepeatable] below.
      final isAutoRepeat = isAndroidKeycodeButton && rawEvent.repeat > 0;
      final isPressed =
          !isAutoRepeat && ((!wasPressed && isNowPressed) || forcePress);
      final isReleased = wasPressed && !isNowPressed;

      // Update state for future comparisons.
      previousState[inputType] = value;

      // Dispatch event only on state transitions or for continuous directional input.
      final isDirectional = GamepadEventTranslator.isDirectionalInput(
        inputType,
      );
      final isRepeatable = isDirectional || isAndroidShoulderKeycode;

      if (isPressed || isReleased || (isRepeatable && isNowPressed)) {
        final effectiveIsPressed =
            isPressed || (isRepeatable && isNowPressed && !isReleased);
        final effectiveIsReleased = isReleased;

        final translatedEvent = TranslatedGamepadEvent(
          inputType: inputType,
          value: value,
          originalKey: key,
          gamepadId: gamepadId,
          timestamp: timestamp,
          isPressed: effectiveIsPressed,
          isReleased: effectiveIsReleased,
        );

        // Clear directional tracking upon a successful release event.
        if (effectiveIsReleased) {
          _lastDirectionByKey.remove(_directionKey(gamepadId, key, eventType));
        }

        return translatedEvent;
      }

      return null;
    } catch (e) {
      _log.e('[GamepadTranslator] Error translating event: $e');
      return null;
    }
  }

  /// Maps a platform-specific key and value to a [GamepadInputType].
  GamepadInputType _translateToInputType(
    String key,
    double value,
    GamepadMapping mapping,
    String gamepadId,
    KeyType eventType,
  ) {
    // WINDOWS and MACOS: GameInput (Windows) and GameController (macOS) emit
    // standardized, named keys (a/b/x/y, dpadUp, leftShoulder,
    // leftThumbstickX, leftTrigger, ...) with a consistent layout across
    // controllers, so we map them directly and skip the WinMM positional/POV
    // heuristics entirely.
    if (_usesNamedKeys) {
      final gameInput = _translateGameInputKey(key);
      if (gameInput != null) {
        return gameInput;
      }
    }

    // LINUX: The plugin says whether a numeric key is a button or an axis, so
    // nothing below, which tells them apart by name, sees a Linux event.
    if (_isLinux) {
      return eventType == KeyType.button
          ? _translateButtonEvent(key, mapping, gamepadId)
          : _translateLinuxAxis(key, value, gamepadId);
    }

    // D-pad translation for other platforms.
    if (_isDpadEvent(key)) {
      return _translateDpadEvent(key, value, mapping, gamepadId);
    }

    // Button translation for other platforms.
    if (_isButtonEvent(key)) {
      return _translateButtonEvent(key, mapping, gamepadId);
    }

    // Analog stick translation for other platforms.
    if (_isAnalogEvent(key)) {
      return _translateAnalogEvent(key);
    }

    return GamepadInputType.unknown;
  }

  /// Maps a Windows GameInput named key to a [GamepadInputType].
  ///
  /// GameInput reports a standardized Xbox-style layout, so this mapping is the
  /// same for every controller regardless of vendor/VID/PID. Keys arrive
  /// lower-cased. Returns null for keys that aren't part of the GameInput
  /// gamepad vocabulary. The macOS plugin sends the same names, plus "home".
  /// GameInput's standard gamepad state has no guide button, so Windows never
  /// sends that one.
  GamepadInputType? _translateGameInputKey(String key) {
    switch (key) {
      // Face buttons.
      case 'a':
        return GamepadInputType.buttonA;
      case 'b':
        return GamepadInputType.buttonB;
      case 'x':
        return GamepadInputType.buttonX;
      case 'y':
        return GamepadInputType.buttonY;

      // D-pad (reported as digital buttons: 1.0 pressed, 0.0 released).
      case 'dpadup':
        return GamepadInputType.dpadUp;
      case 'dpaddown':
        return GamepadInputType.dpadDown;
      case 'dpadleft':
        return GamepadInputType.dpadLeft;
      case 'dpadright':
        return GamepadInputType.dpadRight;

      // Shoulders and triggers. Triggers arrive as analog [0, 1]; the press
      // edge is detected against the 0.5 threshold downstream.
      case 'leftshoulder':
        return GamepadInputType.buttonLB;
      case 'rightshoulder':
        return GamepadInputType.buttonRB;
      case 'lefttrigger':
        return GamepadInputType.buttonLT;
      case 'righttrigger':
        return GamepadInputType.buttonRT;

      // System buttons.
      case 'menu':
        return GamepadInputType.buttonStart;
      case 'view':
        return GamepadInputType.buttonSelect;
      // macOS only: GameInput's gamepad state has no guide button.
      case 'home':
        return GamepadInputType.buttonHome;

      // Stick clicks.
      case 'leftthumbstick':
        return GamepadInputType.leftStickButton;
      case 'rightthumbstick':
        return GamepadInputType.rightStickButton;

      // Analog sticks, [-1, 1] with 0 centered (+Y is up, +X is right).
      case 'leftthumbstickx':
        return GamepadInputType.leftStickX;
      case 'leftthumbsticky':
        return GamepadInputType.leftStickY;
      case 'rightthumbstickx':
        return GamepadInputType.rightStickX;
      case 'rightthumbsticky':
        return GamepadInputType.rightStickY;
    }
    return null;
  }

  /// The ABS code (linux/input-event-codes.h) behind each joydev axis index of
  /// the common layout (xpad, hid-sony, hid-playstation), for a pad whose
  /// plugin reported no axis map.
  static const _defaultLinuxAxisCodes = [0, 1, 2, 3, 4, 5, 16, 17];

  /// Translates a Linux joydev axis. joydev numbers a pad's axes in order of
  /// the ABS codes it has, so the same index is a different axis on different
  /// pads; the plugin reports each index's code.
  GamepadInputType _translateLinuxAxis(
    String key,
    double value,
    String gamepadId,
  ) {
    final reported = _systemInfoCache[gamepadId]?['axisMap'];
    final codes = reported is List && reported.isNotEmpty
        ? reported.cast<int>()
        : _defaultLinuxAxisCodes;
    final index = int.tryParse(key);
    if (index == null || index < 0 || index >= codes.length) {
      return GamepadInputType.unknown;
    }
    // Z/RZ are the analog triggers on a pad with its right stick on RX/RY,
    // and the right stick itself on generic HID pads.
    final zIsTrigger = codes.contains(3) && codes.contains(4);
    switch (codes[index]) {
      case 0: // ABS_X
        return GamepadInputType.leftStickX;
      case 1: // ABS_Y
        return GamepadInputType.leftStickY;
      case 2: // ABS_Z
        return zIsTrigger
            ? GamepadInputType.buttonLT
            : GamepadInputType.rightStickX;
      case 3: // ABS_RX
        return GamepadInputType.rightStickX;
      case 4: // ABS_RY
        return GamepadInputType.rightStickY;
      case 5: // ABS_RZ
        return zIsTrigger
            ? GamepadInputType.buttonRT
            : GamepadInputType.rightStickY;
      case 9: // ABS_GAS
        return GamepadInputType.buttonRT;
      case 10: // ABS_BRAKE
        return GamepadInputType.buttonLT;
      case 16: // ABS_HAT0X
        return _hatDirection(
          gamepadId,
          key,
          value,
          GamepadInputType.dpadLeft,
          GamepadInputType.dpadRight,
        );
      case 17: // ABS_HAT0Y
        return _hatDirection(
          gamepadId,
          key,
          value,
          GamepadInputType.dpadUp,
          GamepadInputType.dpadDown,
        );
      case 20: // ABS_HAT2X: the Steam Deck's R2 under hid-steam
        return GamepadInputType.buttonRT;
      case 21: // ABS_HAT2Y: and its L2
        return GamepadInputType.buttonLT;
    }
    return GamepadInputType.unknown;
  }

  /// A hat axis's direction. Centred, it is the one being let go, so that
  /// direction's release is reported.
  GamepadInputType _hatDirection(
    String gamepadId,
    String key,
    double value,
    GamepadInputType negative,
    GamepadInputType positive,
  ) {
    final entry = _directionKey(gamepadId, key, KeyType.analog);
    if (value < -0.5) return _lastDirectionByKey[entry] = negative;
    if (value > 0.5) return _lastDirectionByKey[entry] = positive;
    return _lastDirectionByKey[entry] ?? GamepadInputType.unknown;
  }

  /// [key]'s entry in [_lastDirectionByKey] for [gamepadId]. Linux numbers
  /// buttons and axes separately, so on an Xbox pad button 6 (Select) and
  /// axis 6 (the D-pad's X axis) share a key: releasing Select mid-hold would
  /// forget the D-pad's direction, and its release would never be reported.
  String _directionKey(String gamepadId, String key, KeyType eventType) =>
      '$gamepadId|${_isLinux && eventType == KeyType.analog ? 'axis:$key' : key}';

  /// Determines if a key identifier corresponds to a D-pad (directional) input.
  bool _isDpadEvent(String key) {
    return key == 'pov' || // Windows POV
        key == 'axis_hat_x' || // Android Horizontal
        key == 'axis_hat_y' || // Android Vertical
        // Android fallback for controllers not using AXIS_HAT.
        key == 'keycode_dpad_up' ||
        key == 'keycode_dpad_down' ||
        key == 'keycode_dpad_left' ||
        key == 'keycode_dpad_right';
  }

  /// Determines if a key identifier corresponds to a physical button.
  bool _isButtonEvent(String key) {
    // Inputs starting with "axis" are generally analog, not digital buttons.
    if (key.startsWith('axis')) return false;

    return key.startsWith('button-') || // Windows/Linux hyphenated format.
        key.startsWith('button_') || // Linux underscore format.
        (key.isNotEmpty &&
            key.length <= 2 &&
            int.tryParse(key) != null) || // Direct numeric identifiers.
        key.startsWith('keycode_button_') || // Android keycodes.
        key == _androidMenuKey;
  }

  /// Determines if a key identifier corresponds to an analog axis input.
  bool _isAnalogEvent(String key) {
    return (key.startsWith('axis_') &&
            !key.contains('hat') && // Exclude Android D-pad axes.
            !key.contains('brake') &&
            !key.contains('gas')) ||
        key == 'dwxpos' || // Windows Left Stick X
        key == 'dwypos' || // Windows Left Stick Y
        key == 'dwzpos' || // Windows Right Stick Y
        key == 'dwrpos'; // Windows Right Stick X
  }

  /// Translates platform-specific D-pad inputs.
  GamepadInputType _translateDpadEvent(
    String key,
    double value,
    GamepadMapping mapping,
    String gamepadId,
  ) {
    // Not a Linux key, so the event type doesn't change the entry: the
    // clear-on-release, which passes the event's own type, finds it.
    final entry = _directionKey(gamepadId, key, KeyType.button);
    if (_isWindows && key == 'pov') {
      // Windows uses angular values for POV in hundredths of a degree (0-36000).
      // Supports both cardinal and diagonal directions.
      if (value == 0.0 ||
          value == 36000.0 ||
          (value > 31500.0 && value < 36000.0) ||
          (value > 0.0 && value < 4500.0)) {
        return _lastDirectionByKey[entry] = GamepadInputType.dpadUp;
      }
      if (value == 9000.0 || (value > 4500.0 && value < 13500.0)) {
        return _lastDirectionByKey[entry] = GamepadInputType.dpadRight;
      }
      if (value == 18000.0 || (value > 13500.0 && value < 22500.0)) {
        return _lastDirectionByKey[entry] = GamepadInputType.dpadDown;
      }
      if (value == 27000.0 || (value > 22500.0 && value < 31500.0)) {
        return _lastDirectionByKey[entry] = GamepadInputType.dpadLeft;
      }

      // -1.0 or 65535.0 typically indicate neutral (centered) position.
      if (value == -1.0 || value == 65535.0 || value < 0) {
        return _lastDirectionByKey[entry] ?? GamepadInputType.unknown;
      }

      return _lastDirectionByKey[entry] ?? GamepadInputType.unknown;
    }

    if (_isAndroid) {
      // Direct D-pad keycodes (used by controllers not reporting via AXIS_HAT).
      switch (key) {
        case 'keycode_dpad_up':
          return _lastDirectionByKey[entry] = GamepadInputType.dpadUp;
        case 'keycode_dpad_down':
          return _lastDirectionByKey[entry] = GamepadInputType.dpadDown;
        case 'keycode_dpad_left':
          return _lastDirectionByKey[entry] = GamepadInputType.dpadLeft;
        case 'keycode_dpad_right':
          return _lastDirectionByKey[entry] = GamepadInputType.dpadRight;
      }

      // Standard Android axis-based D-pad.
      if (key == 'axis_hat_x') {
        if (value == -1.0) {
          return _lastDirectionByKey[entry] = GamepadInputType.dpadLeft;
        }
        if (value == 1.0) {
          return _lastDirectionByKey[entry] = GamepadInputType.dpadRight;
        }
        return _lastDirectionByKey[entry] ?? GamepadInputType.unknown;
      }
      if (key == 'axis_hat_y') {
        if (value == 1.0) {
          return _lastDirectionByKey[entry] = GamepadInputType.dpadUp;
        }
        if (value == -1.0) {
          return _lastDirectionByKey[entry] = GamepadInputType.dpadDown;
        }
        return _lastDirectionByKey[entry] ?? GamepadInputType.unknown;
      }
    }

    return GamepadInputType.unknown;
  }

  /// Translates platform-specific button inputs.
  GamepadInputType _translateButtonEvent(
    String key,
    GamepadMapping mapping,
    String gamepadId,
  ) {
    if (_isWindows || _isLinux) {
      String normalizedKey = key;

      // Standardize direct numeric identifiers (e.g., "0", "1") to "button-X".
      if (key.length <= 2 && int.tryParse(key) != null) {
        normalizedKey = 'button-$key';
      }
      // Standardize underscore notation to hyphenated format.
      else if (key.startsWith('button_')) {
        normalizedKey = key.replaceAll('_', '-');
      }

      // Sony PlayStation controllers (VID 054C) often require custom mapping.
      if (_isSonyController(gamepadId)) {
        if (_isWindows) {
          // Native DirectInput mode (typically >= 12 buttons).
          // Note: XInput compatibility modes use standard Xbox layouts.
          final buttonCount =
              _systemInfoCache[gamepadId]?['buttonCount'] as int?;
          if (buttonCount != null && buttonCount >= 12) {
            switch (normalizedKey) {
              case 'button-0':
                return GamepadInputType.buttonY; // Triangle
              case 'button-1':
                return GamepadInputType.buttonB; // Circle
              case 'button-2':
                return GamepadInputType.buttonA; // Cross
              case 'button-3':
                return GamepadInputType.buttonX; // Square
              case 'button-4':
                return GamepadInputType.buttonLB; // L1
              case 'button-5':
                return GamepadInputType.buttonRB; // R1
              case 'button-6':
                return GamepadInputType.buttonLT; // L2
              case 'button-7':
                return GamepadInputType.buttonRT; // R2
              case 'button-8':
                return GamepadInputType.buttonSelect; // Share/Create
              case 'button-9':
                return GamepadInputType.buttonStart; // Options
              case 'button-10':
                return GamepadInputType.leftStickButton; // L3
              case 'button-11':
                return GamepadInputType.rightStickButton; // R3
              case 'button-12':
                return GamepadInputType.buttonHome; // PS Button
            }
          }
        } else if (_isLinux) {
          // DualShock 4 / DualSense via hid-sony driver.
          switch (normalizedKey) {
            case 'button-0':
              return GamepadInputType.buttonX; // Square
            case 'button-1':
              return GamepadInputType.buttonA; // Cross
            case 'button-2':
              return GamepadInputType.buttonB; // Circle
            case 'button-3':
              return GamepadInputType.buttonY; // Triangle
            case 'button-4':
              return GamepadInputType.buttonLB; // L1
            case 'button-5':
              return GamepadInputType.buttonRB; // R1
            case 'button-6':
              return GamepadInputType.buttonLT; // L2
            case 'button-7':
              return GamepadInputType.buttonRT; // R2
            case 'button-8':
              return GamepadInputType.buttonSelect; // Share
            case 'button-9':
              return GamepadInputType.buttonStart; // Options
            case 'button-10':
              return GamepadInputType.leftStickButton; // L3
            case 'button-11':
              return GamepadInputType.rightStickButton; // R3
            case 'button-12':
              return GamepadInputType.buttonHome; // PS Button
          }
        }
      }

      if (_isLinux) {
        final connectionType =
            _connectionTypeCache[gamepadId] ?? GamepadConnectionType.unknown;
        final isBluetooth = connectionType == GamepadConnectionType.bluetooth;

        if (isBluetooth) {
          // Bluetooth-specific layout on Linux.
          switch (normalizedKey) {
            case 'button-0':
              return GamepadInputType.buttonA;
            case 'button-1':
              return GamepadInputType.buttonB;
            case 'button-3':
              return GamepadInputType.buttonX;
            case 'button-4':
              return GamepadInputType.buttonY;
            case 'button-6':
              return GamepadInputType.buttonLB;
            case 'button-7':
              return GamepadInputType.buttonRB;
            case 'button-10':
              return GamepadInputType.buttonSelect;
            case 'button-11':
              return GamepadInputType.buttonStart;
            case 'button-13':
              return GamepadInputType.buttonHome;
            case 'button-14':
              return GamepadInputType.leftStickButton;
            case 'button-15':
              return GamepadInputType.rightStickButton;
          }
        } else {
          // Standard USB/Wireless layout on Linux.
          switch (normalizedKey) {
            case 'button-0':
              return GamepadInputType.buttonA;
            case 'button-1':
              return GamepadInputType.buttonB;
            case 'button-2':
              return GamepadInputType.buttonX;
            case 'button-3':
              return GamepadInputType.buttonY;
            case 'button-4':
              return GamepadInputType.buttonLB;
            case 'button-5':
              return GamepadInputType.buttonRB;
            case 'button-6':
              return GamepadInputType.buttonSelect;
            case 'button-7':
              return GamepadInputType.buttonStart;
            case 'button-8':
              return GamepadInputType.buttonHome;
            case 'button-9':
              return GamepadInputType.leftStickButton;
            case 'button-10':
              return GamepadInputType.rightStickButton;
          }
        }
      } else {
        // Standard Windows mapping (XInput/DirectInput defaults).
        switch (normalizedKey) {
          case 'button-0':
            return GamepadInputType.buttonA;
          case 'button-1':
            return GamepadInputType.buttonB;
          case 'button-2':
            return GamepadInputType.buttonX;
          case 'button-3':
            return GamepadInputType.buttonY;
          case 'button-4':
            return GamepadInputType.buttonLB;
          case 'button-5':
            return GamepadInputType.buttonRB;
          case 'button-6':
            return GamepadInputType.buttonSelect;
          case 'button-7':
            return GamepadInputType.buttonStart;
          case 'button-8':
            return GamepadInputType.leftStickButton;
          case 'button-9':
            return GamepadInputType.rightStickButton;
          case 'button-10':
            return GamepadInputType.buttonHome;
        }
      }
    }

    if (_isAndroid) {
      switch (key) {
        case 'keycode_button_a':
          return GamepadInputType.buttonA;
        case 'keycode_button_b':
          return GamepadInputType.buttonB;
        case 'keycode_button_x':
          return GamepadInputType.buttonX;
        case 'keycode_button_y':
          return GamepadInputType.buttonY;
        case 'keycode_button_l1':
          return GamepadInputType.buttonLB;
        case 'keycode_button_r1':
          return GamepadInputType.buttonRB;
        case 'keycode_button_l2':
          return GamepadInputType.buttonLT;
        case 'keycode_button_r2':
          return GamepadInputType.buttonRT;
        case 'keycode_button_select':
          return GamepadInputType.buttonSelect;
        case 'keycode_button_start':
        case _androidMenuKey:
          return GamepadInputType.buttonStart;
        case 'keycode_button_thumbl':
          return GamepadInputType.leftStickButton;
        case 'keycode_button_thumbr':
          return GamepadInputType.rightStickButton;
        case 'keycode_button_mode':
          return GamepadInputType.buttonHome;
      }
    }

    return GamepadInputType.unknown;
  }

  /// Translates platform-specific analog axis inputs.
  GamepadInputType _translateAnalogEvent(String key) {
    switch (key) {
      // Left Stick X.
      case 'axis_x':
      case 'axis_0':
      case 'dwxpos': // Windows
        return GamepadInputType.leftStickX;

      // Left Stick Y.
      case 'axis_y':
      case 'axis_1':
      case 'dwypos': // Windows
        return GamepadInputType.leftStickY;

      // Right Stick X (AXIS_Z is standard, AXIS_RX is common on PS/Generic controllers).
      case 'axis_z':
      case 'axis_rx':
      case 'axis_2':
      case 'dwrpos': // Windows
        return GamepadInputType.rightStickX;

      // Right Stick Y (AXIS_RZ is standard, AXIS_RY is common on PS/Generic controllers).
      case 'axis_rz':
      case 'axis_ry':
      case 'axis_3':
      case 'dwzpos': // Windows
        return GamepadInputType.rightStickY;

      // Analog Left Trigger.
      case 'axis_ltrigger':
      case 'axis_4':
        return GamepadInputType.buttonLT;

      // Analog Right Trigger.
      case 'axis_rtrigger':
      case 'axis_5':
        return GamepadInputType.buttonRT;
    }

    return GamepadInputType.unknown;
  }

  /// Determines if a D-pad or analog input should be considered "pressed" based on platform-specific thresholds.
  bool _isDpadPressed(double value, {bool isAnalog = false}) {
    if (_usesNamedKeys) {
      // GameInput and GameController report normalized values: analog sticks
      // in [-1, 1] centered at 0, and D-pad buttons as 0.0 (released) to 1.0
      // (pressed).
      if (isAnalog) {
        // Deadzone for the press/release edge; the nav layer applies its own
        // (larger) directional threshold for the actual action.
        return value.abs() > 0.5;
      }
      return value > 0.5;
    }

    if (_isAndroid) {
      // Android uses absolute values for directionality.
      return value.abs() >= 0.5;
    }

    if (_isLinux) {
      // Linux uses extreme values (32767) for directional pressure.
      return value.abs() == 32767.0;
    }

    // Default fallback: any non-zero value indicates input.
    return value != 0.0;
  }

  /// Updates the connection type for a specific gamepad.
  void updateGamepadConnectionType(
    String gamepadId,
    GamepadConnectionType connectionType,
  ) {
    _connectionTypeCache[gamepadId] = connectionType;
  }

  /// Registers system information (VID/PID, button count, etc.) for a gamepad.
  void updateGamepadSystemInfo(
    String gamepadId,
    Map<String, dynamic>? systemInfo,
  ) {
    if (systemInfo != null) {
      _systemInfoCache[gamepadId] = systemInfo;
    }
  }

  /// Registers the device name for a gamepad, used for profile matching.
  void updateGamepadName(String gamepadId, String name) {
    _gamepadNameCache[gamepadId] = name.toLowerCase();
  }

  /// Normalizes analog axis values for controllers with non-standard ranges.
  ///
  /// For example, MagicX and similar budget controllers may report axes in a [0, 1] range
  /// with a 0.5 neutral point, instead of the standard [-1, 1] range.
  double _normalizeAxisValue(
    String gamepadId,
    GamepadInputType inputType,
    double value,
  ) {
    final name = _gamepadNameCache[gamepadId] ?? '';
    if (name.isEmpty) return value;

    // MagicX Profile: Sticks are in [0, 1], Y-axis is already inverted by the event listener -> [-1, 0].
    if (name.contains('magicx')) {
      switch (inputType) {
        case GamepadInputType.leftStickX:
        case GamepadInputType.rightStickX:
          // Transform [0, 1] with 0.5 neutral -> [-1, 1] with 0 neutral.
          return (value - 0.5) * 2.0;
        case GamepadInputType.leftStickY:
        case GamepadInputType.rightStickY:
          // Transform [-1, 0] with -0.5 neutral (Android post-inversion) -> [-1, 1] with 0 neutral.
          return (value + 0.5) * 2.0;
        default:
          break;
      }
    }

    return value;
  }

  /// The face button in the West position (left of the diamond) on
  /// [gamepadId]. See [isWestReportedAsY].
  GamepadInputType westButtonFor(String gamepadId) =>
      isWestReportedAsY(_systemInfoCache[gamepadId])
      ? GamepadInputType.buttonY
      : GamepadInputType.buttonX;

  /// Whether a controller's West face button arrives as [GamepadInputType.buttonY].
  ///
  /// The face buttons are otherwise translated on the Xbox layout, where X is
  /// West and Y is North. The AYN built-in controller (Thor, Odin; VID 2020)
  /// names its keycodes after its Nintendo-style labels instead: West, labelled
  /// Y, sends KEYCODE_BUTTON_Y and North, labelled X, sends KEYCODE_BUTTON_X
  /// (confirmed on the Thor).
  static bool isWestReportedAsY(Map<String, dynamic>? systemInfo) {
    if (!_isAndroid) return false;
    final vendorId = (systemInfo?['vendorId'] as String?)?.toLowerCase();
    return vendorId == '2020';
  }

  /// The button-glyph style that matches [gamepadId]'s face-button labels.
  GamepadGlyphStyle glyphStyleFor(String gamepadId) =>
      GamepadGlyphs.isPlayStationController(
        vendorId: _systemInfoCache[gamepadId]?['vendorId'] as String?,
        name: _gamepadNameCache[gamepadId],
      )
      ? GamepadGlyphStyle.playstation
      : GamepadGlyphStyle.xbox;

  /// Checks if a gamepad is a Sony (PlayStation) device based on Vendor ID.
  bool _isSonyController(String gamepadId) {
    final vendorId = (_systemInfoCache[gamepadId]?['vendorId'] as String?)
        ?.toLowerCase();
    return vendorId == '054c';
  }

  /// Clears only the per-button press/release tracking, keeping the device
  /// detection caches (mapping, connection type, names) intact.
  ///
  /// Used when a navigation layer is (re)activated: a button held while the
  /// layer was inactive never delivers its release here, so the stale "still
  /// pressed" state would swallow the next press of that button.
  void clearButtonStates() {
    _previousStates.clear();
    _pressedTriggerKeys.clear();
    _lastDirectionByKey.clear();
  }

  /// Clears all internal state caches.
  void clearStates() {
    _previousStates.clear();
    _pressedTriggerKeys.clear();
    _connectionTypeCache.clear();
    _systemInfoCache.clear();
    _lastDirectionByKey.clear();
    _gamepadNameCache.clear();
    _gamepadUsesAxisHat.clear();
  }

  /// Checks if an input type represents a directional (D-pad or stick) movement.
  static bool isDirectionalInput(GamepadInputType inputType) {
    switch (inputType) {
      case GamepadInputType.dpadUp:
      case GamepadInputType.dpadDown:
      case GamepadInputType.dpadLeft:
      case GamepadInputType.dpadRight:
      case GamepadInputType.leftStickX:
      case GamepadInputType.leftStickY:
        return true;
      default:
        return false;
    }
  }

  /// Checks if an input type represents a primary action button (A, B, X, Y).
  static bool isActionButton(GamepadInputType inputType) {
    switch (inputType) {
      case GamepadInputType.buttonA:
      case GamepadInputType.buttonB:
      case GamepadInputType.buttonX:
      case GamepadInputType.buttonY:
        return true;
      default:
        return false;
    }
  }

  /// Checks if an input type represents L2 or R2.
  static bool isTrigger(GamepadInputType inputType) =>
      inputType == GamepadInputType.buttonLT ||
      inputType == GamepadInputType.buttonRT;

  /// Checks if an input type represents a shoulder button or trigger.
  static bool isShoulderButton(GamepadInputType inputType) {
    switch (inputType) {
      case GamepadInputType.buttonLB:
      case GamepadInputType.buttonRB:
      case GamepadInputType.buttonLT:
      case GamepadInputType.buttonRT:
        return true;
      default:
        return false;
    }
  }
}
