#include "flutter_window.h"

#include <flutter/standard_method_codec.h>

#include <cstdint>
#include <algorithm>
#include <array>
#include <filesystem>
#include <shobjidl.h>
#include <wrl/client.h>
#include <optional>
#include <variant>

#include "flutter/generated_plugin_registrant.h"

namespace {
using BackupValue = flutter::EncodableValue;
using BackupResult = flutter::MethodResult<BackupValue>;
using Microsoft::WRL::ComPtr;
namespace fs = std::filesystem;
constexpr size_t kBackupLimit = 8u * 1024u * 1024u;

struct BackupHandle {
  HANDLE handle = INVALID_HANDLE_VALUE;
  BackupHandle() = default;
  BackupHandle(const BackupHandle&) = delete;
  BackupHandle& operator=(const BackupHandle&) = delete;
  ~BackupHandle() { Close(); }
  bool Close() {
    if (handle == INVALID_HANDLE_VALUE) return true;
    const HANDLE current = handle;
    handle = INVALID_HANDLE_VALUE;
    return CloseHandle(current) != FALSE;
  }
};

bool ValidBackupUtf8(const std::string& text) {
  return text.empty() ||
         MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text.data(),
                             static_cast<int>(text.size()), nullptr, 0) > 0;
}

HRESULT ChooseBackup(HWND owner, bool saving, bool csv, fs::path& path) {
  ComPtr<IFileDialog> dialog;
  if (saving) {
    ComPtr<IFileSaveDialog> save;
    HRESULT hr = CoCreateInstance(CLSID_FileSaveDialog, nullptr,
                                  CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&save));
    if (FAILED(hr)) return hr;
    dialog = save;
  } else {
    ComPtr<IFileOpenDialog> open;
    HRESULT hr = CoCreateInstance(CLSID_FileOpenDialog, nullptr,
                                  CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&open));
    if (FAILED(hr)) return hr;
    dialog = open;
  }
  const COMDLG_FILTERSPEC json_filter[] = {{L"JSON backup (*.json)", L"*.json"}};
  const COMDLG_FILTERSPEC csv_filter[] = {{L"TickTick CSV (*.csv)", L"*.csv"}};
  const COMDLG_FILTERSPEC* filter = csv ? csv_filter : json_filter;
  FILEOPENDIALOGOPTIONS options = 0;
  HRESULT hr = dialog->GetOptions(&options);
  if (FAILED(hr)) return hr;
  options |= FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST | FOS_NOCHANGEDIR |
             FOS_DONTADDTORECENT | FOS_NODEREFERENCELINKS;
  options |= saving ? (FOS_OVERWRITEPROMPT | FOS_NOTESTFILECREATE)
                    : FOS_FILEMUSTEXIST;
  if (FAILED(hr = dialog->SetOptions(options))) return hr;
  if (FAILED(hr = dialog->SetFileTypes(1, filter))) return hr;
  if (FAILED(hr = dialog->SetDefaultExtension(csv ? L"csv" : L"json"))) return hr;
  if (saving && FAILED(hr = dialog->SetFileName(L"DoTo-backup.json"))) return hr;
  hr = dialog->Show(owner);
  if (FAILED(hr)) return hr;
  ComPtr<IShellItem> item;
  if (FAILED(hr = dialog->GetResult(&item))) return hr;
  PWSTR raw = nullptr;
  hr = item->GetDisplayName(SIGDN_FILESYSPATH, &raw);
  std::unique_ptr<wchar_t, decltype(&CoTaskMemFree)> name(raw, &CoTaskMemFree);
  if (FAILED(hr) || !name) return FAILED(hr) ? hr : E_FAIL;
  path = fs::path(name.get());
  return S_OK;
}

bool IsLocalBackup(const fs::path& path, bool csv) {
  const auto& text = path.native();
  if (text.size() < 4 || text[1] != L':' || text[2] != L'\\' ||
      text.find(L':', 2) != std::wstring::npos ||
      !((text[0] >= L'A' && text[0] <= L'Z') ||
        (text[0] >= L'a' && text[0] <= L'z')) ||
      _wcsicmp(path.extension().c_str(), csv ? L".csv" : L".json") != 0) return false;
  const UINT drive = GetDriveTypeW(path.root_path().c_str());
  if (drive != DRIVE_FIXED && drive != DRIVE_REMOVABLE &&
      drive != DRIVE_RAMDISK) return false;
  fs::path current = path.root_path();
  for (const auto& part : path.relative_path()) {
    if (part == L"." || part == L"..") return false;
    current /= part;
    const DWORD attrs = GetFileAttributesW(current.c_str());
    if (attrs == INVALID_FILE_ATTRIBUTES) {
      return current == path && GetLastError() == ERROR_FILE_NOT_FOUND;
    }
    if ((attrs & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_OFFLINE |
                  FILE_ATTRIBUTE_DEVICE)) != 0) return false;
    if (current == path && (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0) return false;
  }
  return true;
}

const char* ReadBackup(const fs::path& path, std::string& text) {
  BackupHandle file;
  file.handle = CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ,
                            nullptr, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT |
                            FILE_FLAG_SEQUENTIAL_SCAN, nullptr);
  if (file.handle == INVALID_HANDLE_VALUE ||
      GetFileType(file.handle) != FILE_TYPE_DISK) return "io_error";
  BY_HANDLE_FILE_INFORMATION info{};
  if (!GetFileInformationByHandle(file.handle, &info) ||
      (info.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY |
                                FILE_ATTRIBUTE_REPARSE_POINT |
                                FILE_ATTRIBUTE_OFFLINE)) != 0) return "invalid_selection";
  if (info.nFileSizeHigh != 0 || info.nFileSizeLow > kBackupLimit) return "too_large";
  std::array<char, 16384> buffer{};
  for (;;) {
    const size_t remaining = kBackupLimit - text.size();
    const DWORD wanted = static_cast<DWORD>(std::min(buffer.size(), remaining + 1));
    DWORD count = 0;
    if (!ReadFile(file.handle, buffer.data(), wanted, &count, nullptr)) return "io_error";
    if (count == 0) break;
    if (count > remaining) return "too_large";
    text.append(buffer.data(), static_cast<size_t>(count));
  }
  return ValidBackupUtf8(text) ? nullptr : "invalid_utf8";
}

bool WriteBackup(const fs::path& path, const std::string& text) {
  GUID id{};
  wchar_t token[40]{};
  if (FAILED(CoCreateGuid(&id)) || StringFromGUID2(id, token, 40) == 0) return false;
  const fs::path temp = path.parent_path() / (std::wstring(token) + L".tmp");
  BackupHandle file;
  file.handle = CreateFileW(temp.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW,
                            FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file.handle == INVALID_HANDLE_VALUE) return false;
  size_t offset = 0;
  while (offset < text.size()) {
    DWORD written = 0;
    const DWORD wanted = static_cast<DWORD>(text.size() - offset);
    if (!WriteFile(file.handle, text.data() + offset, wanted, &written, nullptr) ||
        written == 0) break;
    offset += static_cast<size_t>(written);
  }
  const bool flushed = offset == text.size() && FlushFileBuffers(file.handle);
  const bool closed = file.Close();
  if (flushed && closed && MoveFileExW(temp.c_str(), path.c_str(),
                                      MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
    return true;
  }
  DeleteFileW(temp.c_str());
  return false;
}

void RunBackup(HWND owner, const flutter::MethodCall<BackupValue>& call,
               BackupResult& result) {
  const bool saving = call.method_name() == "save";
  const bool csv = call.method_name() == "readCsv";
  if (!saving && !csv && call.method_name() != "read") {
    result.NotImplemented();
    return;
  }
  const auto* contents = call.arguments()
      ? std::get_if<std::string>(call.arguments()) : nullptr;
  if (saving) {
    if (!contents) {
      result.Error("invalid_argument", "Expected backup text");
      return;
    }
    if (contents->size() > kBackupLimit) {
      result.Error("too_large", "Backup exceeds 8 MiB");
      return;
    }
    if (!ValidBackupUtf8(*contents)) {
      result.Error("invalid_utf8", "Invalid UTF-8 in backup");
      return;
    }
  }
  fs::path path;
  const HRESULT hr = ChooseBackup(owner, saving, csv, path);
  if (hr == HRESULT_FROM_WIN32(ERROR_CANCELLED)) {
    if (saving) result.Success(BackupValue(false));
    else result.Success();
    return;
  }
  if (FAILED(hr)) {
    result.Error("dialog_error", "Cannot open backup dialog");
    return;
  }
  if (!IsLocalBackup(path, csv)) {
    result.Error("invalid_selection", csv ? "Select a local CSV file"
                                          : "Select a local JSON file");
    return;
  }
  if (saving) {
    if (WriteBackup(path, *contents)) result.Success(BackupValue(true));
    else result.Error("io_error", "Cannot save backup");
    return;
  }
  std::string text;
  const char* error = ReadBackup(path, text);
  if (error) result.Error(error, "Cannot read backup");
  else result.Success(BackupValue(text));
}
}  // namespace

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
  backup_channel_ = std::make_unique<flutter::MethodChannel<Value>>(
      flutter_controller_->engine()->messenger(),
      "com.ktldeep.doto/backup_files",
      &flutter::StandardMethodCodec::GetInstance());
  backup_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<Value>& call,
             std::unique_ptr<flutter::MethodResult<Value>> result) {
        if (backup_busy_) {
          result->Error("busy", "A backup operation is active");
          return;
        }
        backup_busy_ = true;
        try {
          RunBackup(GetHandle(), call, *result);
        } catch (...) {
          result->Error("io_error", "Backup operation failed");
        }
        backup_busy_ = false;
      });
  reminders_channel_ = std::make_unique<flutter::MethodChannel<Value>>(
      flutter_controller_->engine()->messenger(),
      "com.ktldeep.doto/windows_reminders",
      &flutter::StandardMethodCodec::GetInstance());
  reminders_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<Value>& call,
             std::unique_ptr<flutter::MethodResult<Value>> result) {
        if (call.method_name() != "show") {
          result->NotImplemented();
          return;
        }
        const auto* args =
            std::get_if<flutter::EncodableMap>(call.arguments());
        if (args == nullptr) {
          result->Error("invalid_arguments", "Expected a title map.");
          return;
        }
        const auto it = args->find(Value(std::string("title")));
        const auto* title = it == args->end()
                                ? nullptr
                                : std::get_if<std::string>(&it->second);
        if (title == nullptr) {
          result->Error("invalid_title", "Expected a UTF-8 title.");
          return;
        }
        switch (reminder_toast_.Show(GetHandle(), *title)) {
          case DotoToast::Status::kAccepted:
            result->Success(Value(true));
            return;
          case DotoToast::Status::kInvalidTitle:
            result->Error("invalid_title", "Invalid or oversized title.");
            return;
          case DotoToast::Status::kInvalidWindow:
            result->Error("invalid_window", "Runner window unavailable.");
            return;
          case DotoToast::Status::kIconUnavailable:
            result->Error("icon_unavailable", "No notification icon available.");
            return;
          case DotoToast::Status::kAddFailed:
            result->Error("shell_add_failed", "Windows rejected the icon.");
            return;
          case DotoToast::Status::kModifyFailed:
            result->Error("shell_modify_failed", "Windows rejected the balloon.");
            return;
        }
        result->Error("notification_failed", "Unknown notification failure.");
      });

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
  if (reminders_channel_) {
    reminders_channel_->SetMethodCallHandler(nullptr);
    reminders_channel_.reset();
  }
  reminder_toast_.Reset();
  if (backup_channel_) {
    backup_channel_->SetMethodCallHandler(nullptr);
    backup_channel_.reset();
  }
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
