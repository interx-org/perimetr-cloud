#ifndef RUNNER_OFFLINE_POLICY_H_
#define RUNNER_OFFLINE_POLICY_H_

#include <cstddef>
#include <optional>
#include <string>
#include <vector>

// Path rules of the perimetr/offline channel. Free of Win32 so that
// windows/test can check them on their own.
namespace offline {

// Folder directly under %LOCALAPPDATA% that holds the offline files. The Dart
// side must use the same name; this is the only place to change it here.
inline constexpr wchar_t kFolderName[] = L"PerimetrOffline";

// MAX_PATH without the terminator.
inline constexpr std::size_t kMaxPathChars = 259;

// Names below |local_app_data| that lead to |path|, starting with kFolderName.
// Accepts only a plain drive-letter path to that folder or something inside
// it: backslashes, no "." or "..", no trailing backslash.
std::optional<std::vector<std::wstring>> ParsePath(
    const std::wstring& local_app_data,
    const std::wstring& path);

}  // namespace offline

#endif  // RUNNER_OFFLINE_POLICY_H_
