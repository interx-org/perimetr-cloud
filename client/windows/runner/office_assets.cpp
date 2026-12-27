#include "office_assets.h"

#include <windows.h>

#include <winhttp.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cstdint>
#include <mutex>
#include <thread>
#include <utility>
#include <vector>

#include "office_leaf.h"

struct OfficeAssets::Job {
  explicit Job(office::AssetScope server) : scope(std::move(server)) {}

  const office::AssetScope scope;
  std::atomic<bool> cancelled{false};

  std::mutex mutex;  // Guards the rest.
  bool running = false;
  std::string version;
  ULONGLONG started = 0;
  std::array<Body, office::kAssetCount> bodies;
};

namespace {

constexpr int kConnectTimeoutMs = 5000;
constexpr int kTransferTimeoutMs = 15000;
constexpr ULONGLONG kAssetTimeoutMs = 60000;
constexpr DWORD kChunkBytes = 256 * 1024;

// Fixed words only, as in the editor window.
void Trace(const wchar_t* step) {
  ::OutputDebugStringW(
      (std::wstring(L"perimetr/office warm: ") + step + L"\n").c_str());
}

class HttpHandle {
 public:
  explicit HttpHandle(HINTERNET handle) : handle_(handle) {}
  ~HttpHandle() {
    if (handle_ != nullptr) {
      ::WinHttpCloseHandle(handle_);
    }
  }
  HttpHandle(const HttpHandle&) = delete;
  HttpHandle& operator=(const HttpHandle&) = delete;

  HINTERNET get() const { return handle_; }
  explicit operator bool() const { return handle_ != nullptr; }

 private:
  HINTERNET handle_;
};

bool SetNumber(HINTERNET handle, DWORD option, DWORD value) {
  return ::WinHttpSetOption(handle, option, &value, sizeof(value)) != FALSE;
}

struct LeafCheck {
  const std::vector<std::uint8_t>& leaf;
  bool seen = false;
  bool wrong = false;

  bool passed() const { return seen && !wrong; }
};

// WinHTTP calls this on the loading thread for every connection it sends the
// request on, including a silent retry, once the TLS handshake is complete.
void CALLBACK OnStatus(HINTERNET request,
                       DWORD_PTR context,
                       DWORD status,
                       LPVOID,
                       DWORD) {
  if (status != WINHTTP_CALLBACK_STATUS_SENDING_REQUEST || context == 0) {
    return;
  }
  auto* check = reinterpret_cast<LeafCheck*>(context);
  const CERT_CONTEXT* certificate = nullptr;
  DWORD size = sizeof(certificate);
  if (::WinHttpQueryOption(request, WINHTTP_OPTION_SERVER_CERT_CONTEXT,
                           &certificate, &size) &&
      office::IsSameLeaf(certificate, check->leaf)) {
    check->seen = true;
  } else {
    check->wrong = true;
  }
  if (certificate != nullptr) {
    ::CertFreeCertificateContext(certificate);
  }
}

// An absent header gives an empty value. False if it cannot be read as short
// printable ASCII.
bool ReadHeader(HINTERNET request, DWORD header, std::string* value) {
  wchar_t buffer[256] = {};
  DWORD size = sizeof(buffer);
  DWORD index = 0;
  value->clear();
  if (!::WinHttpQueryHeaders(request, header, WINHTTP_HEADER_NAME_BY_INDEX,
                             buffer, &size, &index)) {
    return ::GetLastError() == ERROR_WINHTTP_HEADER_NOT_FOUND;
  }
  for (const wchar_t* c = buffer; *c != L'\0'; ++c) {
    if (*c < 0x20 || *c > 0x7E) {
      return false;
    }
    value->push_back(static_cast<char>(*c));
  }
  if (value->empty()) return false;
  size = sizeof(buffer);
  return !::WinHttpQueryHeaders(request, header, WINHTTP_HEADER_NAME_BY_INDEX,
                                buffer, &size, &index) &&
         ::GetLastError() == ERROR_WINHTTP_HEADER_NOT_FOUND;
}

DWORD ReadNumber(HINTERNET request, DWORD header) {
  DWORD value = 0;
  DWORD size = sizeof(value);
  return ::WinHttpQueryHeaders(request, header | WINHTTP_QUERY_FLAG_NUMBER,
                               WINHTTP_HEADER_NAME_BY_INDEX, &value, &size,
                               WINHTTP_NO_HEADER_INDEX)
             ? value
             : 0;
}

bool ReadReply(HINTERNET request, office::AssetReply* reply) {
  std::string cookie, length, range, transfer, location, pragma, vary;
  if (!ReadHeader(request, WINHTTP_QUERY_CONTENT_TYPE, &reply->type) ||
      !ReadHeader(request, WINHTTP_QUERY_CONTENT_ENCODING, &reply->encoding) ||
      !ReadHeader(request, WINHTTP_QUERY_SET_COOKIE, &cookie) ||
      !ReadHeader(request, WINHTTP_QUERY_CONTENT_LENGTH, &length) ||
      !ReadHeader(request, WINHTTP_QUERY_CONTENT_RANGE, &range) || !range.empty() ||
      !ReadHeader(request, WINHTTP_QUERY_TRANSFER_ENCODING, &transfer) || !transfer.empty() ||
      !ReadHeader(request, WINHTTP_QUERY_LOCATION, &location) || !location.empty() ||
      !ReadHeader(request, WINHTTP_QUERY_PRAGMA, &pragma) || !pragma.empty() ||
      !ReadHeader(request, WINHTTP_QUERY_VARY, &vary) ||
      (!vary.empty() && vary != "Accept-Encoding")) {
    return false;
  }
  reply->sets_cookie = !cookie.empty();
  reply->status = ReadNumber(request, WINHTTP_QUERY_STATUS_CODE);
  reply->length = ReadNumber(request, WINHTTP_QUERY_CONTENT_LENGTH);
  return length == std::to_string(reply->length);
}

// One plain GET. Null on any deviation from what is expected.
OfficeAssets::Body Fetch(HINTERNET connection,
                         const std::string& path,
                         const std::vector<std::uint8_t>& leaf,
                         const std::atomic<bool>& cancelled,
                         ULONGLONG deadline, std::size_t remaining) {
  if (cancelled || remaining == 0 || ::GetTickCount64() >= deadline) return nullptr;
  const std::wstring wide(path.begin(), path.end());

  // Declared first: must outlive the handle that reports to it.
  LeafCheck check{leaf};
  const HttpHandle request(::WinHttpOpenRequest(
      connection, L"GET", wide.c_str(), nullptr, WINHTTP_NO_REFERER,
      WINHTTP_DEFAULT_ACCEPT_TYPES, WINHTTP_FLAG_SECURE));
  // Only "unknown CA" is tolerated, because the private CA is deliberately not
  // installed in Windows; the exact leaf takes its place. A wrong name, date or
  // usage still fails inside WinHTTP.
  if (!request ||
      !SetNumber(request.get(), WINHTTP_OPTION_DISABLE_FEATURE,
                 WINHTTP_DISABLE_COOKIES | WINHTTP_DISABLE_REDIRECTS |
                     WINHTTP_DISABLE_AUTHENTICATION) ||
      !SetNumber(request.get(), WINHTTP_OPTION_SECURITY_FLAGS,
                 SECURITY_FLAG_IGNORE_UNKNOWN_CA) ||
      // Returns the previous callback: none on a new handle, unless it failed.
      ::WinHttpSetStatusCallback(request.get(), OnStatus,
                                 WINHTTP_CALLBACK_FLAG_SEND_REQUEST,
                                 0) != nullptr) {
    Trace(L"request");
    return nullptr;
  }

  if (!::WinHttpSendRequest(request.get(), L"Accept-Encoding: identity",
                            static_cast<DWORD>(-1), WINHTTP_NO_REQUEST_DATA, 0,
                            0, reinterpret_cast<DWORD_PTR>(&check))) {
    Trace(L"connection");
    return nullptr;
  }
  if (!check.passed()) {
    Trace(L"certificate");
    return nullptr;
  }
  if (cancelled || !::WinHttpReceiveResponse(request.get(), nullptr)) {
    return nullptr;
  }
  // Receiving may have repeated the request on another connection.
  if (!check.passed()) {
    Trace(L"certificate");
    return nullptr;
  }

  std::string policy;
  if (!ReadHeader(request.get(), WINHTTP_QUERY_CACHE_CONTROL, &policy)) return nullptr;
  office::AssetReply reply;
  if (!ReadReply(request.get(), &reply) || !office::AllowPreload(reply, policy, path == "/office-assets")) {
    Trace(L"response");
    return nullptr;
  }
  if (!office::WithinPreloadBudget(reply.length, remaining, deadline, ::GetTickCount64())) {
    return nullptr;
  }
  std::string body(static_cast<std::size_t>(reply.length), '\0');
  std::size_t at = 0;
  while (at < body.size()) {
    const DWORD wanted = static_cast<DWORD>(
        std::min<std::size_t>(body.size() - at, kChunkBytes));
    DWORD read = 0;
    if (cancelled || ::GetTickCount64() >= deadline ||
        !::WinHttpReadData(request.get(), body.data() + at, wanted, &read) ||
        read == 0) {
      Trace(L"body");
      return nullptr;
    }
    at += read;
  }
  if (cancelled || !check.passed() || ::GetTickCount64() >= deadline) return nullptr;
  return std::make_shared<const std::string>(std::move(body));
}

}  // namespace

OfficeAssets::~OfficeAssets() {
  Reset();
}

bool OfficeAssets::Warm(const office::AssetScope& scope) {
  if (!office::IsLeafUsable(scope.leaf, scope.base.ip)) {
    Reset();
    return false;
  }
  if (job_ && (job_->scope.base.origin != scope.base.origin ||
               job_->scope.editor.origin != scope.editor.origin ||
               job_->scope.leaf != scope.leaf)) {
    Reset();
  }
  if (!job_) {
    job_ = std::make_shared<Job>(scope);
  }
  {
    const std::lock_guard<std::mutex> lock(job_->mutex);
    const bool complete =
        std::all_of(job_->bodies.begin(), job_->bodies.end(),
                    [](const Body& body) { return body != nullptr; });
    if (job_->running || (complete && office::FreshAsset(job_->started, ::GetTickCount64()))) {
      return true;
    }
    job_->running = true;
  }
  // The thread owns only the job, so it may outlive this object.
  std::thread(&OfficeAssets::Load, job_).detach();
  return true;
}

void OfficeAssets::Reset() {
  if (job_) {
    job_->cancelled = true;
    job_.reset();
  }
}

OfficeAssets::Body OfficeAssets::Find(const office::Request& request,
                                      const std::string& method,
                                      const std::string& uri) const {
  if (!job_ || !office::IsSameServer(job_->scope, request)) {
    return nullptr;
  }
  const std::lock_guard<std::mutex> lock(job_->mutex);
  if (!office::FreshAsset(job_->started, ::GetTickCount64())) return nullptr;
  const auto index = office::FindAsset(request.editor, method, uri, job_->version);
  return index ? job_->bodies[*index] : nullptr;
}

void OfficeAssets::Load(std::shared_ptr<Job> job) {
  const office::Endpoint& editor = job->scope.editor;
  {
    // No user agent, no proxy (neither configured nor discovered) and no state
    // shared with other sessions.
    const HttpHandle session(
        ::WinHttpOpen(nullptr, WINHTTP_ACCESS_TYPE_NO_PROXY,
                      WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0));
    bool ready = session && ::WinHttpSetTimeouts(
                                session.get(), kConnectTimeoutMs,
                                kConnectTimeoutMs, kTransferTimeoutMs,
                                kTransferTimeoutMs) != FALSE;
    if (ready) {
      ready = false;
#ifdef WINHTTP_FLAG_SECURE_PROTOCOL_TLS1_3
      // Refused as a whole by Windows versions without TLS 1.3.
      ready = SetNumber(session.get(), WINHTTP_OPTION_SECURE_PROTOCOLS,
                        WINHTTP_FLAG_SECURE_PROTOCOL_TLS1_2 |
                            WINHTTP_FLAG_SECURE_PROTOCOL_TLS1_3);
#endif
      ready = ready || SetNumber(session.get(), WINHTTP_OPTION_SECURE_PROTOCOLS,
                                 WINHTTP_FLAG_SECURE_PROTOCOL_TLS1_2);
    }
    const std::wstring host(editor.host.begin(), editor.host.end());
    const HttpHandle connection(
        ready ? ::WinHttpConnect(session.get(), host.c_str(),
                                 static_cast<INTERNET_PORT>(editor.port), 0)
              : nullptr);
    if (!connection) {
      Trace(L"session");
    }
    const auto start = ::GetTickCount64();
    const auto deadline = start + kAssetTimeoutMs;
    const auto manifest = connection && !job->cancelled
        ? Fetch(connection.get(), "/office-assets", job->scope.leaf, job->cancelled,
                deadline, office::kMaxManifestBytes)
        : nullptr;
    const auto version = manifest ? office::ManifestVersion(*manifest) : std::nullopt;
    {
      const std::lock_guard<std::mutex> lock(job->mutex);
      job->bodies.fill(nullptr);
      job->version = version.value_or("");
      job->started = start;
    }
    std::size_t remaining = office::kMaxAssetBytes;
    for (std::size_t i = 0; version && i < office::kAssetCount; ++i) {
      if (job->cancelled || !remaining || ::GetTickCount64() >= deadline) break;
      Body body = Fetch(connection.get(), *version + office::kAssetPaths[i],
                        job->scope.leaf, job->cancelled, deadline, remaining);
      if (!body) continue;
      const std::lock_guard<std::mutex> lock(job->mutex);
      if (job->cancelled || !office::WithinPreloadBudget(
              body->size(), remaining, deadline, ::GetTickCount64())) break;
      remaining -= body->size();
      job->bodies[i] = std::move(body);
    }
  }
  const std::lock_guard<std::mutex> lock(job->mutex);
  job->running = false;
}