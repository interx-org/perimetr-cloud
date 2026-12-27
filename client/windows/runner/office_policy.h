#ifndef RUNNER_OFFICE_POLICY_H_
#define RUNNER_OFFICE_POLICY_H_

#include <array>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <string>
#include <vector>

// Validation and navigation rules of the perimetr/office channel. Free of
// Win32 and WebView2 so that windows/test can check it on its own.
namespace office {

// Order matters: everything before kEditing is still loading.
enum class Stage {
  kCreating,   // Browser is starting, nothing may load.
  kHealth,     // Loading base/health.
  kRoot,       // Loading the app-owned launch form.
  kSubmitted,  // Form submitted, waiting for the navigation to origin/start.
  kStarting,   // origin/start is loading.
  kEditing,    // Editor is on screen.
  kSaving,     // Waiting for the page to have the last edits confirmed.
  kClosing,    // Leaving the editor page before the window closes.
  kFailed,
};

// How an editor window ended.
enum class Outcome {
  kClosed,        // Closed by the user or the page.
  kFailed,        // Could not open; the reason is only in the debug output.
  kStartRefused,  // The server refused POST /start, see IsStartRefused.
};

struct Endpoint {
  std::string origin;     // https://10.0.0.1:8443
  std::string authority;  // 10.0.0.1:8443
  std::string host;       // 10.0.0.1
  std::array<std::uint8_t, 4> ip{};
  std::uint32_t port = 0;
};

struct Request {
  Endpoint base;
  Endpoint editor;
  std::string cap;
  std::vector<std::uint8_t> leaf;  // DER
};

// The server whose static editor scripts are kept in memory. Has no capability:
// preloading never touches a document.
struct AssetScope {
  Endpoint base;
  Endpoint editor;
  std::vector<std::uint8_t> leaf;  // DER
};

// The manifest can only choose a version, never a host or script name.
inline constexpr std::array<const char*, 12> kManifestPaths = {
    "/sdkjs/word/sdk-all-min.js",
    "/sdkjs/word/sdk-all.js",
    "/sdkjs/common/AllFonts.js",
    "/web-apps/apps/documenteditor/main/app.js",
    "/web-apps/apps/documenteditor/main/code.js",
    "/web-apps/apps/documenteditor/main/resources/css/app.css",
    "/web-apps/vendor/requirejs/require.js",
    "/web-apps/vendor/socketio/socket.io.min.js",
    "/web-apps/vendor/xregexp/xregexp-all-min.js",
    "/sdkjs/common/libfont/engine/fonts.wasm",
    "/sdkjs/common/spell/spell/spell.wasm",
    "/sdkjs/common/Charts/ChartStyles.js",
};
inline constexpr std::array<const char*, 9> kAssetPaths = {
    "/sdkjs/word/sdk-all-min.js",
    "/sdkjs/word/sdk-all.js",
    "/sdkjs/common/AllFonts.js",
    "/web-apps/apps/documenteditor/main/app.js",
    "/web-apps/apps/documenteditor/main/code.js",
    "/web-apps/vendor/requirejs/require.js",
    "/web-apps/vendor/socketio/socket.io.min.js",
    "/web-apps/vendor/xregexp/xregexp-all-min.js",
    "/sdkjs/common/Charts/ChartStyles.js",
};
inline constexpr std::size_t kAssetCount = kAssetPaths.size();
inline constexpr std::size_t kMaxManifestBytes = 4096;
std::optional<std::string> ManifestVersion(const std::string& data);
inline constexpr std::uint64_t kMaxAssetBytes = 32 * 1024 * 1024;

// What matters in the response head of a preloaded script.
struct AssetReply {
  std::uint32_t status = 0;
  std::string type;      // Content-Type
  std::string encoding;  // Content-Encoding, empty if absent
  bool sets_cookie = false;
  std::uint64_t length = 0;  // Content-Length, 0 if absent
};

// Accepts only the canonical https://<RFC 1918 IPv4>:<1024..65535> form.
std::optional<Endpoint> ParseEndpoint(const std::string& text);

std::optional<AssetScope> ParseAssetScope(const std::string& base,
                                          const std::string& origin,
                                          const std::string& leaf);

// True if both name the same two endpoints and the same certificate.
bool IsSameServer(const AssetScope& scope, const Request& request);

// Index in kAssetPaths. Exact GET addresses only: a query or a version prefix
// may stand for different bytes.
std::optional<std::size_t> FindAsset(const Endpoint& editor,
                                     const std::string& method,
                                     const std::string& uri,
                                     const std::string& version);

// True for a complete, unencoded UTF-8 script that starts no session.
bool IsAssetReplyUsable(const AssetReply& reply);
bool AllowPreload(const AssetReply& reply, const std::string& policy, bool manifest);
bool WithinPreloadBudget(std::uint64_t length, std::uint64_t remaining,
                         std::uint64_t deadline, std::uint64_t now);
bool FreshAsset(std::uint64_t started, std::uint64_t now);

std::optional<Request> ParseRequest(const std::string& base,
                                    const std::string& origin,
                                    const std::string& cap,
                                    const std::string& leaf);

// True for https and wss URIs on one of the two endpoints.
bool IsServerUri(const Request& request, const std::string& uri);

// Subresources and frames: the two endpoints plus schemes without network use.
bool IsResourceAllowed(const Request& request, const std::string& uri);

bool IsTopLevelAllowed(const Request& request,
                       Stage stage,
                       const std::string& uri);

// True if the server itself answered 403 to POST /start. It does so while the
// previous session of the document is still being saved, so Dart may retry.
bool IsStartRefused(const Request& request,
                    Stage stage,
                    int status,
                    const std::string& uri);

// Platform error code of a window that did not close normally.
const char* ErrorCode(Outcome outcome);

// What a request to close the window does.
enum class CloseAction {
  kSave,    // Save first and leave only after that.
  kWait,    // The save or a question is still in progress.
  kFinish,  // Close without waiting for the page.
};

// WebView2 reports nothing when the user answers "stay", so |answered| tells
// that a question of the page was on the screen since the last attempt. While it
// is shown the window is disabled.
CloseAction OnCloseRequest(Stage stage, bool enabled, bool answered);

// The page gets kCloseSaveMs to have the version confirmed. A page that does not
// answer at all is given up after kCloseLimitMs.
inline constexpr std::uint32_t kCloseSaveMs = 15000;
inline constexpr std::uint32_t kCloseLimitMs = 18000;

// Both evaluate to the save state of the page: "wait", "saved" or "unsaved".
// SaveScript starts the save and gives "none" on a server without autosave.
std::string SaveScript();
std::string SaveStateScript();
// Returns the page to the user, who decided not to close.
std::string StayScript();

enum class SaveStep {
  kPoll,   // Not known yet.
  kLeave,  // Confirmed, or the page itself asks about unsaved changes.
  kAsk,    // Not confirmed: ask whether to stay or to lose the last edits.
};

// |json| is a result of the scripts above, null if there is none.
SaveStep OnSaveReply(const wchar_t* json, bool late);

// True if Windows must wait before it ends the session.
bool BlocksSessionEnd(Stage stage);

// The page's own link back to the file list. It means "close the window".
bool IsBackLink(const Request& request, Stage stage, const std::string& uri);

// Script for the base page. Evaluates to true once the form is submitted and
// to false if the document cannot host a form.
std::string StartScript(const Request& request);

// Drops control and bidirectional override characters and limits the length.
std::wstring CleanTitle(const std::wstring& title);

}  // namespace office

#endif  // RUNNER_OFFICE_POLICY_H_