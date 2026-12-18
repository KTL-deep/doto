#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>

#include <memory>
#include <string>

#include "doto_toast.h"
#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();
  bool HandleCaptureMessage(MSG* message);

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> backup_channel_;
  bool backup_busy_ = false;

  DotoToast reminder_toast_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      reminders_channel_;

  HWND quick_dialog_ = nullptr;
  void OpenCapture();
  static INT_PTR CALLBACK QuickProc(HWND, UINT, WPARAM, LPARAM);
  void ResetCapture();
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> capture_channel_;
  HWND capture_window_ = nullptr;
  int hotkey_id_ = 0;
  std::string shortcut_ = "off";
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
