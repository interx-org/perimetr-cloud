// Regression check for the perimetr/files name rules. Standalone: needs neither
// Flutter nor Win32. The dialogs themselves are checked by hand.
#include "../runner/files_policy.h"

#include <cstdio>
#include <string>

namespace {

int failures = 0;

void Check(bool condition, const char* expression, int line) {
  if (!condition) {
    ++failures;
    std::fprintf(stderr, "line %d: %s\n", line, expression);
  }
}

#define CHECK(expression) Check((expression), #expression, __LINE__)

void TestAccepted() {
  for (const std::wstring& name : {
           std::wstring(L"a"),
           std::wstring(L"\u0410\u043A\u0442 \u2116 1.docx"),
           std::wstring(L"a..b.txt"),
           std::wstring(L"CONTRACT.pdf"),
           std::wstring(L"COM10.txt"),
           std::wstring(255, L'x'),
       }) {
    CHECK(files::IsSaveName(name));
  }
}

void TestRefused() {
  for (const std::wstring& name : {
           std::wstring(),
           std::wstring(L"."),
           std::wstring(L".."),
           std::wstring(L".hidden"),
           std::wstring(L"a."),
           std::wstring(L"a "),
           std::wstring(L" a"),
           std::wstring(L"..\\a.txt"),
           std::wstring(L"a/b.txt"),
           std::wstring(L"C:a.txt"),
           std::wstring(L"a.txt:stream"),
           std::wstring(L"a\nb.txt"),
           std::wstring(L"a\0b.txt", 7),
           std::wstring(L"a?.txt"),
           std::wstring(L"con"),
           std::wstring(L"NUL.txt"),
           std::wstring(L"nul .txt"),
           std::wstring(L"Com1.docx"),
           std::wstring(L"LPT\u00B9.txt"),
           std::wstring(256, L'x'),
       }) {
    CHECK(!files::IsSaveName(name));
  }
}

void TestExtension() {
  CHECK(files::Extension(L"a.tar.gz") == L"gz");
  CHECK(files::Extension(L"a").empty());
  CHECK(files::Extension(L".a").empty());
}

}  // namespace

int main() {
  TestAccepted();
  TestRefused();
  TestExtension();
  if (failures == 0) {
    std::puts("ok");
  }
  return failures == 0 ? 0 : 1;
}
