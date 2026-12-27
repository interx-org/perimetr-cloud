// Regression check for the perimetr/offline path rules. Standalone: needs
// neither Flutter nor Win32. Junctions are checked by the runner on open
// handles and are not covered here.
#include "../runner/offline_policy.h"

#include <cstdio>
#include <string>
#include <vector>

namespace {

int failures = 0;

void Check(bool condition, const char* expression, int line) {
  if (!condition) {
    ++failures;
    std::fprintf(stderr, "line %d: %s\n", line, expression);
  }
}

#define CHECK(expression) Check((expression), #expression, __LINE__)

const std::wstring kLocal =
    L"C:\\Users\\\u0418\u043C\u044F\\AppData\\Local";
const std::wstring kRoot = kLocal + L"\\" + offline::kFolderName;

using Names = std::vector<std::wstring>;

void TestAccepted() {
  CHECK(offline::ParsePath(kLocal, kRoot) == Names{offline::kFolderName});
  CHECK(offline::ParsePath(kLocal, kRoot + L"\\org\\\u0414\u043E\u043A 1") ==
        (Names{offline::kFolderName, L"org", L"\u0414\u043E\u043A 1"}));
  // Windows does not distinguish the case of these.
  CHECK(offline::ParsePath(
            kLocal, L"c:\\USERS\\\u0418\u043C\u044F\\appdata\\local\\" +
                        std::wstring(offline::kFolderName))
            .has_value());
  // Names that merely contain dots are ordinary ones.
  CHECK(offline::ParsePath(kLocal, kRoot + L"\\.a..b").has_value());
}

void TestRefused() {
  const std::wstring name = offline::kFolderName;
  for (const std::wstring& bad : {
           std::wstring(),
           name,
           L"\\" + name,
           L"C:" + name,
           kLocal,
           kLocal + L"\\",
           kLocal + name,
           kLocal + L"\\Other",
           // A longer name with the same beginning is another folder.
           kRoot + L"2",
           kRoot + L"2\\a",
           L"D" + kRoot.substr(1),
           L"C:\\Users\\Other\\AppData\\Local\\" + name,
           L"C:\\" + name,
           // Other ways to spell a path.
           L"\\\\?\\" + kRoot,
           L"\\\\.\\" + kRoot,
           L"\\\\server\\share\\" + name,
           L"file:///" + kRoot,
           L"\"" + kRoot + L"\"",
           L" " + kRoot,
           kRoot + L"\\",
           kRoot + L"\\\\a",
           kRoot + L"/a",
           kLocal + L"/" + name,
           kLocal + L"\\\\" + name,
           // Leaving the folder.
           kRoot + L"\\..",
           kRoot + L"\\.",
           kRoot + L"\\..\\" + name,
           kRoot + L"\\a\\..\\..\\Other",
           kLocal + L"\\Other\\..\\" + name,
           // Win32 drops trailing dots and spaces from a name.
           kRoot + L".",
           kRoot + L" ",
           kRoot + L"\\a.",
           kRoot + L"\\... ",
           // Streams, wildcards and characters no file name may have.
           kRoot + L":stream",
           kRoot + L"\\a:$DATA",
           kRoot + L"\\*",
           kRoot + L"\\a?",
           kRoot + L"\\a|b",
           kRoot + L"\\a<b",
           kRoot + L"\\a>b",
           kRoot + L"\\a\"b",
           kRoot + L"\\a\nb",
           kRoot + std::wstring(1, L'\0'),
           kRoot + std::wstring(1, L'\0') + L"\\a",
           kRoot + L"\\" + std::wstring(offline::kMaxPathChars, L'a'),
       }) {
    CHECK(!offline::ParsePath(kLocal, bad));
  }
}

void TestLocalFolder() {
  // Never trust a strange answer about where the profile is.
  for (const wchar_t* local :
       {L"", L"C:", L"C:\\", L"\\\\server\\profiles\\user", L"Users\\Local",
        L"C:/Users/Local"}) {
    const std::wstring root = local;
    CHECK(!offline::ParsePath(root, root + L"\\" + offline::kFolderName));
    CHECK(!offline::ParsePath(root, root + offline::kFolderName));
  }
}

}  // namespace

int main() {
  TestAccepted();
  TestRefused();
  TestLocalFolder();
  if (failures != 0) {
    std::fprintf(stderr, "%d check(s) failed\n", failures);
    return 1;
  }
  std::puts("offline policy: ok");
  return 0;
}
