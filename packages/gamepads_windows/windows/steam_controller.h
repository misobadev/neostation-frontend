#ifndef GAMEPADS_WINDOWS_STEAM_CONTROLLER_H_
#define GAMEPADS_WINDOWS_STEAM_CONTROLLER_H_

#include <windows.h>

#include <functional>
#include <memory>
#include <string>
#include <thread>
#include <vector>

#include "steam_controller_report.h"

// Reads Valve's 2026 Steam Controller straight from its HID interface.
//
// Windows has no gamepad driver for it. Without Steam it acts as a keyboard
// and mouse; with Steam running, Steam's desktop layout does the same to any
// app Steam did not launch. Neither gives GameInput a gamepad to report.
//
// Its reports can be read alongside Steam. While this app is in front, the
// reader also switches off whichever keyboard and mouse emulation is active,
// and lets it return when the app loses focus or closes.
class SteamControllerReader {
 public:
  // Called on the reader thread, one controller at a time, with an id that is
  // stable for a given connection.
  struct Callbacks {
    std::function<void(const std::string& id, int product_id)> connected;
    std::function<void(const std::string& id)> disconnected;
    std::function<void(const std::string& id,
                       const steam_controller::State& state)>
        state;
  };

  // Defined where Device is complete.
  SteamControllerReader();
  ~SteamControllerReader();

  void start(Callbacks callbacks);
  // Blocks until the reader thread has finished.
  void stop();

  // Whether Steam launched this process. Steam then gives it a virtual gamepad
  // that GameInput reports, and reading the controller too would double every
  // press.
  static bool launched_by_steam();

 private:
  struct Device;

  void run();
  void scan();
  bool read(Device* device);
  void set_connected(Device* device, bool connected);
  void turn_keyboard_mode_off(Device* device);
  void update_focus();
  void hold_steam_layout(bool hold);

  Callbacks callbacks_;
  std::thread thread_;
  HANDLE stop_event_ = nullptr;
  std::vector<std::unique_ptr<Device>> devices_;
  bool focused_ = false;
  bool holding_steam_layout_ = false;
  ULONGLONG last_keyboard_mode_off_ = 0;
};

#endif  // GAMEPADS_WINDOWS_STEAM_CONTROLLER_H_
