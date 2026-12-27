#include "offline_policy.h"

namespace offline {

namespace {

wchar_t Fold(wchar_t c) {
  return c >= L'A' && c <= L'Z' ? static_cast<wchar_t>(c - L'A' + L'a') : c;
}

// Ignores the case of ASCII letters only. Other letters must match exactly,
// which can refuse a valid spelling but never accepts a wrong one.
bool IsSame(const std::wstring& a, const std::wstring& b) {
  if (a.size() != b.size()) {
    return false;
  }
  for (std::size_t i = 0; i < a.size(); ++i) {
    if (Fold(a[i]) != Fold(b[i])) {
      return false;
    }
  }
  return true;
}

// X:\name, without a trailing backslash.
bool IsDrivePath(const std::wstring& path) {
  return path.size() > 3 && Fold(path[0]) >= L'a' && Fold(path[0]) <= L'z' &&
         path[1] == L':' && path[2] == L'\\' && path.back() != L'\\';
}

bool IsPlainName(const std::wstring& name) {
  // Also covers "." and "..": Win32 drops trailing dots and spaces.
  if (name.empty() || name.back() == L'.' || name.back() == L' ') {
    return false;
  }
  for (const wchar_t c : name) {
    if (c < 0x20 ||
        std::wstring(L"<>:\"/\\|?*").find(c) != std::wstring::npos) {
      return false;
    }
  }
  return true;
}

}  // namespace

std::optional<std::vector<std::wstring>> ParsePath(
    const std::wstring& local_app_data,
    const std::wstring& path) {
  const std::size_t prefix = local_app_data.size();
  if (!IsDrivePath(local_app_data) || path.size() > kMaxPathChars ||
      path.size() <= prefix || path[prefix] != L'\\' ||
      !IsSame(path.substr(0, prefix), local_app_data)) {
    return std::nullopt;
  }
  std::vector<std::wstring> names;
  std::size_t start = prefix + 1;
  while (true) {
    const std::size_t end = path.find(L'\\', start);
    const std::wstring name = path.substr(
        start, end == std::wstring::npos ? std::wstring::npos : end - start);
    if (!IsPlainName(name)) {
      return std::nullopt;
    }
    names.push_back(name);
    if (end == std::wstring::npos) {
      break;
    }
    start = end + 1;
  }
  if (!IsSame(names.front(), kFolderName)) {
    return std::nullopt;
  }
  return names;
}

}  // namespace offline
