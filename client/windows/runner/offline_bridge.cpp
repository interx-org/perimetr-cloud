#include "offline_bridge.h"

#include <flutter/standard_method_codec.h>
#include <objbase.h>
#include <shellapi.h>
#include <shlobj.h>

#include <string>
#include <utility>
#include <variant>
#include <vector>

#include "offline_policy.h"
#include "utils.h"

namespace {

struct HandleCloser {
  using pointer = HANDLE;
  void operator()(HANDLE handle) const { ::CloseHandle(handle); }
};
using UniqueHandle = std::unique_ptr<void, HandleCloser>;

// Null unless |path| is a folder. While the handle is open, the folder cannot
// be renamed, deleted or replaced. Read access is what makes that hold: an
// attributes-only handle takes no part in sharing checks.
UniqueHandle OpenFolder(const std::wstring& path, DWORD flags) {
  const HANDLE handle = ::CreateFileW(
      path.c_str(), FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES,
      FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_EXISTING,
      FILE_FLAG_BACKUP_SEMANTICS | flags, nullptr);
  if (handle == INVALID_HANDLE_VALUE) {
    return nullptr;
  }
  UniqueHandle folder(handle);
  FILE_ATTRIBUTE_TAG_INFO info{};
  if (!::GetFileInformationByHandleEx(handle, FileAttributeTagInfo, &info,
                                      sizeof(info)) ||
      (info.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) == 0 ||
      (info.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
    return nullptr;
  }
  return folder;
}

// Where the open folder really is. Empty on failure.
std::wstring FinalPath(HANDLE folder) {
  std::wstring path(32768, L'\0');
  const DWORD length = ::GetFinalPathNameByHandleW(
      folder, path.data(), static_cast<DWORD>(path.size()),
      FILE_NAME_NORMALIZED | VOLUME_NAME_DOS);
  path.resize(length < path.size() ? length : 0);
  return path;
}

// From the system rather than from the environment, which a parent process
// controls.
std::wstring LocalAppData() {
  PWSTR text = nullptr;
  std::wstring path;
  if (SUCCEEDED(::SHGetKnownFolderPath(FOLDERID_LocalAppData, KF_FLAG_DEFAULT,
                                       nullptr, &text)) &&
      text != nullptr) {
    path = text;
  }
  ::CoTaskMemFree(text);
  return path;
}

bool Reveal(HWND owner, const std::string& argument) {
  const auto requested = Utf16FromUtf8(argument);
  std::wstring path = LocalAppData();
  if (!requested || path.empty()) {
    return false;
  }
  const auto names = offline::ParsePath(path, *requested);
  if (!names) {
    return false;
  }

  // The profile itself may be redirected by the administrator, so links are
  // followed up to here. Below, every level must be a real folder. The handles
  // stay open until Explorer has been asked, so no level can be swapped.
  std::vector<UniqueHandle> levels;
  levels.push_back(OpenFolder(path, 0));
  if (!levels.back()) {
    return false;
  }
  std::wstring expected = FinalPath(levels.back().get());
  if (expected.empty()) {
    return false;
  }
  for (const std::wstring& name : *names) {
    path += L"\\" + name;
    expected += L"\\" + name;
    levels.push_back(OpenFolder(path, FILE_FLAG_OPEN_REPARSE_POINT));
    if (!levels.back()) {
      return false;
    }
  }
  const std::wstring actual = FinalPath(levels.back().get());
  if (::CompareStringOrdinal(actual.c_str(), static_cast<int>(actual.size()),
                             expected.c_str(),
                             static_cast<int>(expected.size()),
                             TRUE) != CSTR_EQUAL) {
    return false;
  }

  // The folder is passed as a shell item, so no text is ever parsed as a
  // command, an address or arguments.
  PIDLIST_ABSOLUTE item = nullptr;
  SFGAOF attributes = 0;
  if (FAILED(::SHParseDisplayName(path.c_str(), nullptr, &item, SFGAO_FOLDER,
                                  &attributes)) ||
      item == nullptr) {
    return false;
  }
  bool opened = false;
  if ((attributes & SFGAO_FOLDER) != 0) {
    SHELLEXECUTEINFOW info{};
    info.cbSize = sizeof(info);
    info.fMask = SEE_MASK_IDLIST | SEE_MASK_NOASYNC | SEE_MASK_FLAG_NO_UI;
    info.hwnd = owner;
    info.lpVerb = L"open";
    info.lpIDList = item;
    info.nShow = SW_SHOWNORMAL;
    opened = ::ShellExecuteExW(&info) != FALSE;
  }
  ::CoTaskMemFree(item);
  return opened;
}

}  // namespace

OfflineBridge::OfflineBridge(flutter::BinaryMessenger* messenger, HWND owner)
    : channel_(
          std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
              messenger,
              "perimetr/offline",
              &flutter::StandardMethodCodec::GetInstance())) {
  channel_->SetMethodCallHandler(
      [owner](const flutter::MethodCall<flutter::EncodableValue>& call,
              std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                  result) {
        if (call.method_name() != "reveal") {
          result->NotImplemented();
          return;
        }
        const auto* path = call.arguments() == nullptr
                               ? nullptr
                               : std::get_if<std::string>(call.arguments());
        if (path != nullptr && Reveal(owner, *path)) {
          result->Success(flutter::EncodableValue(true));
        } else {
          // "Could not open the folder", in Russian. Never carries the path.
          result->Error("OFFLINE",
                        u8"\u041D\u0435 \u0443\u0434\u0430\u043B\u043E\u0441"
                        u8"\u044C \u043E\u0442\u043A\u0440\u044B\u0442\u044C "
                        u8"\u043F\u0430\u043F\u043A\u0443");
        }
      });
}

OfflineBridge::~OfflineBridge() {
  channel_->SetMethodCallHandler(nullptr);
}
