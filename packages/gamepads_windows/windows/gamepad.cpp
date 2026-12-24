#include <algorithm>
#include <ppl.h>
#include <vector>
#include <concrt.h>
#include <winerror.h>

#include "gamepad.h"
#include "utils.h"
#include <GameInput.h>
#include <iomanip>
#include <sstream>
#pragma comment(lib, "GameInput.lib")

Gamepads gamepads;

static IGameInput* g_gameInput = nullptr;
static IGameInputDevice* g_gamepad = nullptr;

std::string get_button_name(uint32_t button) {
  switch (button) {
    case GameInputGamepadMenu:
      return "menu";
    case GameInputGamepadView:
      return "view";
    case GameInputGamepadA:
      return "a";
    case GameInputGamepadB:
      return "b";
    case GameInputGamepadX:
      return "x";
    case GameInputGamepadY:
      return "y";
    case GameInputGamepadDPadUp:
      return "dpadUp";
    case GameInputGamepadDPadDown:
      return "dpadDown";
    case GameInputGamepadDPadLeft:
      return "dpadLeft";
    case GameInputGamepadDPadRight:
      return "dpadRight";
    case GameInputGamepadLeftShoulder:
      return "leftShoulder";
    case GameInputGamepadRightShoulder:
      return "rightShoulder";
    case GameInputGamepadLeftThumbstick:
      return "leftThumbstick";
    case GameInputGamepadRightThumbstick:
      return "rightThumbstick";
  }
  return "button-" + std::to_string(button);
}

std::string AppLocalDeviceIdToString(const APP_LOCAL_DEVICE_ID& id) {
  std::ostringstream oss;
  oss << std::hex << std::setfill('0');
  for (size_t i = 0; i < APP_LOCAL_DEVICE_ID_SIZE; ++i) {
    oss << std::setw(2) << static_cast<int>(id.value[i]);
  }
  return oss.str();
}

std::list<Event> diff_states(const GameInputGamepadState& old,
                             const GameInputGamepadState& current) {
  std::time_t now = std::time(nullptr);
  int time = static_cast<int>(now);

  std::list<Event> events;
  if (old.leftThumbstickX != current.leftThumbstickX) {
    events.push_back(
        {time, "analog", "leftThumbstickX", current.leftThumbstickX});
  }
  if (old.leftThumbstickY != current.leftThumbstickY) {
    events.push_back(
        {time, "analog", "leftThumbstickY", current.leftThumbstickY});
  }
  if (old.rightThumbstickX != current.rightThumbstickX) {
    events.push_back(
        {time, "analog", "rightThumbstickX", current.rightThumbstickX});
  }
  if (old.rightThumbstickY != current.rightThumbstickY) {
    events.push_back(
        {time, "analog", "rightThumbstickY", current.rightThumbstickY});
  }
  if (old.leftTrigger != current.leftTrigger) {
    events.push_back({time, "analog", "leftTrigger", current.leftTrigger});
  }
  if (old.rightTrigger != current.rightTrigger) {
    events.push_back({time, "analog", "rightTrigger", current.rightTrigger});
  }
  if (old.buttons != current.buttons) {
    // While GameInputDeviceInfo.controllerButtonCount often gives 14,
    // if you install GameInput v3 redistributable, the reported
    // button count drops to zero. Button input is still reported.
    for (uint32_t i = 0; i < 14; ++i) {
      bool was_pressed = old.buttons & (1 << i);
      bool is_pressed = current.buttons & (1 << i);
      if (was_pressed != is_pressed) {
        double value = is_pressed ? 1.0 : 0.0;
        auto key = get_button_name(1 << i);
        events.push_back({time, "button", key, value});
      }
    }
  }
  return events;
}

bool are_states_different(const GameInputGamepadState& a,
                          const GameInputGamepadState& b) {
  return a.leftThumbstickX != b.leftThumbstickX ||
         a.leftThumbstickY != b.leftThumbstickY ||
         a.leftTrigger != b.leftTrigger ||
         a.rightThumbstickX != b.rightThumbstickX ||
         a.rightThumbstickY != b.rightThumbstickY ||
         a.rightTrigger != b.rightTrigger || a.buttons != b.buttons;
}

static GameInputGamepadState to_game_input_state(
    const steam_controller::State& state) {
  static constexpr struct {
    steam_controller::Button from;
    GameInputGamepadButtons to;
  } kButtons[] = {
      {steam_controller::kMenu, GameInputGamepadMenu},
      {steam_controller::kView, GameInputGamepadView},
      {steam_controller::kA, GameInputGamepadA},
      {steam_controller::kB, GameInputGamepadB},
      {steam_controller::kX, GameInputGamepadX},
      {steam_controller::kY, GameInputGamepadY},
      {steam_controller::kDPadUp, GameInputGamepadDPadUp},
      {steam_controller::kDPadDown, GameInputGamepadDPadDown},
      {steam_controller::kDPadLeft, GameInputGamepadDPadLeft},
      {steam_controller::kDPadRight, GameInputGamepadDPadRight},
      {steam_controller::kLeftShoulder, GameInputGamepadLeftShoulder},
      {steam_controller::kRightShoulder, GameInputGamepadRightShoulder},
      {steam_controller::kLeftThumbstick, GameInputGamepadLeftThumbstick},
      {steam_controller::kRightThumbstick, GameInputGamepadRightThumbstick},
  };
  uint32_t buttons = 0;
  for (const auto& button : kButtons) {
    if (state.buttons & button.from) buttons |= button.to;
  }

  GameInputGamepadState result = {};
  result.buttons = static_cast<GameInputGamepadButtons>(buttons);
  result.leftTrigger = state.left_trigger;
  result.rightTrigger = state.right_trigger;
  result.leftThumbstickX = state.left_x;
  result.leftThumbstickY = state.left_y;
  result.rightThumbstickX = state.right_x;
  result.rightThumbstickY = state.right_y;
  return result;
}

void Gamepads::start_steam_controller_reader() {
  if (SteamControllerReader::launched_by_steam()) return;

  SteamControllerReader::Callbacks callbacks;
  callbacks.connected = [this](const std::string& id, int product_id) {
    auto gp = new GamepadData();
    gp->id = id;
    gp->name = "Steam Controller";
    gp->num_buttons = 14;
    gp->stop_thread = false;
    gp->alive = true;
    gp->vendor_id = steam_controller::kValveVendorId;
    gp->product_id = product_id;
    steam_controllers[id] = {gp, {}};
    std::cout << "Steam Controller connected: " << id << std::endl;
    std::lock_guard<std::mutex> lock(gamepads_mutex);
    gamepads.push_back(gp);
  };
  callbacks.state = [this](const std::string& id,
                           const steam_controller::State& state) {
    on_steam_controller_state(id, to_game_input_state(state));
  };
  callbacks.disconnected = [this](const std::string& id) {
    // Let go of whatever was held, or it would repeat forever.
    on_steam_controller_state(id, {});
    auto it = steam_controllers.find(id);
    if (it == steam_controllers.end()) return;
    std::cout << "Steam Controller disconnected: " << id << std::endl;
    {
      std::lock_guard<std::mutex> lock(gamepads_mutex);
      gamepads.remove(it->second.gamepad);
    }
    delete it->second.gamepad;
    steam_controllers.erase(it);
  };
  steam_controller_reader.start(std::move(callbacks));
}

void Gamepads::on_steam_controller_state(const std::string& id,
                                         const GameInputGamepadState& state) {
  auto it = steam_controllers.find(id);
  if (it == steam_controllers.end()) return;
  for (const auto& event : diff_states(it->second.state, state)) {
    if (event_emitter.has_value()) {
      (*event_emitter)(it->second.gamepad, event);
    }
  }
  it->second.state = state;
}

void Gamepads::init() {
  start_steam_controller_reader();

  GameInputCreate(&g_gameInput);

  if (g_gameInput != nullptr) {
    // Register listener for gamepad events
    if (g_gameInput != nullptr) {
      HRESULT hr = g_gameInput->RegisterDeviceCallback(
          nullptr,  // All devices
          GameInputKindGamepad, GameInputDeviceConnected,
          GameInputAsyncEnumeration, static_cast<void*>(this),
          [](_In_ GameInputCallbackToken callbackToken, _In_ void* context,
             _In_ IGameInputDevice* device, _In_ uint64_t timestamp,
             _In_ GameInputDeviceStatus currentStatus,
             _In_ GameInputDeviceStatus previousStatus) {
            auto* self = static_cast<Gamepads*>(context);
            if (currentStatus & GameInputDeviceConnected) {
              self->on_gamepad_connected(device);
            } else {
              self->on_gamepad_disconnected(device);
            }
          },
          &this->deviceCallbackToken);
      this->deviceCallbackRegistered = SUCCEEDED(hr);
    }
  }
}

void Gamepads::stop() {
  // First: it removes its own controllers from the list cleaned up below.
  this->steam_controller_reader.stop();

  if (g_gamepad) {
    g_gamepad->Release();
    g_gamepad = nullptr;
  }
  if (g_gameInput) {
    // The token used to be a null pointer GameInput never wrote through, so
    // this dereferenced null whenever the plugin was destroyed.
    if (this->deviceCallbackRegistered) {
      g_gameInput->UnregisterCallback(this->deviceCallbackToken, 5000);
      this->deviceCallbackRegistered = false;
    }
    IGameInput* game_input = g_gameInput;
    // Reader threads poll this pointer and stop once it is null.
    g_gameInput = nullptr;
    game_input->Release();
  }

  // Stop/cleanup threads
  std::lock_guard<std::mutex> lock(this->gamepads_mutex);
  for (auto gp : this->gamepads) {
    if (!gp->stop_thread) {
      if (gp->alive) {
        gp->stop_thread = true;
      } else {
        // Cleanup data of threads that exited due to error state.
        delete gp;
      }
    }
  }
  this->gamepads.clear();
}

std::list<GamepadData> Gamepads::get_gamepads() {
  std::lock_guard<std::mutex> lock(this->gamepads_mutex);
  std::list<GamepadData> copies;
  for (auto gp : this->gamepads) copies.push_back(*gp);
  return copies;
}

void Gamepads::on_gamepad_connected(IGameInputDevice* device) {
  auto info = device->GetDeviceInfo();
  if (info == nullptr) {
    std::cerr << "Gamepad connected but failed to read info" << std::endl;
    return;
  }
  // Some GameInput versions list the 2026 Steam Controller, whose input comes
  // from its own reader.
  if (!SteamControllerReader::launched_by_steam() &&
      steam_controller::IsSteamController2026(info->vendorId,
                                              info->productId)) {
    return;
  }
  auto gp = new GamepadData();
  gp->id = AppLocalDeviceIdToString(info->deviceId);
  gp->name = info->displayName != nullptr && info->displayName->data != nullptr
                 ? info->displayName->data
                 : "";
  gp->num_buttons = info->controllerButtonCount;
  gp->stop_thread = false;
  gp->alive = true;
  gp->vendor_id = static_cast<int>(info->vendorId);
  gp->product_id = static_cast<int>(info->productId);
  {
    std::lock_guard<std::mutex> lock(this->gamepads_mutex);
    this->gamepads.push_back(gp);
  }

  std::cout << "Gamepad connected: " << gp->id << " : " << gp->name
            << std::endl;

  std::thread read_thread(
      [this, gp, device]() { this->read_gamepad(gp, device); });
  read_thread.detach();
}

void Gamepads::on_gamepad_disconnected(IGameInputDevice* device) {
  auto info = device->GetDeviceInfo();
  if (info == nullptr) {
    std::cerr << "Gamepad disconnected but failed to read info" << std::endl;
    return;
  }
  std::string removeId = AppLocalDeviceIdToString(info->deviceId);
  std::cout << "Gamepad disconnected: " << removeId << std::endl;
  GamepadData* removeGp = nullptr;
  std::lock_guard<std::mutex> lock(this->gamepads_mutex);
  for (auto gp : this->gamepads) {
    if (gp->id == removeId) {
      gp->stop_thread = true;
      removeGp = gp;
      break;
    }
  }
  // Remove the gamepad from list. The thread will free up memory.
  if (removeGp != nullptr) {
    this->gamepads.remove(removeGp);
  }
}

void Gamepads::read_gamepad(GamepadData* gamepad, IGameInputDevice* device) {
  GameInputGamepadState previous_state = {
      GameInputGamepadNone, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0};
  while (!gamepad->stop_thread && g_gameInput != nullptr) {
    IGameInputReading* reading;
    GameInputGamepadState state;
    g_gameInput->GetCurrentReading(GameInputKindGamepad, device, &reading);
    if (reading != nullptr) {
      if (reading->GetGamepadState(&state)) {
        if (are_states_different(previous_state, state)) {
          auto events = diff_states(previous_state, state);
          for (auto event : events) {
            if (event_emitter.has_value()) {
              (*event_emitter)(gamepad, event);
            }
          }
        }
        previous_state = state;
        reading->Release();
      }
    }

    Sleep(8);
  }

  if (gamepad->stop_thread) {
    std::cout << "Gamepad thread exit (via signal) " << gamepad->id
              << std::endl;
    delete gamepad;
  } else {
    std::cout << "Gamepad thread exit (due to error state) " << gamepad->id
              << std::endl;
    gamepad->alive = false;
  }
}
