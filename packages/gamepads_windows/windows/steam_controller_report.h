#ifndef GAMEPADS_WINDOWS_STEAM_CONTROLLER_REPORT_H_
#define GAMEPADS_WINDOWS_STEAM_CONTROLLER_REPORT_H_

// The wire format of Valve's 2026 Steam Controller, kept free of Windows
// headers so it can be compiled and checked on any platform.
//
// Layout and ids follow SDL's driver for the same controller
// (src/joystick/hidapi/SDL_hidapi_steam_triton.c).

#include <cstddef>
#include <cstdint>

namespace steam_controller {

constexpr uint16_t kValveVendorId = 0x28DE;

// USB cable, Bluetooth, and the two wireless receivers.
inline bool IsSteamController2026(uint16_t vendor_id, uint16_t product_id) {
  return vendor_id == kValveVendorId && product_id >= 0x1302 &&
         product_id <= 0x1305;
}

// Bits of the button field, named after the GameInput button each one becomes.
enum Button : uint32_t {
  kA = 0x00000001,
  kB = 0x00000002,
  kX = 0x00000004,
  kY = 0x00000008,
  kRightThumbstick = 0x00000020,
  // SDL reports 0x40 as Start and 0x4000 as Back.
  kMenu = 0x00000040,
  kRightShoulder = 0x00000200,
  kDPadDown = 0x00000400,
  kDPadRight = 0x00000800,
  kDPadLeft = 0x00001000,
  kDPadUp = 0x00002000,
  kView = 0x00004000,
  kLeftThumbstick = 0x00008000,
  kLeftShoulder = 0x00080000,
};

struct State {
  uint32_t buttons = 0;
  // 0 to 1.
  float left_trigger = 0;
  float right_trigger = 0;
  // -1 to 1, up and right positive, as GameInput reports them.
  float left_x = 0;
  float left_y = 0;
  float right_x = 0;
  float right_y = 0;
};

enum class ReportKind { kOther, kState, kDisconnected };

inline int16_t ReadInt16(const uint8_t* p) {
  return static_cast<int16_t>(static_cast<uint16_t>(p[0] | (p[1] << 8)));
}

inline float NormalizeAxis(int16_t raw) {
  return raw <= -32767 ? -1.0f : raw / 32767.0f;
}

// Decodes one input report, whose first byte is the report id. Fills |state|
// only for kState.
inline ReportKind ParseReport(const uint8_t* data, size_t size, State* state) {
  if (size < 2)
    return ReportKind::kOther;
  switch (data[0]) {
    case 0x42:    // USB and receiver
    case 0x45:    // Bluetooth
    case 0x47: {  // Newer firmware; same layout up to the trackpads
      // id(1) sequence(1) buttons(4) triggers(2x2) sticks(4x2)
      if (size < 18)
        return ReportKind::kOther;
      state->buttons = static_cast<uint32_t>(data[2]) |
                       static_cast<uint32_t>(data[3]) << 8 |
                       static_cast<uint32_t>(data[4]) << 16 |
                       static_cast<uint32_t>(data[5]) << 24;
      const float left_trigger = NormalizeAxis(ReadInt16(data + 6));
      const float right_trigger = NormalizeAxis(ReadInt16(data + 8));
      state->left_trigger = left_trigger < 0 ? 0 : left_trigger;
      state->right_trigger = right_trigger < 0 ? 0 : right_trigger;
      state->left_x = NormalizeAxis(ReadInt16(data + 10));
      state->left_y = NormalizeAxis(ReadInt16(data + 12));
      state->right_x = NormalizeAxis(ReadInt16(data + 14));
      state->right_y = NormalizeAxis(ReadInt16(data + 16));
      return ReportKind::kState;
    }
    case 0x46:  // Receiver: the controller connected (2) or went away (1)
    case 0x79:
      return data[1] == 1 ? ReportKind::kDisconnected : ReportKind::kOther;
  }
  return ReportKind::kOther;
}

// Fills a feature report that turns off the controller's built-in keyboard and
// mouse emulation. |size| is the device's feature report length. The controller
// turns it back on by itself once these stop arriving.
inline bool BuildKeyboardModeOffReport(uint8_t* data, size_t size) {
  if (size < 6)
    return false;
  for (size_t i = 0; i < size; ++i)
    data[i] = 0;
  data[0] = 1;     // Report id
  data[1] = 0x87;  // Set settings
  data[2] = 3;     // Bytes that follow: one setting
  data[3] = 9;     // Keyboard and mouse ("lizard") mode
  // The setting's 16-bit value stays 0: off.
  return true;
}

}  // namespace steam_controller

#endif  // GAMEPADS_WINDOWS_STEAM_CONTROLLER_REPORT_H_
