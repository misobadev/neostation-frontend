
#include <wtypes.h>

#include <windows.h>
#include <functional>
#include <iostream>
#include <list>
#include <map>
#include <mutex>
#include <optional>
#include <GameInput.h>

#include "steam_controller.h"

struct GamepadData {
  std::string id;
  std::string name;
  int num_buttons;
  bool stop_thread;
  bool alive;
  int vendor_id;
  int product_id;
};

struct Event {
  int time;
  std::string type;
  std::string key;
  double value;
};

class Gamepads {
 private:
  std::list<GamepadData*> gamepads;
  // Guards |gamepads|: GameInput's callback, the Steam Controller reader and
  // the platform thread all use it.
  std::mutex gamepads_mutex;

  SteamControllerReader steam_controller_reader;
  // The Steam Controllers in |gamepads| and their last state. Only the reader
  // thread touches it.
  struct SteamControllerPad {
    GamepadData* gamepad;
    GameInputGamepadState state;
  };
  std::map<std::string, SteamControllerPad> steam_controllers;

  void start_steam_controller_reader();
  void on_steam_controller_state(const std::string& id,
                                 const GameInputGamepadState& state);

  GameInputCallbackToken deviceCallbackToken = 0;
  // Set only when RegisterDeviceCallback succeeded and wrote the token.
  bool deviceCallbackRegistered = false;
  void read_gamepad(GamepadData* gamepad, IGameInputDevice* device);

  void on_gamepad_connected(IGameInputDevice* device);
  void on_gamepad_disconnected(IGameInputDevice* device);

 public:
  std::optional<std::function<void(GamepadData* gamepad, const Event& event)>>
      event_emitter;
  void init();
  void stop();
  // Copies, so a gamepad that disconnects meanwhile is safe to read.
  std::list<GamepadData> get_gamepads();
};

extern Gamepads gamepads;
