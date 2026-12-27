#ifndef RUNNER_FILES_POLICY_H_
#define RUNNER_FILES_POLICY_H_

#include <cstdint>
#include <string>

// Rules of the perimetr/files channel. Free of Win32 so that windows/test can
// check them on their own.
namespace files {

// maxFileBytes in lib/core.dart.
inline constexpr std::uint64_t kMaxFileBytes = 128ull * 1024 * 1024;

// A plain file name that may be suggested in the save dialog: no path, no
// alternate stream, no device, not hidden.
bool IsSaveName(const std::wstring& name);

// ".ext" without the dot, or empty.
std::wstring Extension(const std::wstring& name);

}  // namespace files

#endif  // RUNNER_FILES_POLICY_H_
