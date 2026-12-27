#include "files_policy.h"

namespace files {

namespace {

// CON, NUL, COM1 and the like, with any extension, lead to devices.
bool IsDevice(const std::wstring& name) {
  std::wstring stem = name.substr(0, name.find(L'.'));
  while (!stem.empty() && stem.back() == L' ') {
    stem.pop_back();
  }
  for (wchar_t& c : stem) {
    if (c >= L'a' && c <= L'z') {
      c = static_cast<wchar_t>(c - L'a' + L'A');
    }
  }
  if (stem == L"CON" || stem == L"PRN" || stem == L"AUX" || stem == L"NUL" ||
      stem == L"CONIN$" || stem == L"CONOUT$") {
    return true;
  }
  if (stem.size() != 4 ||
      (stem.compare(0, 3, L"COM") != 0 && stem.compare(0, 3, L"LPT") != 0)) {
    return false;
  }
  const wchar_t digit = stem[3];
  return (digit >= L'0' && digit <= L'9') || digit == L'\u00B9' ||
         digit == L'\u00B2' || digit == L'\u00B3';
}

}  // namespace

bool IsSaveName(const std::wstring& name) {
  if (name.empty() || name.size() > 255 || name.front() == L'.' ||
      name.front() == L' ' || name.back() == L'.' || name.back() == L' ') {
    return false;
  }
  for (const wchar_t c : name) {
    if (c < 0x20 || c == 0x7F ||
        std::wstring(L"<>:\"/\\|?*").find(c) != std::wstring::npos) {
      return false;
    }
  }
  return !IsDevice(name);
}

std::wstring Extension(const std::wstring& name) {
  const std::size_t dot = name.rfind(L'.');
  return dot == std::wstring::npos || dot == 0 ? std::wstring()
                                               : name.substr(dot + 1);
}

}  // namespace files
