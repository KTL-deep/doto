#include "doto_toast.h"

#include <shellapi.h>

#include <algorithm>
#include <cstddef>
#include <string>

namespace {
constexpr UINT kDotoReminderIconId = 0x444F544F;
constexpr size_t kMaxTitleBytes = 16384;

NOTIFYICONDATAW IconData(HWND owner) noexcept {
  NOTIFYICONDATAW data{};
  data.cbSize = static_cast<DWORD>(sizeof(data));
  data.hWnd = owner;
  data.uID = kDotoReminderIconId;
  return data;
}

bool DecodeTitle(const std::string& utf8, std::wstring* output) {
  if (utf8.empty() || utf8.size() > kMaxTitleBytes ||
      utf8.find('\0') != std::string::npos) {
    return false;
  }
  const int length = static_cast<int>(utf8.size());
  const int count = MultiByteToWideChar(
      CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(), length, nullptr, 0);
  if (count <= 0) return false;
  output->resize(static_cast<size_t>(count));
  return MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(),
                             length, output->data(), count) == count;
}

template <size_t N>
void CopyText(wchar_t (&destination)[N], const std::wstring& text) noexcept {
  static_assert(N >= 2, "Notification buffer is too small");
  const bool truncated = text.size() >= N;
  size_t count = (std::min)(text.size(), truncated ? N - 2 : N - 1);
  if (count > 0 && text[count - 1] >= 0xD800 &&
      text[count - 1] <= 0xDBFF) {
    --count;
  }
  std::copy_n(text.data(), count, destination);
  if (truncated) destination[count++] = L'\u2026';
  destination[count] = L'\0';
}
}  // namespace

DotoToast::~DotoToast() { Reset(); }

void DotoToast::Reset() noexcept {
  if (added_ && owner_ != nullptr) {
    auto data = IconData(owner_);
    Shell_NotifyIconW(NIM_DELETE, &data);
  }
  added_ = false;
  owner_ = nullptr;
}

DotoToast::Status DotoToast::Show(HWND owner, const std::string& title) {
  if (owner == nullptr || !IsWindow(owner)) return Status::kInvalidWindow;
  std::wstring message;
  if (!DecodeTitle(title, &message)) return Status::kInvalidTitle;
  if (owner_ != owner) Reset();

  auto data = IconData(owner);
  if (!added_) {
    data.uFlags = NIF_ICON | NIF_TIP;
    data.hIcon = reinterpret_cast<HICON>(
        GetClassLongPtrW(owner, GCLP_HICONSM));
    if (data.hIcon == nullptr) {
      data.hIcon = reinterpret_cast<HICON>(
          GetClassLongPtrW(owner, GCLP_HICON));
    }
    if (data.hIcon == nullptr) {
      data.hIcon = LoadIconW(nullptr, MAKEINTRESOURCEW(32512));
    }
    if (data.hIcon == nullptr) return Status::kIconUnavailable;
    CopyText(data.szTip, L"DoTo");
    if (!Shell_NotifyIconW(NIM_ADD, &data)) return Status::kAddFailed;
    owner_ = owner;
    added_ = true;
  }

  data = IconData(owner);
  data.uFlags = NIF_INFO;
  data.dwInfoFlags = NIIF_INFO | NIIF_RESPECT_QUIET_TIME;
  CopyText(data.szInfoTitle, L"DoTo");
  CopyText(data.szInfo, message);
  if (!Shell_NotifyIconW(NIM_MODIFY, &data)) {
    // Explorer may have restarted. Recreate the icon on the next request,
    // without resubmitting this balloon.
    Reset();
    return Status::kModifyFailed;
  }
  // Acceptance does not guarantee visibility under Windows notification policy.
  return Status::kAccepted;
}
