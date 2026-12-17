#ifndef RUNNER_DOTO_TOAST_H_
#define RUNNER_DOTO_TOAST_H_

#include <windows.h>

#include <string>

// A notification-area icon owned exclusively by this runner window.
// No installation, registry entries, background process, or input hooks.
class DotoToast final {
 public:
  enum class Status {
    kAccepted,
    kInvalidTitle,
    kInvalidWindow,
    kIconUnavailable,
    kAddFailed,
    kModifyFailed,
  };

  DotoToast() = default;
  ~DotoToast();
  DotoToast(const DotoToast&) = delete;
  DotoToast& operator=(const DotoToast&) = delete;

  Status Show(HWND owner, const std::string& title);
  void Reset() noexcept;

 private:
  HWND owner_ = nullptr;
  bool added_ = false;
};

#endif  // RUNNER_DOTO_TOAST_H_
