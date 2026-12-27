#include "office_policy.h"

#include <cstddef>

namespace office {

namespace {

constexpr char kHttps[] = "https://";
constexpr char kWss[] = "wss://";
constexpr std::size_t kCapLength = 43;
constexpr std::size_t kMaxLeafChars = 24 * 1024;
constexpr std::size_t kMaxTitleChars = 200;

bool StartsWith(const std::string& text, const std::string& prefix) {
  return text.compare(0, prefix.size(), prefix) == 0;
}

// Exact authority match; anything but a path, query or fragment after it
// (user info, longer port, backslash) is a different place.
bool IsOnEndpoint(const std::string& uri,
                  const std::string& scheme,
                  const Endpoint& endpoint) {
  const std::string prefix = scheme + endpoint.authority;
  if (!StartsWith(uri, prefix)) {
    return false;
  }
  if (uri.size() == prefix.size()) {
    return true;
  }
  const char next = uri[prefix.size()];
  return next == '/' || next == '?' || next == '#';
}

bool IsPrivate(const std::array<std::uint8_t, 4>& ip) {
  return ip[0] == 10 || (ip[0] == 172 && ip[1] >= 16 && ip[1] <= 31) ||
         (ip[0] == 192 && ip[1] == 168);
}

bool IsCap(const std::string& cap) {
  if (cap.size() != kCapLength) {
    return false;
  }
  for (const char c : cap) {
    if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
          (c >= '0' && c <= '9') || c == '-' || c == '_')) {
      return false;
    }
  }
  return true;
}

int Base64Value(char c) {
  if (c >= 'A' && c <= 'Z') return c - 'A';
  if (c >= 'a' && c <= 'z') return c - 'a' + 26;
  if (c >= '0' && c <= '9') return c - '0' + 52;
  if (c == '+') return 62;
  if (c == '/') return 63;
  return -1;
}

// Strict RFC 4648: padding is required, unused bits must be zero.
std::optional<std::vector<std::uint8_t>> DecodeBase64(const std::string& text) {
  if (text.empty() || text.size() % 4 != 0 || text.size() > kMaxLeafChars) {
    return std::nullopt;
  }
  std::size_t length = text.size();
  for (int i = 0; i < 2 && text[length - 1] == '='; ++i) {
    --length;
  }
  std::vector<std::uint8_t> bytes;
  bytes.reserve(length * 3 / 4);
  std::uint32_t pending = 0;
  int bits = 0;
  for (std::size_t i = 0; i < length; ++i) {
    const int value = Base64Value(text[i]);
    if (value < 0) {
      return std::nullopt;
    }
    pending = (pending << 6) | static_cast<std::uint32_t>(value);
    bits += 6;
    if (bits >= 8) {
      bits -= 8;
      bytes.push_back(static_cast<std::uint8_t>((pending >> bits) & 0xFF));
      pending &= (1u << bits) - 1;
    }
  }
  if (pending != 0) {
    return std::nullopt;
  }
  return bytes;
}

// The kept scripts are served as UTF-8, so any other charset is refused.
bool IsScriptType(const std::string& value) {
  std::string type;
  for (const char c : value) {
    if (c != ' ' && c != '\t') {
      type.push_back(c >= 'A' && c <= 'Z' ? static_cast<char>(c - 'A' + 'a')
                                          : c);
    }
  }
  for (const std::string known :
       {"application/javascript", "text/javascript",
        "application/x-javascript"}) {
    if (type == known || type == known + ";charset=utf-8") {
      return true;
    }
  }
  return false;
}

}  // namespace

std::optional<Endpoint> ParseEndpoint(const std::string& text) {
  if (!StartsWith(text, kHttps)) {
    return std::nullopt;
  }
  const std::size_t start = sizeof(kHttps) - 1;
  constexpr char kSeparators[] = {'.', '.', '.', ':'};
  std::array<std::uint32_t, 5> numbers{};
  std::size_t at = start;
  std::size_t host_end = 0;
  for (std::size_t i = 0; i < numbers.size(); ++i) {
    const std::size_t first = at;
    while (at < text.size() && at - first < 5 && text[at] >= '0' &&
           text[at] <= '9') {
      numbers[i] =
          numbers[i] * 10 + static_cast<std::uint32_t>(text[at] - '0');
      ++at;
    }
    if (at == first || (text[first] == '0' && at - first > 1)) {
      return std::nullopt;
    }
    if (i < 4) {
      if (at >= text.size() || text[at] != kSeparators[i]) {
        return std::nullopt;
      }
      host_end = at;
      ++at;
    }
  }
  if (at != text.size() || numbers[4] < 1024 || numbers[4] > 65535) {
    return std::nullopt;
  }

  Endpoint endpoint;
  for (std::size_t i = 0; i < endpoint.ip.size(); ++i) {
    if (numbers[i] > 255) {
      return std::nullopt;
    }
    endpoint.ip[i] = static_cast<std::uint8_t>(numbers[i]);
  }
  if (!IsPrivate(endpoint.ip)) {
    return std::nullopt;
  }
  endpoint.origin = text;
  endpoint.authority = text.substr(start);
  endpoint.host = text.substr(start, host_end - start);
  endpoint.port = numbers[4];
  return endpoint;
}

std::optional<AssetScope> ParseAssetScope(const std::string& base,
                                          const std::string& origin,
                                          const std::string& leaf) {
  const auto base_endpoint = ParseEndpoint(base);
  const auto editor_endpoint = ParseEndpoint(origin);
  if (!base_endpoint || !editor_endpoint ||
      base_endpoint->ip != editor_endpoint->ip ||
      base_endpoint->port == editor_endpoint->port) {
    return std::nullopt;
  }
  const auto der = DecodeBase64(leaf);
  if (!der || der->empty() || der->front() != 0x30) {
    return std::nullopt;
  }
  return AssetScope{*base_endpoint, *editor_endpoint, *der};
}

std::optional<Request> ParseRequest(const std::string& base,
                                    const std::string& origin,
                                    const std::string& cap,
                                    const std::string& leaf) {
  const auto scope = ParseAssetScope(base, origin, leaf);
  if (!scope || !IsCap(cap)) {
    return std::nullopt;
  }
  return Request{scope->base, scope->editor, cap, scope->leaf};
}

bool IsSameServer(const AssetScope& scope, const Request& request) {
  return scope.base.origin == request.base.origin &&
         scope.editor.origin == request.editor.origin &&
         scope.leaf == request.leaf;
}

namespace {
bool ValidVersion(const std::string& value) {
  if (value.empty() || value.front() != '/') return false;
  std::size_t at = 1;
  for (char separator : {'.', '.', '-'}) {
    const auto start = at;
    while (at < value.size() && value[at] >= '0' && value[at] <= '9') ++at;
    if (at == start || at - start > 3 || at == value.size() ||
        value[at++] != separator) return false;
  }
  return value.size() - at == 32 &&
         value.find_first_not_of("0123456789abcdef", at) == std::string::npos;
}
}  // namespace

// Accept only the gateway's canonical JSON array. Unknown layouts fall back to
// the network. Never construct an outgoing request from an arbitrary JSON URL.
std::optional<std::string> ManifestVersion(const std::string& data) {
  if (data.size() > kMaxManifestBytes || !StartsWith(data, "[\"/")) {
    return std::nullopt;
  }
  const auto end = data.find('/', 3);
  if (end == std::string::npos) return std::nullopt;
  const auto version = data.substr(2, end - 2);
  if (!ValidVersion(version)) return std::nullopt;
  std::string expected = "[";
  for (const auto* path : kManifestPaths) {
    if (expected.size() > 1) expected += ", ";
    expected += "\"" + version + path + "\"";
  }
  expected += "]";
  if (data != expected) return std::nullopt;
  return version;
}

std::optional<std::size_t> FindAsset(const Endpoint& editor,
                                     const std::string& method,
                                     const std::string& uri,
                                     const std::string& version) {
  if (method != "GET" || !ValidVersion(version)) return std::nullopt;
  const auto prefix = editor.origin + version;
  for (std::size_t i = 0; i < kAssetPaths.size(); ++i) {
    if (uri == prefix + kAssetPaths[i]) return i;
  }
  return std::nullopt;
}

bool WithinPreloadBudget(std::uint64_t length, std::uint64_t remaining,
                         std::uint64_t deadline, std::uint64_t now) {
  return length > 0 && length <= remaining && length <= kMaxAssetBytes &&
         now < deadline;
}

bool FreshAsset(std::uint64_t started, std::uint64_t now) {
  return now >= started && now - started < 3600000;
}

bool AllowPreload(const AssetReply& reply, const std::string& policy, bool manifest) {
  if (!manifest) {
    return policy == "private, max-age=3600" && IsAssetReplyUsable(reply);
  }
  return policy == "private, no-store" && reply.type == "application/json" &&
         reply.status == 200 && !reply.sets_cookie && reply.length > 0 &&
         reply.length <= kMaxManifestBytes &&
         (reply.encoding.empty() || reply.encoding == "identity");
}

bool IsAssetReplyUsable(const AssetReply& reply) {
  return reply.status == 200 && IsScriptType(reply.type) &&
         (reply.encoding.empty() || reply.encoding == "identity") &&
         !reply.sets_cookie && reply.length > 0 &&
         reply.length <= kMaxAssetBytes;
}

bool IsServerUri(const Request& request, const std::string& uri) {
  for (const Endpoint* endpoint : {&request.base, &request.editor}) {
    if (IsOnEndpoint(uri, kHttps, *endpoint) ||
        IsOnEndpoint(uri, kWss, *endpoint)) {
      return true;
    }
  }
  return false;
}

bool IsResourceAllowed(const Request& request, const std::string& uri) {
  if (IsServerUri(request, uri) || uri == "about:blank" ||
      uri == "about:srcdoc") {
    return true;
  }
  // The last two are the built-in PDF viewer that the editor prints through.
  // Chromium itself keeps web pages out of them.
  for (const char* scheme : {"data:", "blob:", "chrome-extension:", "edge:"}) {
    if (StartsWith(uri, scheme)) {
      return true;
    }
  }
  return false;
}

bool IsTopLevelAllowed(const Request& request,
                       Stage stage,
                       const std::string& uri) {
  switch (stage) {
    case Stage::kHealth:
      return uri == request.base.origin + "/health";
    case Stage::kRoot:
      return uri == request.base.origin + "/office-launch";
    case Stage::kSubmitted:
      return uri == request.editor.origin + "/start";
    case Stage::kStarting:
    case Stage::kEditing:
    case Stage::kSaving:
      return IsOnEndpoint(uri, kHttps, request.editor);
    case Stage::kClosing:
      return uri == "about:blank" ||
             IsOnEndpoint(uri, kHttps, request.editor);
    case Stage::kCreating:
    case Stage::kFailed:
      break;
  }
  return false;
}

bool IsStartRefused(const Request& request,
                    Stage stage,
                    int status,
                    const std::string& uri) {
  return stage == Stage::kStarting && status == 403 &&
         uri == request.editor.origin + "/start";
}

CloseAction OnCloseRequest(Stage stage, bool enabled, bool answered) {
  if (stage == Stage::kEditing) {
    return CloseAction::kSave;
  }
  if (stage == Stage::kSaving || (stage == Stage::kClosing && !enabled)) {
    return CloseAction::kWait;
  }
  return stage == Stage::kClosing && answered ? CloseAction::kSave
                                              : CloseAction::kFinish;
}

std::string SaveScript() {
  return "(function(){if(typeof window.perimetrClose!==\"function\")"
         "return \"none\";window.perimetrClose(" +
         std::to_string(kCloseSaveMs) + ");return \"wait\"})()";
}

std::string SaveStateScript() {
  return "document.body?document.body.dataset.close:null";
}

std::string StayScript() {
  return "window.perimetrStay&&window.perimetrStay(),true";
}

SaveStep OnSaveReply(const wchar_t* json, bool late) {
  const std::wstring reply = json == nullptr ? L"" : json;
  if (reply == L"\"saved\"" || reply == L"\"none\"") {
    return SaveStep::kLeave;
  }
  return late || reply == L"\"unsaved\"" ? SaveStep::kAsk : SaveStep::kPoll;
}

bool BlocksSessionEnd(Stage stage) {
  return stage == Stage::kEditing || stage == Stage::kSaving ||
         stage == Stage::kClosing;
}

bool IsBackLink(const Request& request, Stage stage, const std::string& uri) {
  return stage == Stage::kEditing && uri == request.base.origin + "/drive";
}

const char* ErrorCode(Outcome outcome) {
  return outcome == Outcome::kStartRefused ? "OFFICE_START_REFUSED" : "OFFICE";
}

std::string StartScript(const Request& request) {
  // Every inserted value has passed a strict character check, so none of them
  // can end a string literal. The meta element matters: a server that sends
  // Referrer-Policy: no-referrer or same-origin would otherwise make the
  // browser send "Origin: null" with this cross-origin POST.
  return "(function(){"
         "if(!(document instanceof HTMLDocument)||!document.head||"
         "!document.body||location.origin!==\"" +
         request.base.origin +
         "\")return false;"
         "var m=document.createElement(\"meta\");"
         "m.name=\"referrer\";m.content=\"strict-origin\";"
         "document.head.appendChild(m);"
         "var f=document.createElement(\"form\");"
         "f.method=\"post\";f.target=\"_self\";f.hidden=true;"
         "f.action=\"" +
         request.editor.origin +
         "/start\";"
         "var i=document.createElement(\"input\");"
         "i.type=\"hidden\";i.name=\"cap\";i.value=\"" +
         request.cap +
         "\";"
         "f.appendChild(i);document.body.appendChild(f);"
         "HTMLFormElement.prototype.submit.call(f);"
         "return true;})()";
}

std::wstring CleanTitle(const std::wstring& title) {
  std::wstring clean;
  for (const wchar_t c : title) {
    const bool drop = c < 0x20 || (c >= 0x7F && c <= 0x9F) || c == 0x200E ||
                      c == 0x200F || (c >= 0x2028 && c <= 0x202E) ||
                      (c >= 0x2066 && c <= 0x2069);
    if (drop) {
      continue;
    }
    if (clean.size() == kMaxTitleChars) {
      // Do not leave half of a surrogate pair behind.
      if (clean.back() >= 0xD800 && clean.back() <= 0xDBFF) {
        clean.pop_back();
      }
      break;
    }
    clean.push_back(c);
  }
  if (clean.empty()) {
    return L"\u0414\u043E\u043A\u0443\u043C\u0435\u043D\u0442";
  }
  return clean;
}

}  // namespace office