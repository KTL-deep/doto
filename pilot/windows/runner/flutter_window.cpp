#include "flutter_window.h"

#include <flutter/standard_method_codec.h>

#include <cstdint>
#include <optional>
#include <variant>

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() { ResetCapture(); }

void FlutterWindow::ResetCapture() {
  if (capture_channel_) {
    capture_channel_->SetMethodCallHandler(nullptr);
    capture_channel_.reset();
  }
  if (capture_window_ && hotkey_id_ != 0) {
    UnregisterHotKey(capture_window_, hotkey_id_);
  }
  hotkey_id_ = 0;
  capture_window_ = nullptr;
  shortcut_ = "off";
}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  using Value = flutter::EncodableValue;
  capture_window_ = GetHandle();
  capture_channel_ = std::make_unique<flutter::MethodChannel<Value>>(
      flutter_controller_->engine()->messenger(),
      "com.ktldeep.doto/global_capture",
      &flutter::StandardMethodCodec::GetInstance());
  capture_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<Value>& call,
             std::unique_ptr<flutter::MethodResult<Value>> result) {
        if (call.method_name() != "setShortcut") {
          result->NotImplemented();
          return;
        }
        const auto* choice = call.arguments()
            ? std::get_if<std::string>(call.arguments()) : nullptr;
        if (!choice) {
          result->Error("invalid", "Expected a shortcut name");
          return;
        }
        if (*choice == shortcut_) {
          result->Success();
          return;
        }
        UINT modifiers = MOD_CONTROL | MOD_NOREPEAT;
        UINT key = VK_SPACE;
        if (*choice == "ctrlAltSpace") {
          modifiers |= MOD_ALT;
        } else if (*choice == "ctrlShiftSpace") {
          modifiers |= MOD_SHIFT;
        } else if (*choice == "ctrlAltT") {
          modifiers |= MOD_ALT;
          key = 'T';
        } else if (*choice != "off") {
          result->Error("invalid", "Unsupported shortcut");
          return;
        }

        int next_id = 0;
        if (*choice != "off") {
          next_id = hotkey_id_ == 0x441 ? 0x442 : 0x441;
          SetLastError(ERROR_SUCCESS);
          if (!RegisterHotKey(capture_window_, next_id, modifiers, key)) {
            const DWORD error = GetLastError();
            result->Error(error == ERROR_HOTKEY_ALREADY_REGISTERED
                              ? "conflict" : "win32",
                          "RegisterHotKey failed",
                          Value(static_cast<int64_t>(error)));
            return;
          }
        }
        if (hotkey_id_ != 0 && !UnregisterHotKey(capture_window_, hotkey_id_)) {
          const DWORD error = GetLastError();
          if (next_id != 0) UnregisterHotKey(capture_window_, next_id);
          result->Error("win32", "UnregisterHotKey failed",
                        Value(static_cast<int64_t>(error)));
          return;
        }
        hotkey_id_ = next_id;
        shortcut_ = *choice;
        result->Success();
      });

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  ResetCapture();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == WM_HOTKEY && hwnd == capture_window_ && hotkey_id_ != 0 &&
      wparam == static_cast<WPARAM>(hotkey_id_) && capture_channel_) {
    if (IsIconic(hwnd)) ShowWindow(hwnd, SW_RESTORE);
    SetForegroundWindow(hwnd);
    if (capture_channel_ && wparam == static_cast<WPARAM>(hotkey_id_)) {
      capture_channel_->InvokeMethod("activated", nullptr);
    }
    return 0;
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
