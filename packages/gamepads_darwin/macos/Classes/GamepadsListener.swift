import Foundation
import GameController

/// One connected controller and the id NeoStation knows it by.
struct ConnectedGamepad {
    let id: Int
    let gamepad: GCExtendedGamepad
}

class GamepadsListener {
    private(set) var gamepads: [ConnectedGamepad] = []
    var listener: ((Int, GCExtendedGamepad, GCControllerElement) -> Void)?

    init() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(joystickDidConnect),
            name: .GCControllerDidConnect,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(joystickDidDisconnect),
            name: .GCControllerDidDisconnect,
            object: nil
        )

        // A controller that was already plugged in or paired when NeoStation
        // started is listed here. macOS does not promise a connect
        // notification for it, so without this it could stay silent until it
        // is unplugged and plugged back in. register() ignores a controller it
        // already knows, so a late notification for the same one is harmless.
        for controller in GCController.controllers() {
            register(controller)
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func joystickDidConnect(notification: NSNotification) {
        if let controller = notification.object as? GCController {
            register(controller)
        }
    }

    @objc private func joystickDidDisconnect(notification: NSNotification) {
        if let controller = notification.object as? GCController {
            controller.extendedGamepad?.valueChangedHandler = nil
            gamepads.removeAll(where: { $0.gamepad.controller === controller })
        }
    }

    private func register(_ controller: GCController) {
        // Only controllers with the full modern layout (two sticks, four face
        // buttons, shoulders, triggers) are handled, as before.
        guard let gamepad = controller.extendedGamepad else { return }
        if gamepads.contains(where: { $0.gamepad.controller === controller }) {
            return
        }

        let gamepadId = nextFreeId()
        gamepads.append(ConnectedGamepad(id: gamepadId, gamepad: gamepad))
        controller.playerIndex = toPlayerIndex(index: gamepadId)

        // The id is fixed for as long as this controller stays connected, so
        // disconnecting another controller never renumbers this one.
        gamepad.valueChangedHandler = { [weak self] gamepad, element in
            self?.listener?(gamepadId, gamepad, element)
        }
    }

    /// The lowest id no connected controller is using, so the first
    /// controller is always 0 (player 1).
    private func nextFreeId() -> Int {
        let used = Set(gamepads.map { $0.id })
        var id = 0
        while used.contains(id) {
            id += 1
        }
        return id
    }

    private func toPlayerIndex(index: Int) -> GCControllerPlayerIndex {
        switch index {
        case 0:
            return GCControllerPlayerIndex.index1
        case 1:
            return GCControllerPlayerIndex.index2
        case 2:
            return GCControllerPlayerIndex.index3
        case 3:
            return GCControllerPlayerIndex.index4
        default:
            return GCControllerPlayerIndex.indexUnset
        }
    }
}
