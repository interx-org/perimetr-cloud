#include "files_bridge.h"

#include <flutter/standard_method_codec.h>
#include <objbase.h>
#include <shobjidl.h>

#include <algorithm>
#include <cstdint>
#include <string>
#include <utility>
#include <variant>
#include <vector>

#include "files_policy.h"
#include "utils.h"

namespace {

using flutter::EncodableMap;
using flutter::EncodableValue;

enum class Outcome { kDone, kCancelled, kFailed, kTooLarge, kExists };

struct HandleCloser {
  using pointer = HANDLE;
  void operator()(HANDLE handle) const { ::CloseHandle(handle); }
};
using UniqueHandle = std::unique_ptr<void, HandleCloser>;

struct ComReleaser {
  void operator()(IUnknown* object) const { object->Release(); }
};
template <typename T>
using ComPtr = std::unique_ptr<T, ComReleaser>;

// Shows |dialog| and returns the chosen file system path.
Outcome Ask(IFileDialog* dialog, HWND owner, FILEOPENDIALOGOPTIONS add,
            FILEOPENDIALOGOPTIONS remove, const wchar_t* button,
            std::wstring* path) {
  FILEOPENDIALOGOPTIONS options = 0;
  if (FAILED(dialog->GetOptions(&options)) ||
      FAILED(dialog->SetOptions((options | add | FOS_FORCEFILESYSTEM |
                                 FOS_NOCHANGEDIR | FOS_PATHMUSTEXIST) &
                                ~remove)) ||
      FAILED(dialog->SetOkButtonLabel(button))) {
    return Outcome::kFailed;
  }
  const HRESULT shown = dialog->Show(owner);
  if (shown == HRESULT_FROM_WIN32(ERROR_CANCELLED)) {
    return Outcome::kCancelled;
  }
  IShellItem* raw = nullptr;
  if (FAILED(shown) || FAILED(dialog->GetResult(&raw)) || raw == nullptr) {
    return Outcome::kFailed;
  }
  const ComPtr<IShellItem> item(raw);
  PWSTR text = nullptr;
  if (FAILED(item->GetDisplayName(SIGDN_FILESYSPATH, &text)) ||
      text == nullptr) {
    return Outcome::kFailed;
  }
  *path = text;
  ::CoTaskMemFree(text);
  return Outcome::kDone;
}

bool SameState(const BY_HANDLE_FILE_INFORMATION& a,
               const BY_HANDLE_FILE_INFORMATION& b) {
  return a.nFileSizeHigh == b.nFileSizeHigh &&
         a.nFileSizeLow == b.nFileSizeLow &&
         ::CompareFileTime(&a.ftLastWriteTime, &b.ftLastWriteTime) == 0;
}

Outcome Read(const std::wstring& path, std::vector<std::uint8_t>* data) {
  // Sharing everything lets a document that is open in Word be read; a change
  // during the read is detected below.
  const HANDLE handle = ::CreateFileW(
      path.c_str(), GENERIC_READ,
      FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
      OPEN_EXISTING, FILE_FLAG_SEQUENTIAL_SCAN, nullptr);
  if (handle == INVALID_HANDLE_VALUE) {
    return Outcome::kFailed;
  }
  const UniqueHandle file(handle);
  BY_HANDLE_FILE_INFORMATION before{};
  BY_HANDLE_FILE_INFORMATION after{};
  if (::GetFileType(handle) != FILE_TYPE_DISK ||
      !::GetFileInformationByHandle(handle, &before)) {
    return Outcome::kFailed;
  }
  const std::uint64_t size =
      (static_cast<std::uint64_t>(before.nFileSizeHigh) << 32) |
      before.nFileSizeLow;
  if (size > files::kMaxFileBytes) {
    return Outcome::kTooLarge;
  }
  data->resize(static_cast<std::size_t>(size));
  std::size_t done = 0;
  while (done < data->size()) {
    const DWORD part = static_cast<DWORD>(
        std::min<std::size_t>(data->size() - done, 1024 * 1024));
    DWORD read = 0;
    if (!::ReadFile(handle, data->data() + done, part, &read, nullptr) ||
        read == 0) {
      return Outcome::kFailed;
    }
    done += read;
  }
  return ::GetFileInformationByHandle(handle, &after) &&
                 SameState(before, after)
             ? Outcome::kDone
             : Outcome::kFailed;
}

Outcome Write(const std::wstring& path, const std::vector<std::uint8_t>& data) {
  const HANDLE handle =
      ::CreateFileW(path.c_str(), GENERIC_WRITE | DELETE, 0, nullptr,
                    CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (handle == INVALID_HANDLE_VALUE) {
    const DWORD error = ::GetLastError();
    return error == ERROR_FILE_EXISTS || error == ERROR_ALREADY_EXISTS
               ? Outcome::kExists
               : Outcome::kFailed;
  }
  const UniqueHandle file(handle);
  std::size_t done = 0;
  bool good = true;
  while (good && done < data.size()) {
    const DWORD part = static_cast<DWORD>(
        std::min<std::size_t>(data.size() - done, 1024 * 1024));
    DWORD written = 0;
    good = ::WriteFile(handle, data.data() + done, part, &written, nullptr) &&
           written > 0;
    done += written;
  }
  if (good && ::FlushFileBuffers(handle)) {
    return Outcome::kDone;
  }
  // Only the file created above: a half-written document must not remain.
  FILE_DISPOSITION_INFO remove{TRUE};
  ::SetFileInformationByHandle(handle, FileDispositionInfo, &remove,
                               sizeof(remove));
  return Outcome::kFailed;
}

Outcome Pick(HWND owner, EncodableValue* reply) {
  IFileOpenDialog* raw = nullptr;
  if (FAILED(::CoCreateInstance(CLSID_FileOpenDialog, nullptr,
                                CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&raw)))) {
    return Outcome::kFailed;
  }
  const ComPtr<IFileOpenDialog> dialog(raw);
  std::wstring path;
  // "Upload"
  Outcome outcome =
      Ask(raw, owner, FOS_FILEMUSTEXIST, FOS_ALLOWMULTISELECT,
          L"\u0417\u0430\u0433\u0440\u0443\u0437\u0438\u0442\u044C", &path);
  if (outcome != Outcome::kDone) {
    return outcome;
  }
  std::vector<std::uint8_t> data;
  outcome = Read(path, &data);
  if (outcome != Outcome::kDone) {
    return outcome;
  }
  const std::string name =
      Utf8FromUtf16(path.substr(path.find_last_of(L"\\/") + 1).c_str());
  if (name.empty()) {
    return Outcome::kFailed;
  }
  *reply = EncodableValue(EncodableMap{
      {EncodableValue("name"), EncodableValue(name)},
      {EncodableValue("data"), EncodableValue(std::move(data))},
  });
  return Outcome::kDone;
}

Outcome Save(HWND owner, const EncodableValue* arguments,
             EncodableValue* reply) {
  const auto* map =
      arguments == nullptr ? nullptr : std::get_if<EncodableMap>(arguments);
  if (map == nullptr) {
    return Outcome::kFailed;
  }
  const auto name_at = map->find(EncodableValue("name"));
  const auto data_at = map->find(EncodableValue("data"));
  if (name_at == map->end() || data_at == map->end()) {
    return Outcome::kFailed;
  }
  const auto* text = std::get_if<std::string>(&name_at->second);
  const auto* data = std::get_if<std::vector<std::uint8_t>>(&data_at->second);
  if (text == nullptr || data == nullptr) {
    return Outcome::kFailed;
  }
  if (data->size() > files::kMaxFileBytes) {
    return Outcome::kTooLarge;
  }
  const auto name = Utf16FromUtf8(*text);
  if (!name || !files::IsSaveName(*name)) {
    return Outcome::kFailed;
  }
  IFileSaveDialog* raw = nullptr;
  if (FAILED(::CoCreateInstance(CLSID_FileSaveDialog, nullptr,
                                CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&raw)))) {
    return Outcome::kFailed;
  }
  const ComPtr<IFileSaveDialog> dialog(raw);
  const std::wstring extension = files::Extension(*name);
  if (FAILED(raw->SetFileName(name->c_str())) ||
      (!extension.empty() &&
       FAILED(raw->SetDefaultExtension(extension.c_str())))) {
    return Outcome::kFailed;
  }
  std::wstring path;
  // "Save". No overwrite prompt: an existing file is always refused.
  Outcome outcome =
      Ask(raw, owner, 0, FOS_OVERWRITEPROMPT,
          L"\u0421\u043E\u0445\u0440\u0430\u043D\u0438\u0442\u044C", &path);
  if (outcome != Outcome::kDone) {
    return outcome;
  }
  outcome = Write(path, *data);
  if (outcome == Outcome::kDone) {
    *reply = EncodableValue(true);
  }
  return outcome;
}

}  // namespace

FilesBridge::FilesBridge(flutter::BinaryMessenger* messenger, HWND owner)
    : channel_(std::make_unique<flutter::MethodChannel<EncodableValue>>(
          messenger,
          "perimetr/files",
          &flutter::StandardMethodCodec::GetInstance())) {
  channel_->SetMethodCallHandler(
      [this, owner](const flutter::MethodCall<EncodableValue>& call,
                    std::unique_ptr<flutter::MethodResult<EncodableValue>>
                        result) {
        const bool pick = call.method_name() == "pick";
        if (!pick && call.method_name() != "save") {
          result->NotImplemented();
          return;
        }
        if (showing_) {
          result->Error("FILE", "A file dialog is already open");
          return;
        }
        showing_ = true;
        EncodableValue reply;
        const Outcome outcome =
            pick ? Pick(owner, &reply) : Save(owner, call.arguments(), &reply);
        showing_ = false;
        // Fixed texts: neither the path nor the name is ever reported.
        switch (outcome) {
          case Outcome::kDone:
            result->Success(reply);
            break;
          case Outcome::kCancelled:
            result->Success(pick ? EncodableValue() : EncodableValue(false));
            break;
          case Outcome::kTooLarge:
            result->Error("too_large", "The file is too large");
            break;
          case Outcome::kExists:
            result->Error("exists", "The file already exists");
            break;
          case Outcome::kFailed:
            result->Error("FILE", "The file could not be processed");
            break;
        }
      });
}

FilesBridge::~FilesBridge() {
  channel_->SetMethodCallHandler(nullptr);
}
