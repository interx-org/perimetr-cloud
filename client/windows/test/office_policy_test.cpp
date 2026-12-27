// Regression check for the perimetr/office policy. Standalone: needs neither
// Flutter nor WebView2.
#include "../runner/office_policy.h"

#include <cstddef>
#include <cstdint>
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

const char kBase[] = "https://10.20.30.40:8443";
const char kOrigin[] = "https://10.20.30.40:9443";
const char kLeaf[] = "MAMCAQE=";  // DER: SEQUENCE { INTEGER 1 }
const std::string kCap = std::string(40, 'a') + "-_9";

void TestEndpoints() {
  for (const char* good :
       {"https://10.0.0.1:1024", "https://172.16.0.1:8443",
        "https://172.31.255.255:8443", "https://192.168.1.2:65535"}) {
    CHECK(office::ParseEndpoint(good).has_value());
  }
  for (const char* bad :
       {"", "https://", "http://10.0.0.1:8443", "HTTPS://10.0.0.1:8443",
        "https://10.0.0.1", "https://10.0.0.1:", "https://10.0.0.1:443",
        "https://10.0.0.1:65536", "https://10.0.0.1:08443",
        "https://10.0.0.1:8443/", "https://10.0.0.1:8443/x",
        "https://10.0.0.1:8443?x", "https://10.0.0.1:8443#x",
        "https://u@10.0.0.1:8443", "https://10.0.0.1:***@evil.example",
        "https://10.0.0.01:8443", "https://10.0.0.256:8443",
        "https://10.0.1:8443", "https://10.0.0.1.1:8443",
        "https://8.8.8.8:8443", "https://172.15.0.1:8443",
        "https://172.32.0.1:8443", "https://192.169.0.1:8443",
        "https://169.254.1.1:8443", "https://127.0.0.1:8443",
        "https://cloud.example:8443", "https://[::1]:8443",
        " https://10.0.0.1:8443", "https://10.0.0.1:8443 "}) {
    CHECK(!office::ParseEndpoint(bad).has_value());
  }
}

void TestRequest() {
  CHECK(office::ParseRequest(kBase, kOrigin, kCap, kLeaf).has_value());
  // The ports must differ and the addresses must not.
  CHECK(!office::ParseRequest(kBase, kBase, kCap, kLeaf));
  CHECK(!office::ParseRequest(kBase, "https://10.20.30.41:9443", kCap, kLeaf));
  // Capability must be exactly 43 base64url characters.
  CHECK(!office::ParseRequest(kBase, kOrigin, "", kLeaf));
  CHECK(!office::ParseRequest(kBase, kOrigin, std::string(42, 'a'), kLeaf));
  CHECK(!office::ParseRequest(kBase, kOrigin, std::string(44, 'a'), kLeaf));
  for (char bad : {'"', '\\', '+', '/', '=', '<', '\n', '\0'}) {
    CHECK(!office::ParseRequest(kBase, kOrigin, std::string(42, 'a') + bad,
                                kLeaf));
  }
  // Leaf must be strict base64 of something that looks like DER.
  for (const char* bad : {"", "MAMCAQE", "MAMCAQF=", "MAMC AQE", "MAMCAQ==MAMC",
                          "====", "AAAA", "MAM-AQE="}) {
    CHECK(!office::ParseRequest(kBase, kOrigin, kCap, bad));
  }
}

void TestNavigation(const office::Request& request) {
  using office::Stage;
  const auto allowed = [&](Stage stage, const std::string& uri) {
    return office::IsTopLevelAllowed(request, stage, uri);
  };
  const std::string base = kBase;
  const std::string origin = kOrigin;

  CHECK(allowed(Stage::kHealth, base + "/health"));
  CHECK(!allowed(Stage::kHealth, base + "/health?x"));
  CHECK(!allowed(Stage::kHealth, base + "/"));
  CHECK(!allowed(Stage::kHealth, origin + "/start"));

  CHECK(allowed(Stage::kRoot, base + "/office-launch"));
  CHECK(!allowed(Stage::kRoot, base + "/"));
  CHECK(!allowed(Stage::kRoot, base + "/login"));
  CHECK(!allowed(Stage::kRoot, origin + "/start"));

  CHECK(allowed(Stage::kSubmitted, origin + "/start"));
  CHECK(!allowed(Stage::kSubmitted, origin + "/start?x"));
  CHECK(!allowed(Stage::kSubmitted, origin + "/other"));
  CHECK(!allowed(Stage::kSubmitted, base + "/start"));

  for (Stage stage : {Stage::kStarting, Stage::kEditing, Stage::kSaving}) {
    CHECK(allowed(stage, origin + "/editor?id=1"));
    CHECK(!allowed(stage, base + "/"));
    CHECK(!allowed(stage, "about:blank"));
    CHECK(!allowed(stage, "https://example.com/"));
    CHECK(!allowed(stage, "https://10.20.30.40:94430/"));
    CHECK(!allowed(stage, "https://10.20.30.40:***@example.com/"));
    CHECK(!allowed(stage, "https://10.20.30.40:9443.example.com/"));
    CHECK(!allowed(stage, "http://10.20.30.40:9443/"));
    CHECK(!allowed(stage, "file:///C:/Windows/win.ini"));
    CHECK(!allowed(stage, "mailto:a@example.com"));
  }

  CHECK(allowed(Stage::kClosing, "about:blank"));
  CHECK(allowed(Stage::kClosing, origin + "/editor"));
  CHECK(!allowed(Stage::kClosing, base + "/"));

  for (Stage stage : {Stage::kCreating, Stage::kFailed}) {
    CHECK(!allowed(stage, base + "/health"));
    CHECK(!allowed(stage, origin + "/start"));
    CHECK(!allowed(stage, "about:blank"));
  }
}

// Dart retries a reopen only on OFFICE_START_REFUSED: the server answers 403 to
// POST /start while the previous session of the document is still being saved.
void TestCloseRequest() {
  using office::CloseAction;
  using office::OnCloseRequest;
  using office::Stage;
  // Every attempt saves first, also after the user stayed.
  CHECK(OnCloseRequest(Stage::kEditing, true, false) == CloseAction::kSave);
  CHECK(OnCloseRequest(Stage::kClosing, true, true) == CloseAction::kSave);
  // The save has a time limit and ends with a question, so a second request
  // must not cut it short.
  for (bool enabled : {true, false}) {
    for (bool answered : {true, false}) {
      CHECK(OnCloseRequest(Stage::kSaving, enabled, answered) ==
            CloseAction::kWait);
    }
  }
  // The question is on the screen and has no answer yet.
  CHECK(OnCloseRequest(Stage::kClosing, false, false) == CloseAction::kWait);
  // The page neither left nor asked: it hangs.
  CHECK(OnCloseRequest(Stage::kClosing, true, false) == CloseAction::kFinish);
  for (Stage stage : {Stage::kCreating, Stage::kHealth, Stage::kRoot,
                      Stage::kSubmitted, Stage::kStarting, Stage::kFailed}) {
    CHECK(OnCloseRequest(stage, true, false) == CloseAction::kFinish);
  }
}

// Only an explicit word of the page closes the window without a question.
void TestCloseSave() {
  using office::OnSaveReply;
  using office::SaveStep;
  CHECK(OnSaveReply(L"\"saved\"", false) == SaveStep::kLeave);
  CHECK(OnSaveReply(L"\"saved\"", true) == SaveStep::kLeave);
  CHECK(OnSaveReply(L"\"unsaved\"", false) == SaveStep::kAsk);
  CHECK(OnSaveReply(L"\"wait\"", false) == SaveStep::kPoll);
  // An older server has no such page function: its page asks by itself.
  CHECK(OnSaveReply(L"\"none\"", false) == SaveStep::kLeave);
  for (const wchar_t* unknown : {L"null", L"", L"saved", L"\"saved", L"true"}) {
    CHECK(OnSaveReply(unknown, false) == SaveStep::kPoll);
  }
  CHECK(OnSaveReply(nullptr, false) == SaveStep::kPoll);
  // The time is up: no answer is not a confirmation.
  for (const wchar_t* late : {L"\"wait\"", L"null", L""}) {
    CHECK(OnSaveReply(late, true) == SaveStep::kAsk);
  }
  CHECK(OnSaveReply(nullptr, true) == SaveStep::kAsk);
  CHECK(office::kCloseLimitMs > office::kCloseSaveMs);
}

// Before kEditing there is nothing to lose, so Windows may end the session.
void TestSessionEnd() {
  using office::BlocksSessionEnd;
  using office::Stage;
  for (Stage stage : {Stage::kEditing, Stage::kSaving, Stage::kClosing}) {
    CHECK(BlocksSessionEnd(stage));
  }
  for (Stage stage : {Stage::kCreating, Stage::kHealth, Stage::kRoot,
                      Stage::kSubmitted, Stage::kStarting, Stage::kFailed}) {
    CHECK(!BlocksSessionEnd(stage));
  }
}

void TestBackLink() {
  const auto request = office::ParseRequest(kBase, kOrigin, kCap, kLeaf);
  using office::IsBackLink;
  using office::Stage;
  const std::string drive = std::string(kBase) + "/drive";
  CHECK(IsBackLink(*request, Stage::kEditing, drive));
  CHECK(!IsBackLink(*request, Stage::kStarting, drive));
  CHECK(!IsBackLink(*request, Stage::kSaving, drive));
  CHECK(!IsBackLink(*request, Stage::kEditing, drive + "/docs"));
  CHECK(!IsBackLink(*request, Stage::kEditing, std::string(kOrigin) + "/drive"));
  // It is a wish to close, never a navigation.
  CHECK(!office::IsTopLevelAllowed(*request, Stage::kEditing, drive));
  CHECK(!office::IsTopLevelAllowed(*request, Stage::kSaving, "about:blank"));
}

void TestStartRefusal(const office::Request& request) {
  using office::Outcome;
  using office::Stage;
  const std::string start = request.editor.origin + "/start";
  CHECK(office::IsStartRefused(request, Stage::kStarting, 403, start));
  // Any other status, step or address is an ordinary failure, never retried.
  for (int status : {0, 200, 302, 401, 404, 500, 503}) {
    CHECK(!office::IsStartRefused(request, Stage::kStarting, status, start));
  }
  for (Stage stage : {Stage::kCreating, Stage::kHealth, Stage::kRoot,
                      Stage::kSubmitted, Stage::kEditing, Stage::kClosing,
                      Stage::kFailed}) {
    CHECK(!office::IsStartRefused(request, stage, 403, start));
  }
  for (const std::string& other :
       {std::string(), start + "?x", request.editor.origin + "/editor",
        request.base.origin + "/start"}) {
    CHECK(!office::IsStartRefused(request, Stage::kStarting, 403, other));
  }
  CHECK(std::string(office::ErrorCode(Outcome::kStartRefused)) ==
        "OFFICE_START_REFUSED");
  CHECK(std::string(office::ErrorCode(Outcome::kFailed)) == "OFFICE");
}

void TestResources(const office::Request& request) {
  for (const char* good :
       {"https://10.20.30.40:8443/a.js", "https://10.20.30.40:9443/a.js",
        "wss://10.20.30.40:9443/doc/socket", "https://10.20.30.40:9443",
        "blob:https://10.20.30.40:9443/uuid", "data:image/png;base64,AA==",
        "about:blank", "about:srcdoc"}) {
    CHECK(office::IsResourceAllowed(request, good));
  }
  for (const char* bad :
       {"", "https://example.com/a.js", "http://10.20.30.40:9443/a.js",
        "ws://10.20.30.40:9443/", "wss://example.com/",
        "https://10.20.30.40/", "https://10.20.30.40:9444/",
        "https://10.20.30.41:9443/", "file:///C:/x", "ftp://10.20.30.40/",
        "https://10.20.30.40:***@example.com/"}) {
    CHECK(!office::IsResourceAllowed(request, bad));
  }
  // Local schemes never count as the server when judging a certificate.
  CHECK(office::IsServerUri(request, "wss://10.20.30.40:9443/doc"));
  CHECK(!office::IsServerUri(request, "about:blank"));
  CHECK(!office::IsServerUri(request, "blob:https://10.20.30.40:9443/uuid"));
}

void TestScriptAndTitle(const office::Request& request) {
  const std::string script = office::StartScript(request);
  const size_t cap = script.find(kCap);
  CHECK(cap != std::string::npos);
  CHECK(script.find(kCap, cap + 1) == std::string::npos);
  CHECK(script.find("\"https://10.20.30.40:9443/start\"") != std::string::npos);
  CHECK(script.find("location.origin!==\"https://10.20.30.40:8443\"") !=
        std::string::npos);

  CHECK(office::CleanTitle(L"report.docx") == L"report.docx");
  CHECK(office::CleanTitle(L"a\r\n\u202Eb\x85.docx") == L"ab.docx");
  CHECK(!office::CleanTitle(L"\n").empty());
  CHECK(office::CleanTitle(std::wstring(5000, L'x')).size() <= 200);
}

void TestAssetScope(const office::Request& request) {
  const auto scope = office::ParseAssetScope(kBase, kOrigin, kLeaf);
  CHECK(scope.has_value());
  if (scope) {
    CHECK(office::IsSameServer(*scope, request));
  }
  // Same rules as for opening a document, only without a capability.
  CHECK(!office::ParseAssetScope(kBase, kBase, kLeaf));
  CHECK(!office::ParseAssetScope(kBase, "https://10.20.30.41:9443", kLeaf));
  CHECK(!office::ParseAssetScope("https://8.8.8.8:8443", "https://8.8.8.8:9443",
                                 kLeaf));
  CHECK(!office::ParseAssetScope(kBase, "https://10.20.30.40:9443/", kLeaf));
  for (const char* bad : {"", "MAMCAQE", "AAAA", "MAM-AQE="}) {
    CHECK(!office::ParseAssetScope(kBase, kOrigin, bad));
  }

  // Bytes of one server never reach a document of another one.
  for (const auto& other :
       {office::ParseAssetScope("https://10.20.30.40:8444", kOrigin, kLeaf),
        office::ParseAssetScope(kBase, "https://10.20.30.40:9444", kLeaf),
        office::ParseAssetScope("https://10.20.30.41:8443",
                                "https://10.20.30.41:9443", kLeaf),
        // DER: SEQUENCE { INTEGER 2 }, a different certificate.
        office::ParseAssetScope(kBase, kOrigin, "MAMCAQI=")}) {
    CHECK(other.has_value());
    if (other) {
      CHECK(!office::IsSameServer(*other, request));
    }
  }
}

void TestAssetMatch(const office::Request& request) {
  const std::string version = "/10.0.0-0123456789abcdef0123456789abcdef";
  std::string data = "[";
  for (const auto* path : office::kManifestPaths) {
    if (data.size() > 1) data += ", ";
    data += "\"" + version + path + "\"";
  }
  data += "]";
  CHECK(office::ManifestVersion(data) == version);
  CHECK(!office::ManifestVersion(data + "x"));
  CHECK(!office::ManifestVersion("[]"));
  CHECK(!office::ManifestVersion(data.substr(0, data.size() - 1)));
  CHECK(!office::ManifestVersion(std::string(data).replace(data.rfind(version), 1, "//")));
  CHECK(!office::ManifestVersion(std::string(data).replace(data.find("sdkjs"), 5, "other")));
  CHECK(!office::ManifestVersion(std::string(data).replace(3, 1, "x")));
  CHECK(!office::ManifestVersion(std::string(4097, 'a')));
  const auto find = [&](const std::string& method, const std::string& uri) {
    return office::FindAsset(request.editor, method, uri, version);
  };
  const std::string origin = kOrigin;
  const std::string api = "/web-apps/apps/api/documents/api.js";
  const std::string min = "/sdkjs/word/sdk-all-min.js";
  const std::string all = "/sdkjs/word/sdk-all.js";

  for (std::size_t i = 0; i < office::kAssetCount; ++i) {
    const auto uri = origin + version + office::kAssetPaths[i];
    CHECK(find("GET", uri) == i);
    CHECK(!find("POST", uri));
    CHECK(!find("GET", uri + "?v=1"));
    CHECK(!find("GET", uri + "#x"));
    CHECK(!find("GET", kBase + version + office::kAssetPaths[i]));
    CHECK(!office::FindAsset(request.editor, "GET", uri, "/11.0.0-0123456789abcdef0123456789abcdef"));
  }
  CHECK(!office::FindAsset(request.editor, "GET", origin + min, ""));
  CHECK(!find("GET", origin + version + api));
  CHECK(!find("GET", origin + version + "/cache/files/data/doc/Editor.bin"));
  CHECK(!find("GET", origin + api));
  CHECK(!find("GET", origin + min));
  CHECK(!find("GET", origin + all));

  for (const char* method : {"", "get", "HEAD", "POST", "OPTIONS", "GET "}) {
    CHECK(!find(method, origin + api));
  }
  for (const std::string& path : {api, min, all}) {
    CHECK(!find("GET", path));
    CHECK(!find("GET", kBase + path));
    CHECK(!find("GET", "https://10.20.30.40:94430" + path));
    CHECK(!find("GET", "http://10.20.30.40:9443" + path));
    CHECK(!find("GET", "https://example.com" + path));
    CHECK(!find("GET", origin + path + "?v=1"));
    CHECK(!find("GET", origin + path + "#x"));
    CHECK(!find("GET", origin + path + "/"));
    CHECK(!find("GET", origin + "/" + path));
    // A versioned address may stand for other bytes than the plain one.
    CHECK(!find("GET", origin + "/10.0.0-abcdef" + path));
  }
  for (const char* other :
       {"", "/", "/start", "/session-state", "/sdkjs/word/sdk-all.JS",
        "/sdkjs/word/../word/sdk-all.js", "/sdkjs/word/sdk%2Dall.js",
        "/sdkjs/cell/sdk-all.js", "/doc/key/c/",
        "/cache/files/data/key/Editor.bin/Editor.bin"}) {
    CHECK(!find("GET", origin + other));
  }
}

void TestAssetReply() {
  CHECK(office::WithinPreloadBudget(5, 5, 60000, 59999));
  CHECK(!office::WithinPreloadBudget(6, 5, 60000, 59999));
  CHECK(!office::WithinPreloadBudget(1, 0, 60000, 59999));
  CHECK(!office::WithinPreloadBudget(1, 5, 60000, 60000));
  CHECK(!office::WithinPreloadBudget(1, 5, 60000, 60001));
  CHECK(office::FreshAsset(100, 100));
  CHECK(office::FreshAsset(100, 3600099));
  CHECK(!office::FreshAsset(100, 3600100));
  CHECK(!office::FreshAsset(100, 99));
  office::AssetReply good;
  good.status = 200;
  good.type = "application/javascript";
  good.length = 1000;
  CHECK(!office::AllowPreload(good, "private, no-store", false));
  CHECK(!office::AllowPreload(good, "private, max-age=3600, no-store", false));
  CHECK(office::AllowPreload(good, "private, max-age=3600", false));
  CHECK(!office::AllowPreload(good, "private, max-age=3600", true));
  auto meta = good;
  meta.type = "application/json";
  CHECK(office::AllowPreload(meta, "private, no-store", true));
  CHECK(!office::AllowPreload(meta, "private, max-age=3600", false));
  meta.length = 4097;
  CHECK(!office::AllowPreload(meta, "private, no-store", true));
  meta.length = 1000;
  meta.sets_cookie = true;
  CHECK(!office::AllowPreload(meta, "private, no-store", true));
  CHECK(office::IsAssetReplyUsable(good));
  CHECK(!office::IsAssetReplyUsable(office::AssetReply{}));

  for (const char* type :
       {"text/javascript", "application/x-javascript",
        "Application/JavaScript; Charset=UTF-8",
        "application/javascript;charset=utf-8"}) {
    auto reply = good;
    reply.type = type;
    CHECK(office::IsAssetReplyUsable(reply));
  }
  for (const char* type :
       {"", "text/html", "text/plain; charset=utf-8", "application/json",
        "application/javascript; charset=windows-1251",
        "application/javascriptx", "text/html; application/javascript"}) {
    auto reply = good;
    reply.type = type;
    CHECK(!office::IsAssetReplyUsable(reply));
  }
  // A redirect, partial content or an error page is not the asset.
  for (unsigned status : {0u, 204u, 206u, 301u, 302u, 304u, 307u, 403u, 500u}) {
    auto reply = good;
    reply.status = status;
    CHECK(!office::IsAssetReplyUsable(reply));
  }
  auto reply = good;
  reply.encoding = "identity";
  CHECK(office::IsAssetReplyUsable(reply));
  for (const char* encoding : {"gzip", "br", "identity, gzip"}) {
    reply.encoding = encoding;
    CHECK(!office::IsAssetReplyUsable(reply));
  }
  // A pure static resource never starts a session.
  reply = good;
  reply.sets_cookie = true;
  CHECK(!office::IsAssetReplyUsable(reply));

  reply = good;
  reply.length = office::kMaxAssetBytes;
  CHECK(office::IsAssetReplyUsable(reply));
  for (std::uint64_t length :
       {std::uint64_t{0}, std::uint64_t{office::kMaxAssetBytes} + 1}) {
    reply.length = length;
    CHECK(!office::IsAssetReplyUsable(reply));
  }
}

}  // namespace

int main() {
  TestEndpoints();
  TestRequest();
  TestAssetReply();
  const auto request = office::ParseRequest(kBase, kOrigin, kCap, kLeaf);
  CHECK(request.has_value());
  if (request) {
    TestNavigation(*request);
    TestStartRefusal(*request);
    TestCloseRequest();
  TestCloseSave();
  TestSessionEnd();
  TestBackLink();
    TestResources(*request);
    TestScriptAndTitle(*request);
    TestAssetScope(*request);
    TestAssetMatch(*request);
  }
  if (failures != 0) {
    std::fprintf(stderr, "%d check(s) failed\n", failures);
    return 1;
  }
  std::puts("office policy: ok");
  return 0;
}