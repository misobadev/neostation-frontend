import Cocoa
import GameController
import FlutterMacOS

public class GamepadsDarwinPlugin: NSObject, FlutterPlugin {
    let channel: FlutterMethodChannel
    let gamepads = GamepadsListener()

    init(channel: FlutterMethodChannel) {
        self.channel = channel
        super.init()

        self.gamepads.listener = onGamepadEvent
    }

    public static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "xyz.luan/gamepads", binaryMessenger: registrar.messenger)
        let instance = GamepadsDarwinPlugin(channel: channel)
        registrar.addMethodCallDelegate(instance, channel: channel)
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "listGamepads":
            result(listGamepads())
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func onGamepadEvent(gamepadId: Int, gamepad: GCExtendedGamepad, element: GCControllerElement) {
        for input in namedInputs(gamepad: gamepad, element: element) {
            let arguments: [String: Any] = [
                "gamepadId": String(gamepadId),
                "time": Int(getTimestamp(gamepad: gamepad)),
                "type": input.isAnalog ? "analog" : "button",
                "key": input.key,
                "value": input.value,
            ]
            channel.invokeMethod("onGamepadEvent", arguments: arguments)
        }
    }

    /// Names the input that changed by the control it is on the gamepad
    /// (south face button, left stick, D-pad...), not by how it looks.
    ///
    /// Apple's GCExtendedGamepad gives every controller the same layout: on a
    /// DualSense, buttonA is Cross; on an Xbox pad, it is A. So these names
    /// mean the same thing on every controller. They are the names the
    /// Windows plugin already sends ("a", "dpadup", "leftthumbstickx"...), so
    /// the Dart side translates both platforms with one table.
    ///
    /// The old code sent element.sfSymbolsName instead: the name of the icon
    /// Apple draws for the button, such as "a.circle" on an Xbox pad but
    /// "xmark.circle" on a DualSense. NeoStation recognised none of those, so
    /// it dropped every event from every controller on macOS.
    private func namedInputs(
        gamepad: GCExtendedGamepad,
        element: GCControllerElement
    ) -> [(key: String, value: Float, isAnalog: Bool)] {
        // Sticks and the D-pad report as one element with two axes.
        if isPart(element, of: gamepad.dpad) {
            let dpad = gamepad.dpad
            return [
                ("dpadup", dpad.up.value, false),
                ("dpaddown", dpad.down.value, false),
                ("dpadleft", dpad.left.value, false),
                ("dpadright", dpad.right.value, false),
            ]
        }
        if isPart(element, of: gamepad.leftThumbstick) {
            return [
                ("leftthumbstickx", gamepad.leftThumbstick.xAxis.value, true),
                ("leftthumbsticky", gamepad.leftThumbstick.yAxis.value, true),
            ]
        }
        if isPart(element, of: gamepad.rightThumbstick) {
            return [
                ("rightthumbstickx", gamepad.rightThumbstick.xAxis.value, true),
                ("rightthumbsticky", gamepad.rightThumbstick.yAxis.value, true),
            ]
        }

        guard let button = element as? GCControllerButtonInput,
              let key = buttonName(gamepad: gamepad, button: button)
        else {
            return []
        }
        return [(key, button.value, button.isAnalog)]
    }

    private func buttonName(gamepad: GCExtendedGamepad, button: GCControllerButtonInput) -> String? {
        if button === gamepad.buttonA { return "a" }
        if button === gamepad.buttonB { return "b" }
        if button === gamepad.buttonX { return "x" }
        if button === gamepad.buttonY { return "y" }
        if button === gamepad.leftShoulder { return "leftshoulder" }
        if button === gamepad.rightShoulder { return "rightshoulder" }
        if button === gamepad.leftTrigger { return "lefttrigger" }
        if button === gamepad.rightTrigger { return "righttrigger" }
        if #available(macOS 10.14.1, *) {
            if button === gamepad.leftThumbstickButton { return "leftthumbstick" }
            if button === gamepad.rightThumbstickButton { return "rightthumbstick" }
        }
        if #available(macOS 10.15, *) {
            // Start / Options / ≡.
            if button === gamepad.buttonMenu { return "menu" }
            // Select / Share / Create / ⧉.
            if button === gamepad.buttonOptions { return "view" }
        }
        if #available(macOS 11.0, *) {
            // PS / Xbox / Home. macOS may keep this one for itself.
            if button === gamepad.buttonHome { return "home" }
        }
        return nil
    }

    /// Whether [element] is [pad] itself or one of its buttons or axes:
    /// depending on the controller, the change handler can report either.
    private func isPart(_ element: GCControllerElement, of pad: GCControllerDirectionPad) -> Bool {
        return element === pad
            || element === pad.xAxis || element === pad.yAxis
            || element === pad.up || element === pad.down
            || element === pad.left || element === pad.right
    }

    private func getNameForElement(element: GCControllerElement) -> String? {
        if #available(macOS 11.0, *) {
            return element.sfSymbolsName
        } else {
            return nil
        }
    }

    private func getTimestamp(gamepad: GCExtendedGamepad) -> TimeInterval {
        if #available(macOS 11.0, *) {
            return gamepad.lastEventTimestamp
        } else {
            return Date().timeIntervalSince1970
        }
    }

    private func getName(gamepad: GCExtendedGamepad) -> String {
        if #available(macOS 11.0, *) {
            let device = gamepad.device
            return maybeConcat(device?.vendorName, device?.productCategory) ?? "Unknown device"
        } else {
            return "Unknown device"
        }
    }

    private func listGamepads() -> [[String: Any?]] {
        return gamepads.gamepads.map { entry in
            [ "id": String(entry.id), "name": getName(gamepad: entry.gamepad) ]
        }
    }

    private func maybeConcat(_ string1: String?, _ string2: String) -> String {
        return maybeConcat(string1, string2)!
    }

    private func maybeConcat(_ strings: String?...) -> String? {
        let nonNull = strings.compactMap { $0 }
        if (nonNull.isEmpty) {
            return nil
        }
        return nonNull.joined(separator: " - ")
    }
}

extension Optional {
    func map<T>(_ closure: (Wrapped) -> T) -> T? {
        if let value = self {
            return closure(value)
        } else {
            return nil
        }
    }
}
