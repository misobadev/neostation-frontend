#include "steam_controller.h"

#include <objbase.h>

extern "C" {
#include <hidsdi.h>
}
#include <setupapi.h>
#include <shellapi.h>

#include <algorithm>
#include <cwctype>
#include <iostream>

#include "utils.h"

#pragma comment(lib, "hid.lib")
#pragma comment(lib, "setupapi.lib")
#pragma comment(lib, "shell32.lib")
#pragma comment(lib, "advapi32.lib")

namespace {

constexpr ULONGLONG kScanIntervalMs = 2000;
constexpr ULONGLONG kFocusIntervalMs = 100;
// The controller turns its keyboard mode back on by itself, so SDL repeats the
// request this often.
constexpr ULONGLONG kKeyboardModeIntervalMs = 3000;

// While this app is in front, Steam is asked to use the layout of this app id
// instead of the desktop one. 480 is Spacewar, Valve's public test app, which
// every Steam account can use. App id 0 returns Steam to choosing by itself.
constexpr wchar_t kHoldSteamLayout[] = L"steam://forceinputappid/480";
constexpr wchar_t kReleaseSteamLayout[] = L"steam://forceinputappid/0";

bool is_app_in_front() {
  DWORD process_id = 0;
  GetWindowThreadProcessId(GetForegroundWindow(), &process_id);
  return process_id == GetCurrentProcessId();
}

// Opening a steam:// link starts Steam when it is closed, so this is checked
// before every one.
bool is_steam_running() {
  DWORD process_id = 0;
  DWORD size = sizeof(process_id);
  if (RegGetValueW(HKEY_CURRENT_USER, L"Software\\Valve\\Steam\\ActiveProcess",
                   L"pid", RRF_RT_REG_DWORD, nullptr, &process_id,
                   &size) != ERROR_SUCCESS ||
      process_id == 0) {
    return false;
  }
  // Steam leaves the pid behind when it crashes, and Windows reuses pids.
  HANDLE process =
      OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, process_id);
  if (process == nullptr)
    return false;
  wchar_t path[MAX_PATH];
  DWORD length = MAX_PATH;
  DWORD exit_code = 0;
  std::wstring name;
  if (GetExitCodeProcess(process, &exit_code) && exit_code == STILL_ACTIVE &&
      QueryFullProcessImageNameW(process, 0, path, &length)) {
    name.assign(path, length);
  }
  CloseHandle(process);
  std::transform(name.begin(), name.end(), name.begin(), std::towlower);
  const std::wstring suffix = L"\\steam.exe";
  return name.size() >= suffix.size() &&
         name.compare(name.size() - suffix.size(), suffix.size(), suffix) == 0;
}

}  // namespace

struct SteamControllerReader::Device {
  std::wstring path;
  std::string id;
  int product_id = 0;
  HANDLE handle = INVALID_HANDLE_VALUE;
  OVERLAPPED overlapped = {};
  std::vector<uint8_t> input;
  std::vector<uint8_t> feature;
  bool connected = false;

  ~Device() {
    if (handle != INVALID_HANDLE_VALUE) {
      // The pending read writes into |input| and |overlapped|: wait for it to
      // be cancelled before they go away.
      DWORD ignored = 0;
      if (CancelIoEx(handle, &overlapped) ||
          GetLastError() != ERROR_NOT_FOUND) {
        GetOverlappedResult(handle, &overlapped, &ignored, TRUE);
      }
      CloseHandle(handle);
    }
    if (overlapped.hEvent != nullptr)
      CloseHandle(overlapped.hEvent);
  }
};

SteamControllerReader::SteamControllerReader() = default;

SteamControllerReader::~SteamControllerReader() {
  stop();
}

bool SteamControllerReader::launched_by_steam() {
  return GetEnvironmentVariableW(L"SteamGameId", nullptr, 0) > 0;
}

void SteamControllerReader::start(Callbacks callbacks) {
  if (thread_.joinable())
    return;
  callbacks_ = std::move(callbacks);
  stop_event_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
  if (stop_event_ == nullptr)
    return;
  thread_ = std::thread([this]() { run(); });
}

void SteamControllerReader::stop() {
  if (!thread_.joinable())
    return;
  SetEvent(stop_event_);
  thread_.join();
  CloseHandle(stop_event_);
  stop_event_ = nullptr;
}

void SteamControllerReader::run() {
  // ShellExecuteW may hand the link to a COM shell extension.
  const HRESULT com = CoInitializeEx(
      nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);

  ULONGLONG last_scan = 0;
  ULONGLONG last_focus_check = 0;
  while (true) {
    const ULONGLONG now = GetTickCount64();
    if (last_scan == 0 || now - last_scan >= kScanIntervalMs) {
      last_scan = now;
      scan();
    }
    if (now - last_focus_check >= kFocusIntervalMs) {
      last_focus_check = now;
      update_focus();
    }

    std::vector<HANDLE> events = {stop_event_};
    for (const auto& device : devices_) {
      events.push_back(device->overlapped.hEvent);
    }
    const DWORD result =
        WaitForMultipleObjects(static_cast<DWORD>(events.size()), events.data(),
                               FALSE, static_cast<DWORD>(kFocusIntervalMs));
    if (result == WAIT_OBJECT_0 || result == WAIT_FAILED)
      break;
    if (result == WAIT_TIMEOUT)
      continue;

    // Every device, not just the first signalled one, so a busy controller
    // cannot starve another.
    for (auto it = devices_.begin(); it != devices_.end();) {
      if (read(it->get())) {
        ++it;
      } else {
        set_connected(it->get(), false);
        it = devices_.erase(it);
      }
    }
  }

  hold_steam_layout(false);
  for (const auto& device : devices_)
    set_connected(device.get(), false);
  devices_.clear();
  if (SUCCEEDED(com))
    CoUninitialize();
}

// Opens every Steam Controller interface that is not open yet. A receiver has
// one per controller it can pair with, so an open interface does not mean a
// controller is there: its first state report does.
void SteamControllerReader::scan() {
  GUID hid_guid;
  HidD_GetHidGuid(&hid_guid);
  HDEVINFO info = SetupDiGetClassDevsW(&hid_guid, nullptr, nullptr,
                                       DIGCF_PRESENT | DIGCF_DEVICEINTERFACE);
  if (info == INVALID_HANDLE_VALUE)
    return;

  SP_DEVICE_INTERFACE_DATA interface_data = {};
  interface_data.cbSize = sizeof(interface_data);
  for (DWORD i = 0; SetupDiEnumDeviceInterfaces(info, nullptr, &hid_guid, i,
                                                &interface_data);
       ++i) {
    // One wait covers the stop event and every device.
    if (devices_.size() >= MAXIMUM_WAIT_OBJECTS - 1)
      break;

    DWORD size = 0;
    SetupDiGetDeviceInterfaceDetailW(info, &interface_data, nullptr, 0, &size,
                                     nullptr);
    if (size == 0)
      continue;
    std::vector<uint8_t> buffer(size);
    auto* detail =
        reinterpret_cast<SP_DEVICE_INTERFACE_DETAIL_DATA_W*>(buffer.data());
    detail->cbSize = sizeof(SP_DEVICE_INTERFACE_DETAIL_DATA_W);
    if (!SetupDiGetDeviceInterfaceDetailW(info, &interface_data, detail, size,
                                          nullptr, nullptr)) {
      continue;
    }
    const std::wstring path = detail->DevicePath;
    if (std::any_of(devices_.begin(), devices_.end(),
                    [&path](const auto& d) { return d->path == path; })) {
      continue;
    }

    // No access rights are needed to read the ids, so other devices are never
    // opened for real.
    HANDLE probe =
        CreateFileW(path.c_str(), 0, FILE_SHARE_READ | FILE_SHARE_WRITE,
                    nullptr, OPEN_EXISTING, 0, nullptr);
    if (probe == INVALID_HANDLE_VALUE)
      continue;
    HIDD_ATTRIBUTES attributes = {};
    attributes.Size = sizeof(attributes);
    HIDP_CAPS caps = {};
    PHIDP_PREPARSED_DATA preparsed = nullptr;
    bool matches = HidD_GetAttributes(probe, &attributes) &&
                   steam_controller::IsSteamController2026(
                       attributes.VendorID, attributes.ProductID);
    if (matches) {
      matches = HidD_GetPreparsedData(probe, &preparsed) != 0;
      if (matches) {
        // The vendor-defined interface. The others are the keyboard and mouse.
        matches = HidP_GetCaps(preparsed, &caps) == HIDP_STATUS_SUCCESS &&
                  caps.UsagePage >= 0xFF00 && caps.InputReportByteLength > 0;
        HidD_FreePreparsedData(preparsed);
      }
    }
    CloseHandle(probe);
    if (!matches)
      continue;

    auto device = std::make_unique<Device>();
    device->path = path;
    device->id = to_string(path);
    device->product_id = attributes.ProductID;
    device->input.resize(caps.InputReportByteLength);
    device->feature.resize(caps.FeatureReportByteLength);
    device->handle = CreateFileW(path.c_str(), GENERIC_READ | GENERIC_WRITE,
                                 FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr,
                                 OPEN_EXISTING, FILE_FLAG_OVERLAPPED, nullptr);
    if (device->handle == INVALID_HANDLE_VALUE)
      continue;
    device->overlapped.hEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (device->overlapped.hEvent == nullptr)
      continue;
    if (!ReadFile(device->handle, device->input.data(),
                  static_cast<DWORD>(device->input.size()), nullptr,
                  &device->overlapped) &&
        GetLastError() != ERROR_IO_PENDING) {
      continue;
    }
    devices_.push_back(std::move(device));
    // Reach the new controller now rather than at the next repeat.
    last_keyboard_mode_off_ = 0;
  }
  SetupDiDestroyDeviceInfoList(info);
}

// Handles a finished read, if there is one, and starts the next. Returns false
// once the device is gone.
bool SteamControllerReader::read(Device* device) {
  DWORD size = 0;
  if (!GetOverlappedResult(device->handle, &device->overlapped, &size, FALSE)) {
    return GetLastError() == ERROR_IO_INCOMPLETE;
  }

  steam_controller::State state;
  switch (steam_controller::ParseReport(device->input.data(), size, &state)) {
    case steam_controller::ReportKind::kState:
      set_connected(device, true);
      callbacks_.state(device->id, state);
      break;
    case steam_controller::ReportKind::kDisconnected:
      set_connected(device, false);
      break;
    case steam_controller::ReportKind::kOther:
      break;
  }

  ResetEvent(device->overlapped.hEvent);
  return ReadFile(device->handle, device->input.data(),
                  static_cast<DWORD>(device->input.size()), nullptr,
                  &device->overlapped) ||
         GetLastError() == ERROR_IO_PENDING;
}

void SteamControllerReader::set_connected(Device* device, bool connected) {
  if (device->connected == connected)
    return;
  device->connected = connected;
  if (connected) {
    callbacks_.connected(device->id, device->product_id);
  } else {
    callbacks_.disconnected(device->id);
  }
}

void SteamControllerReader::turn_keyboard_mode_off(Device* device) {
  if (steam_controller::BuildKeyboardModeOffReport(device->feature.data(),
                                                   device->feature.size())) {
    // Fails on a receiver slot with no controller, which is fine.
    HidD_SetFeature(device->handle, device->feature.data(),
                    static_cast<ULONG>(device->feature.size()));
  }
}

void SteamControllerReader::update_focus() {
  const bool was_focused = focused_;
  focused_ = is_app_in_front();

  const bool any_connected =
      std::any_of(devices_.begin(), devices_.end(),
                  [](const auto& d) { return d->connected; });
  hold_steam_layout(focused_ && any_connected);

  if (focused_) {
    const ULONGLONG now = GetTickCount64();
    if (!was_focused || last_keyboard_mode_off_ == 0 ||
        now - last_keyboard_mode_off_ >= kKeyboardModeIntervalMs) {
      last_keyboard_mode_off_ = now;
      for (const auto& device : devices_) {
        turn_keyboard_mode_off(device.get());
      }
    }
  }
}

void SteamControllerReader::hold_steam_layout(bool hold) {
  if (hold == holding_steam_layout_)
    return;
  if (!is_steam_running()) {
    // Nothing to hold. Steam forgets a held layout when it closes, and one
    // that starts later is caught by the next check.
    holding_steam_layout_ = false;
    return;
  }
  holding_steam_layout_ = hold;
  ShellExecuteW(nullptr, L"open", hold ? kHoldSteamLayout : kReleaseSteamLayout,
                nullptr, nullptr, SW_SHOWNOACTIVATE);
}
