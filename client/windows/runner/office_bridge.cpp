#include "office_bridge.h"

#include <flutter/standard_method_codec.h>
#include <objbase.h>
#include <shlwapi.h>
#include <wincrypt.h>
#include <wrl.h>

#include <WebView2.h>
#include <WebView2EnvironmentOptions.h>

#include <cstring>
#include <cwchar>
#include <filesystem>
#include <functional>
#include <optional>
#include <string>
#include <system_error>
#include <thread>
#include <utility>
#include <vector>

#include "office_assets.h"
#include "office_leaf.h"
#include "office_policy.h"
#include "resource.h"
#include "utils.h"

using Microsoft::WRL::Callback;
using Microsoft::WRL::ComPtr;
using office::Stage;

namespace {

constexpr wchar_t kWindowClass[] = L"PERIMETR_OFFICE_WINDOW";
constexpr wchar_t kFolderPrefix[] = L"perimetr-office-";

// Posted to the editor window; wparam is non-zero for a normal close. WebView2
// must not be torn down from inside one of its own callbacks.
constexpr UINT kFinishMessage = WM_APP + 1;
constexpr UINT kAskMessage = WM_APP + 2;

constexpr UINT_PTR kOpenTimer = 1;
constexpr UINT_PTR kSubmitTimer = 2;
constexpr UINT_PTR kSaveTimer = 3;
constexpr UINT kSavePollMs = 100;
constexpr UINT kOpenTimeoutMs = 60000;
constexpr UINT kSubmitTimeoutMs = 5000;

// "Drive has not confirmed the last edits. Close the document and lose them?"
constexpr wchar_t kLoseText[] =
    L"\u0414\u0438\u0441\u043A \u043D\u0435 "
    L"\u043F\u043E\u0434\u0442\u0432\u0435\u0440\u0434\u0438\u043B "
    L"\u043F\u043E\u0441\u043B\u0435\u0434\u043D\u0438\u0435 "
    L"\u043F\u0440\u0430\u0432\u043A\u0438. "
    L"\u0417\u0430\u043A\u0440\u044B\u0442\u044C "
    L"\u0434\u043E\u043A\u0443\u043C\u0435\u043D\u0442 \u0438 "
    L"\u043F\u043E\u0442\u0435\u0440\u044F\u0442\u044C "
    L"\u0438\u0445?";
constexpr wchar_t kLoseTitle[] =
    L"\u041F\u0440\u0430\u0432\u043A\u0438 \u043D\u0435 "
    L"\u0441\u043E\u0445\u0440\u0430\u043D\u0435\u043D\u044B";
// Shown by Windows next to the application that delays a shutdown.
constexpr wchar_t kSavingReason[] =
    L"\u0421\u043E\u0445\u0440\u0430\u043D\u044F\u0435\u043C "
    L"\u0434\u043E\u043A\u0443\u043C\u0435\u043D\u0442 "
    L"\u043D\u0430 \u0414\u0438\u0441\u043A";
constexpr wchar_t kUnsavedReason[] =
    L"\u041F\u043E\u0441\u043B\u0435\u0434\u043D\u0438\u0435 "
    L"\u043F\u0440\u0430\u0432\u043A\u0438 "
    L"\u0434\u043E\u043A\u0443\u043C\u0435\u043D\u0442\u0430 "
    L"\u043D\u0435 "
    L"\u0441\u043E\u0445\u0440\u0430\u043D\u0435\u043D\u044B "
    L"\u043D\u0430 \u0414\u0438\u0441\u043A\u0435";

// String allocated by COM.
class CoString {
 public:
  CoString() = default;
  ~CoString() { ::CoTaskMemFree(value_); }
  CoString(const CoString&) = delete;
  CoString& operator=(const CoString&) = delete;

  LPWSTR* Receive() { return &value_; }
  LPCWSTR Get() const { return value_; }
  // Empty on failure, which every caller treats as "not allowed".
  std::string Utf8() const { return Utf8FromUtf16(value_); }

 private:
  LPWSTR value_ = nullptr;
};

// For values already known to be ASCII.
std::wstring WideAscii(const std::string& text) {
  return std::wstring(text.begin(), text.end());
}

bool IsSameCertificate(LPCWSTR pem, const std::vector<std::uint8_t>& leaf) {
  DWORD size = 0;
  if (pem == nullptr ||
      !::CryptStringToBinaryW(pem, 0, CRYPT_STRING_BASE64HEADER, nullptr, &size,
                              nullptr, nullptr) ||
      size != leaf.size()) {
    return false;
  }
  std::vector<std::uint8_t> der(size);
  return ::CryptStringToBinaryW(pem, 0, CRYPT_STRING_BASE64HEADER, der.data(),
                                &size, nullptr, nullptr) &&
         size == leaf.size() &&
         std::memcmp(der.data(), leaf.data(), leaf.size()) == 0;
}

void RemoveFolder(const std::wstring& path, HANDLE browser, DWORD timeout) {
  if (browser != nullptr) {
    ::WaitForSingleObject(browser, timeout);
    ::CloseHandle(browser);
  }
  // Helper processes of the browser may hold files a little longer.
  for (int attempt = 0; attempt < 10; ++attempt) {
    std::error_code error;
    std::filesystem::remove_all(std::filesystem::path(path), error);
    if (!error) {
      return;
    }
    ::Sleep(200);
  }
}

// Fresh browser data folder. Shared by the session and by pending browser
// creation callbacks; deleted once the last of them lets go.
class SessionFolder {
 public:
  static std::shared_ptr<SessionFolder> Create() {
    const std::wstring temp = TempPath();
    GUID guid{};
    wchar_t text[40] = {};
    if (temp.empty() || FAILED(::CoCreateGuid(&guid)) ||
        ::StringFromGUID2(guid, text, 40) != 39) {
      return nullptr;
    }
    const std::wstring path = temp + kFolderPrefix +
                              std::to_wstring(::GetCurrentProcessId()) + L"-" +
                              std::wstring(text + 1, 36);
    // Fails if the name is taken, so the folder is always new.
    if (!::CreateDirectoryW(path.c_str(), nullptr)) {
      return nullptr;
    }
    return std::make_shared<SessionFolder>(path);
  }

  // Removes what a crashed or quickly closed runner could not.
  static void RemoveStale() {
    const std::wstring temp = TempPath();
    if (temp.empty()) {
      return;
    }
    WIN32_FIND_DATAW found{};
    const HANDLE search =
        ::FindFirstFileW((temp + kFolderPrefix + L"*").c_str(), &found);
    if (search == INVALID_HANDLE_VALUE) {
      return;
    }
    do {
      const DWORD attributes = found.dwFileAttributes;
      if ((attributes & FILE_ATTRIBUTE_DIRECTORY) == 0 ||
          (attributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
        continue;
      }
      const std::wstring name = found.cFileName;
      const DWORD pid = std::wcstoul(
          name.c_str() + std::wcslen(kFolderPrefix), nullptr, 10);
      if (pid == 0) {
        continue;
      }
      const HANDLE process = ::OpenProcess(SYNCHRONIZE, FALSE, pid);
      if (process != nullptr) {
        ::CloseHandle(process);
      } else if (::GetLastError() == ERROR_INVALID_PARAMETER) {
        // No such process.
        std::error_code ignored;
        std::filesystem::remove_all(std::filesystem::path(temp + name),
                                    ignored);
      }
    } while (::FindNextFileW(search, &found));
    ::FindClose(search);
  }

  explicit SessionFolder(std::wstring path) : path_(std::move(path)) {}

  ~SessionFolder() {
    if (exiting_) {
      RemoveFolder(path_, browser_, 3000);
    } else {
      std::thread(RemoveFolder, path_, browser_, DWORD{15000}).detach();
    }
  }

  SessionFolder(const SessionFolder&) = delete;
  SessionFolder& operator=(const SessionFolder&) = delete;

  const std::wstring& path() const { return path_; }

  void SetBrowser(ICoreWebView2Controller* controller) {
    ComPtr<ICoreWebView2> view;
    UINT32 pid = 0;
    if (browser_ == nullptr &&
        SUCCEEDED(controller->get_CoreWebView2(&view)) && view &&
        SUCCEEDED(view->get_BrowserProcessId(&pid)) && pid != 0) {
      browser_ = ::OpenProcess(SYNCHRONIZE, FALSE, pid);
    }
  }

  // The runner is about to exit: a background thread would not survive.
  void SetExiting() { exiting_ = true; }

 private:
  // Ends with a backslash.
  static std::wstring TempPath() {
    wchar_t buffer[MAX_PATH + 1] = {};
    const DWORD length = ::GetTempPathW(MAX_PATH + 1, buffer);
    return length == 0 || length > MAX_PATH ? std::wstring()
                                            : std::wstring(buffer, length);
  }

  std::wstring path_;
  HANDLE browser_ = nullptr;
  bool exiting_ = false;
};

}  // namespace

// One editor window from open to close. Everything runs on the UI thread.
// Browser callbacks hold weak references, so late ones do nothing.
//
// The browser environment is deliberately not reused for the next document.
// InPrivate controllers of one environment share cookies and storage while any
// of them is alive, and the browser remembers an allowed certificate, so
// |leaf_seen_| would no longer prove that this session saw the exact leaf. Only
// the bytes of the static scripts in |assets_| survive a document.
class OfficeSession : public std::enable_shared_from_this<OfficeSession> {
 public:
  // The second argument tells that the whole application is to be closed.
  using Done = std::function<void(office::Outcome, bool)>;

  OfficeSession(HWND owner,
                office::Request request,
                std::wstring title,
                std::shared_ptr<const OfficeAssets> assets,
                Done done)
      : owner_(owner),
        request_(std::move(request)),
        title_(std::move(title)),
        assets_(std::move(assets)),
        done_(std::move(done)) {}

  OfficeSession(const OfficeSession&) = delete;
  OfficeSession& operator=(const OfficeSession&) = delete;

  // Reports a failure through |done| as well.
  void Start() {
    const auto self = shared_from_this();
    if (!CreateEditorWindow() || !CreateBrowser()) {
      Trace(L"start");
      Finish(false);
    }
  }

  // Called when the runner goes away with the editor still open.
  void Shutdown() {
    if (folder_) {
      folder_->SetExiting();
    }
    Finish(false);
  }

  // Saves, then leaves the editor page so that it disconnects properly. While a
  // save runs a second request changes nothing: the save has a time limit.
  void RequestClose(bool quit) {
    const office::CloseAction action = office::OnCloseRequest(
        stage_, ::IsWindowEnabled(window_) != FALSE, close_answered_);
    if (action == office::CloseAction::kSave) {
      close_wanted_ = true;
      quit_ = quit;
      StartSave();
      return;
    }
    close_wanted_ = true;
    quit_ = quit_ || quit;
    if (action == office::CloseAction::kFinish) {
      Finish(stage_ != Stage::kFailed);
    }
  }

  // Windows is about to end the session. It waits while an application refuses,
  // and shows the reason. The user can still end the session at once.
  bool BlockSessionEnd() {
    if (finished_ || !office::BlocksSessionEnd(stage_)) {
      return false;
    }
    session_end_ = true;
    SetBlockReason(kSavingReason);
    if (stage_ == Stage::kEditing) {
      close_wanted_ = false;
      quit_ = false;
      StartSave();
    }
    return true;
  }

  void OnSessionEnd(bool ending) {
    if (!ending && session_end_) {
      session_end_ = false;
      SetBlockReason(nullptr);
    }
  }

 private:
  // Fixed words only: no addresses, names or capability in the debug output.
  static void Trace(const wchar_t* step) {
    ::OutputDebugStringW(
        (std::wstring(L"perimetr/office failed: ") + step + L"\n").c_str());
  }

  void Fail(const wchar_t* step) {
    if (finished_ || stage_ == Stage::kFailed) {
      return;
    }
    Trace(step);
    stage_ = Stage::kFailed;
    ::PostMessageW(window_, kFinishMessage, FALSE, 0);
  }

  void Finish(bool success) {
    if (finished_) {
      return;
    }
    finished_ = true;
    const auto self = shared_from_this();

    if (controller_) {
      controller_->Close();
    }
    webview_.Reset();
    controller_.Reset();
    environment_.Reset();

    if (session_end_) {
      SetBlockReason(nullptr);
    }

    // The owner must be enabled first, otherwise Windows activates some other
    // application when the editor window disappears.
    ::EnableWindow(owner_, TRUE);
    if (window_ != nullptr) {
      const HWND window = std::exchange(window_, nullptr);
      ::SetWindowLongPtrW(window, GWLP_USERDATA, 0);
      ::DestroyWindow(window);
    }
    folder_.reset();

    const Done done = std::exchange(done_, nullptr);
    done(success ? office::Outcome::kClosed
                 : start_refused_ ? office::Outcome::kStartRefused
                                  : office::Outcome::kFailed,
         quit_);
  }

  // --- Window ---------------------------------------------------------------

  bool CreateEditorWindow() {
    const HINSTANCE instance = ::GetModuleHandleW(nullptr);
    WNDCLASSEXW window_class{};
    window_class.cbSize = sizeof(window_class);
    window_class.lpfnWndProc = WindowProc;
    window_class.hInstance = instance;
    window_class.hCursor = ::LoadCursorW(nullptr, MAKEINTRESOURCEW(32512));
    window_class.hIcon =
        ::LoadIconW(instance, MAKEINTRESOURCEW(IDI_APP_ICON));
    window_class.hbrBackground = ::GetSysColorBrush(COLOR_WINDOW);
    window_class.lpszClassName = kWindowClass;
    if (!::RegisterClassExW(&window_class) &&
        ::GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
      return false;
    }

    RECT frame{};
    if (!::GetWindowRect(owner_, &frame)) {
      return false;
    }
    // Same place as the owner. No minimize button: a minimized window would
    // leave the disabled owner behind with no visible reason.
    window_ = ::CreateWindowExW(
        0, kWindowClass, title_.c_str(),
        WS_OVERLAPPEDWINDOW & ~static_cast<DWORD>(WS_MINIMIZEBOX), frame.left,
        frame.top, frame.right - frame.left, frame.bottom - frame.top, owner_,
        nullptr, instance, this);
    if (window_ == nullptr ||
        !::SetTimer(window_, kOpenTimer, kOpenTimeoutMs, nullptr)) {
      return false;
    }
    ::EnableWindow(owner_, FALSE);
    ::ShowWindow(window_,
                 ::IsZoomed(owner_) ? SW_SHOWMAXIMIZED : SW_SHOWNORMAL);
    return true;
  }

  static LRESULT CALLBACK WindowProc(HWND window,
                                     UINT message,
                                     WPARAM wparam,
                                     LPARAM lparam) noexcept {
    if (message == WM_NCCREATE) {
      const auto* create = reinterpret_cast<const CREATESTRUCTW*>(lparam);
      ::SetWindowLongPtrW(window, GWLP_USERDATA,
                          reinterpret_cast<LONG_PTR>(create->lpCreateParams));
    } else if (auto* session = reinterpret_cast<OfficeSession*>(
                   ::GetWindowLongPtrW(window, GWLP_USERDATA))) {
      // Keeps the session alive if this message ends it.
      const auto self = session->shared_from_this();
      return self->HandleMessage(window, message, wparam, lparam);
    }
    return ::DefWindowProcW(window, message, wparam, lparam);
  }

  LRESULT HandleMessage(HWND window,
                        UINT message,
                        WPARAM wparam,
                        LPARAM lparam) {
    switch (message) {
      case WM_SIZE:
        if (wparam != SIZE_MINIMIZED) {
          ResizeBrowser();
        }
        return 0;

      case WM_MOVE:
        if (controller_) {
          controller_->NotifyParentWindowPositionChanged();
        }
        return 0;

      case WM_DPICHANGED: {
        const auto* frame = reinterpret_cast<const RECT*>(lparam);
        ::SetWindowPos(window, nullptr, frame->left, frame->top,
                       frame->right - frame->left, frame->bottom - frame->top,
                       SWP_NOZORDER | SWP_NOACTIVATE);
        return 0;
      }

      case WM_SETFOCUS:
        if (controller_) {
          controller_->MoveFocus(COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC);
        }
        return 0;

      case WM_TIMER:
        ::KillTimer(window, wparam);
        if (wparam == kOpenTimer && stage_ < Stage::kEditing) {
          Fail(L"timeout");
        } else if (wparam == kSubmitTimer && stage_ == Stage::kSubmitted) {
          Fail(L"form");
        } else if (wparam == kSaveTimer && stage_ == Stage::kSaving) {
          RunSaveScript(office::SaveStateScript());
        }
        return 0;

      case WM_CLOSE:
        RequestClose(false);
        return 0;

      case WM_QUERYENDSESSION:
        return BlockSessionEnd() ? FALSE : TRUE;

      case WM_ENDSESSION:
        OnSessionEnd(wparam != FALSE);
        return 0;

      case WM_ENABLE:
        // The question about unsaved changes was answered. "Leave" goes on by
        // itself, "stay" is not reported in any other way.
        if (wparam != FALSE && stage_ == Stage::kClosing) {
          close_answered_ = true;
          RunScript(office::StayScript());
        }
        break;

      case kAskMessage:
        AskToLose();
        return 0;

      case kFinishMessage:
        Finish(wparam != FALSE && stage_ != Stage::kFailed);
        return 0;

      case WM_DESTROY:
        // Not our own DestroyWindow call: the owner is being destroyed.
        ::SetWindowLongPtrW(window, GWLP_USERDATA, 0);
        window_ = nullptr;
        Shutdown();
        return 0;
    }
    return ::DefWindowProcW(window, message, wparam, lparam);
  }

  void StartSave() {
    stage_ = Stage::kSaving;
    ++save_turn_;
    save_started_ = ::GetTickCount64();
    RunSaveScript(office::SaveScript());
  }

  void RunScript(const std::string& script) {
    if (webview_) {
      webview_->ExecuteScript(WideAscii(script).c_str(), nullptr);
    }
  }

  // The timer goes on even if the page never answers: a dialog of the page or a
  // hung renderer keeps the script waiting.
  void RunSaveScript(const std::string& script) {
    const std::weak_ptr<OfficeSession> weak = weak_from_this();
    const unsigned turn = save_turn_;
    if (webview_) {
      webview_->ExecuteScript(
          WideAscii(script).c_str(),
          Callback<ICoreWebView2ExecuteScriptCompletedHandler>(
              [weak, turn](HRESULT result, LPCWSTR json) -> HRESULT {
                const auto self = weak.lock();
                if (self && !self->finished_ && turn == self->save_turn_) {
                  self->OnSaveReply(SUCCEEDED(result) ? json : nullptr);
                }
                return S_OK;
              })
              .Get());
    }
    if (::GetTickCount64() - save_started_ >= office::kCloseLimitMs) {
      OnSaveReply(nullptr);
    } else {
      ::SetTimer(window_, kSaveTimer, kSavePollMs, nullptr);
    }
  }

  void OnSaveReply(LPCWSTR json) {
    if (stage_ != Stage::kSaving || asking_) {
      return;
    }
    const bool late =
        ::GetTickCount64() - save_started_ >= office::kCloseLimitMs;
    switch (office::OnSaveReply(json, late)) {
      case office::SaveStep::kPoll:
        return;
      case office::SaveStep::kLeave:
        if (session_end_) {
          // Nothing is left to wait for, so nothing may delay Windows.
          quit_ = true;
        } else if (!close_wanted_) {
          Stay();  // The shutdown was cancelled meanwhile.
          return;
        }
        LeavePage();
        return;
      case office::SaveStep::kAsk:
        if (session_end_) {
          // Windows shows the reason and asks the user itself.
          SetBlockReason(kUnsavedReason);
          Stay();
        } else if (!close_wanted_) {
          Stay();
        } else {
          asking_ = true;
          // Not from inside a browser callback: the box runs its own loop.
          ::PostMessageW(window_, kAskMessage, 0, 0);
        }
        return;
    }
  }

  void AskToLose() {
    if (stage_ != Stage::kSaving || !asking_) {
      return;
    }
    const int answer = ::MessageBoxW(
        window_, kLoseText, kLoseTitle,
        MB_YESNO | MB_ICONWARNING | MB_DEFBUTTON2);
    asking_ = false;
    if (finished_ || stage_ != Stage::kSaving) {
      return;  // The window went away under the question.
    }
    if (answer == IDYES) {
      Finish(true);
    } else {
      Stay();
    }
  }

  void Stay() {
    ::KillTimer(window_, kSaveTimer);
    ++save_turn_;
    stage_ = Stage::kEditing;
    close_wanted_ = false;
    quit_ = false;
    RunScript(office::StayScript());
  }

  void LeavePage() {
    ::KillTimer(window_, kSaveTimer);
    ++save_turn_;
    stage_ = Stage::kClosing;
    close_answered_ = false;
    navigation_ = 0;
    if (!webview_ || FAILED(webview_->Navigate(L"about:blank"))) {
      Finish(true);
    }
  }

  // The user sees the reason next to the name of one of these two windows.
  void SetBlockReason(LPCWSTR reason) {
    for (const HWND window : {owner_, window_}) {
      if (window != nullptr) {
        ::ShutdownBlockReasonDestroy(window);
        if (reason != nullptr) {
          ::ShutdownBlockReasonCreate(window, reason);
        }
      }
    }
  }

  void ResizeBrowser() {
    RECT area{};
    if (controller_ && ::GetClientRect(window_, &area)) {
      controller_->put_Bounds(area);
    }
  }

  // --- Browser --------------------------------------------------------------

  bool CreateBrowser() {
    // WebView2 reports one coarse status for "untrusted CA" and several other
    // defects, so what the status could hide is checked on the leaf itself.
    if (!office::IsLeafUsable(request_.leaf, request_.base.ip)) {
      return false;
    }
    SessionFolder::RemoveStale();
    folder_ = SessionFolder::Create();
    if (!folder_) {
      return false;
    }

    // These would override the folder and options chosen below.
    for (const wchar_t* name : {L"WEBVIEW2_BROWSER_EXECUTABLE_FOLDER",
                                L"WEBVIEW2_USER_DATA_FOLDER",
                                L"WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS"}) {
      ::SetEnvironmentVariableW(name, nullptr);
    }

    const auto options = Microsoft::WRL::Make<CoreWebView2EnvironmentOptions>();
    if (!options) {
      return false;
    }
    // Second barrier for what resource filters do not see, such as WebSocket:
    // no name and no address but the server's resolves. A proxy would resolve
    // names on its own, so it is off, as in the Dart client.
    const std::wstring arguments =
        L"--no-proxy-server --host-resolver-rules=\"MAP * ~NOTFOUND , "
        L"EXCLUDE " +
        WideAscii(request_.base.host) + L"\"";
    if (FAILED(options->put_AdditionalBrowserArguments(arguments.c_str()))) {
      return false;
    }

    const std::weak_ptr<OfficeSession> weak = weak_from_this();
    const auto folder = folder_;
    return SUCCEEDED(::CreateCoreWebView2EnvironmentWithOptions(
        nullptr, folder->path().c_str(), options.Get(),
        Callback<ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler>(
            [weak, folder](HRESULT status,
                           ICoreWebView2Environment* environment) -> HRESULT {
              const auto self = weak.lock();
              if (self && !self->finished_ &&
                  (FAILED(status) || environment == nullptr ||
                   !self->CreateController(environment))) {
                self->Fail(L"environment");
              }
              return S_OK;
            })
            .Get()));
  }

  bool CreateController(ICoreWebView2Environment* environment) {
    environment_ = environment;
    ComPtr<ICoreWebView2Environment10> factory;
    ComPtr<ICoreWebView2ControllerOptions> options;
    if (FAILED(environment_.As(&factory)) ||
        FAILED(factory->CreateCoreWebView2ControllerOptions(&options)) ||
        FAILED(options->put_IsInPrivateModeEnabled(TRUE))) {
      return false;
    }
    const std::weak_ptr<OfficeSession> weak = weak_from_this();
    const auto folder = folder_;
    return SUCCEEDED(factory->CreateCoreWebView2ControllerWithOptions(
        window_, options.Get(),
        Callback<ICoreWebView2CreateCoreWebView2ControllerCompletedHandler>(
            [weak, folder](HRESULT status,
                           ICoreWebView2Controller* controller) -> HRESULT {
              if (controller != nullptr) {
                folder->SetBrowser(controller);
              }
              const auto self = weak.lock();
              if (!self || self->finished_) {
                // The window was closed while the browser was starting.
                if (controller != nullptr) {
                  controller->Close();
                }
              } else if (FAILED(status) || controller == nullptr ||
                         !self->ShowBrowser(controller)) {
                self->Fail(L"controller");
              }
              return S_OK;
            })
            .Get()));
  }

  bool ShowBrowser(ICoreWebView2Controller* controller) {
    controller_ = controller;
    ComPtr<ICoreWebView2> view;
    // Version 22 has request filters that also cover cross-origin frames and
    // workers. An older runtime is refused.
    if (FAILED(controller_->get_CoreWebView2(&view)) || !view ||
        FAILED(view.As(&webview_)) || !ApplySettings() || !AddHandlers()) {
      return false;
    }
    if (stage_ != Stage::kCreating) {
      return true;  // Already failed, for example by timeout.
    }
    ResizeBrowser();
    controller_->put_IsVisible(TRUE);
    controller_->MoveFocus(COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC);
    stage_ = Stage::kHealth;
    return SUCCEEDED(webview_->Navigate(
        WideAscii(request_.base.origin + "/health").c_str()));
  }

  bool ApplySettings() {
    ComPtr<ICoreWebView2Settings> basic;
    ComPtr<ICoreWebView2Settings8> settings;
    return SUCCEEDED(webview_->get_Settings(&basic)) &&
           SUCCEEDED(basic.As(&settings)) &&
           SUCCEEDED(settings->put_IsScriptEnabled(TRUE)) &&
           SUCCEEDED(settings->put_IsWebMessageEnabled(FALSE)) &&
           SUCCEEDED(settings->put_AreHostObjectsAllowed(FALSE)) &&
           SUCCEEDED(settings->put_AreDevToolsEnabled(FALSE)) &&
           SUCCEEDED(settings->put_AreDefaultContextMenusEnabled(FALSE)) &&
           SUCCEEDED(settings->put_IsStatusBarEnabled(FALSE)) &&
           // Reload would post the used capability again. The page still
           // receives the keys, so editor shortcuts keep working.
           SUCCEEDED(settings->put_AreBrowserAcceleratorKeysEnabled(FALSE)) &&
           SUCCEEDED(settings->put_IsPasswordAutosaveEnabled(FALSE)) &&
           SUCCEEDED(settings->put_IsGeneralAutofillEnabled(FALSE)) &&
           SUCCEEDED(settings->put_IsSwipeNavigationEnabled(FALSE)) &&
           // SmartScreen would send addresses to an external service.
           SUCCEEDED(settings->put_IsReputationCheckingRequired(FALSE));
  }

  // Wraps a member function so that events after Finish are ignored.
  template <typename Handler, typename Args>
  ComPtr<Handler> Bind(void (OfficeSession::*method)(Args*)) {
    const std::weak_ptr<OfficeSession> weak = weak_from_this();
    return Callback<Handler>(
        [weak, method](ICoreWebView2*, Args* args) -> HRESULT {
          const auto self = weak.lock();
          if (self && !self->finished_) {
            ((*self).*method)(args);
          }
          return S_OK;
        });
  }

  bool AddHandlers() {
    // Handlers go away together with the controller, tokens are not needed.
    EventRegistrationToken token{};
    return SUCCEEDED(webview_->add_ServerCertificateErrorDetected(
               Bind<ICoreWebView2ServerCertificateErrorDetectedEventHandler>(
                   &OfficeSession::OnCertificateError)
                   .Get(),
               &token)) &&
           SUCCEEDED(webview_->AddWebResourceRequestedFilterWithRequestSourceKinds(
               L"*", COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL,
               COREWEBVIEW2_WEB_RESOURCE_REQUEST_SOURCE_KINDS_ALL)) &&
           SUCCEEDED(webview_->add_WebResourceRequested(
               Bind<ICoreWebView2WebResourceRequestedEventHandler>(
                   &OfficeSession::OnResourceRequested)
                   .Get(),
               &token)) &&
           SUCCEEDED(webview_->add_NavigationStarting(
               Bind<ICoreWebView2NavigationStartingEventHandler>(
                   &OfficeSession::OnNavigationStarting)
                   .Get(),
               &token)) &&
           SUCCEEDED(webview_->add_FrameNavigationStarting(
               Bind<ICoreWebView2NavigationStartingEventHandler>(
                   &OfficeSession::OnFrameNavigationStarting)
                   .Get(),
               &token)) &&
           SUCCEEDED(webview_->add_NavigationCompleted(
               Bind<ICoreWebView2NavigationCompletedEventHandler>(
                   &OfficeSession::OnNavigationCompleted)
                   .Get(),
               &token)) &&
           SUCCEEDED(webview_->add_NewWindowRequested(
               Bind<ICoreWebView2NewWindowRequestedEventHandler>(
                   &OfficeSession::OnNewWindow)
                   .Get(),
               &token)) &&
           SUCCEEDED(webview_->add_LaunchingExternalUriScheme(
               Bind<ICoreWebView2LaunchingExternalUriSchemeEventHandler>(
                   &OfficeSession::OnExternalScheme)
                   .Get(),
               &token)) &&
           SUCCEEDED(webview_->add_PermissionRequested(
               Bind<ICoreWebView2PermissionRequestedEventHandler>(
                   &OfficeSession::OnPermission)
                   .Get(),
               &token)) &&
           SUCCEEDED(webview_->add_ProcessFailed(
               Bind<ICoreWebView2ProcessFailedEventHandler>(
                   &OfficeSession::OnProcessFailed)
                   .Get(),
               &token)) &&
           SUCCEEDED(webview_->add_WindowCloseRequested(
               Bind<ICoreWebView2WindowCloseRequestedEventHandler>(
                   &OfficeSession::OnPageClosed)
                   .Get(),
               &token));
  }

  // --- Browser events -------------------------------------------------------

  // Accepts nothing but the exact leaf that Dart has authenticated.
  void OnCertificateError(
      ICoreWebView2ServerCertificateErrorDetectedEventArgs* args) {
    args->put_Action(COREWEBVIEW2_SERVER_CERTIFICATE_ERROR_ACTION_CANCEL);

    COREWEBVIEW2_WEB_ERROR_STATUS status =
        COREWEBVIEW2_WEB_ERROR_STATUS_UNKNOWN;
    CoString uri;
    CoString pem;
    ComPtr<ICoreWebView2Certificate> certificate;
    if (SUCCEEDED(args->get_ErrorStatus(&status)) &&
        status == COREWEBVIEW2_WEB_ERROR_STATUS_CERTIFICATE_IS_INVALID &&
        SUCCEEDED(args->get_RequestUri(uri.Receive())) &&
        office::IsServerUri(request_, uri.Utf8()) &&
        SUCCEEDED(args->get_ServerCertificate(&certificate)) && certificate &&
        SUCCEEDED(certificate->ToPemEncoding(pem.Receive())) &&
        IsSameCertificate(pem.Get(), request_.leaf) &&
        SUCCEEDED(args->put_Action(
            COREWEBVIEW2_SERVER_CERTIFICATE_ERROR_ACTION_ALWAYS_ALLOW))) {
      leaf_seen_ = true;
    } else if (stage_ < Stage::kEditing) {
      Fail(L"certificate");
    }
  }

  void OnResourceRequested(ICoreWebView2WebResourceRequestedEventArgs* args) {
    ComPtr<ICoreWebView2WebResourceRequest> request;
    CoString uri;
    std::string address;
    if (SUCCEEDED(args->get_Request(&request)) && request &&
        SUCCEEDED(request->get_Uri(uri.Receive()))) {
      address = uri.Utf8();
    }
    if (address == request_.base.origin + "/office-launch") {
      // Fixed app-owned transfer document. Never send this request to Base.
      if (stage_ == Stage::kRoot && leaf_seen_ && !form_served_) {
        constexpr char html[] = "<!doctype html><meta name=referrer content=strict-origin><body></body>";
        ComPtr<IStream> stream;
        stream.Attach(SHCreateMemStream(reinterpret_cast<const BYTE*>(html),
                                       static_cast<UINT>(sizeof(html) - 1)));
        ComPtr<ICoreWebView2WebResourceResponse> local;
        const auto headers = WideAscii(
            "Content-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\n"
            "Content-Security-Policy: default-src 'none'; frame-ancestors 'none'; "
            "base-uri 'none'; form-action " + request_.editor.origin + "\r\n");
        if (stream && SUCCEEDED(environment_->CreateWebResourceResponse(
                stream.Get(), 200, L"OK", headers.c_str(), &local)) &&
            SUCCEEDED(args->put_Response(local.Get()))) {
          form_served_ = true;
          return;
        }
      }
      Fail(L"transfer");
    } else if (office::IsResourceAllowed(request_, address)) {
      if (stage_ >= Stage::kEditing ||
          address != request_.editor.origin + "/start" ||
          HasExpectedOrigin(request.Get())) {
        ServeAsset(args, request.Get(), address);
        return;
      }
      Fail(L"origin");
    }
    ComPtr<ICoreWebView2WebResourceResponse> blocked;
    if (FAILED(environment_->CreateWebResourceResponse(
            nullptr, 403, L"Blocked", L"", &blocked)) ||
        FAILED(args->put_Response(blocked.Get()))) {
      Fail(L"filter");
    }
  }

  // Answers a request for a preloaded script. Whatever does not fit goes to the
  // server as before, so a missing script never fails the document.
  void ServeAsset(ICoreWebView2WebResourceRequestedEventArgs* args,
                  ICoreWebView2WebResourceRequest* request,
                  const std::string& address) {
    // Not before the browser has verified the server and opened the editor.
    if (!leaf_seen_ ||
        (stage_ != Stage::kStarting && stage_ != Stage::kEditing &&
         stage_ != Stage::kSaving)) {
      return;
    }
    COREWEBVIEW2_WEB_RESOURCE_CONTEXT context{};
    CoString method;
    if (FAILED(args->get_ResourceContext(&context)) ||
        context != COREWEBVIEW2_WEB_RESOURCE_CONTEXT_SCRIPT ||
        FAILED(request->get_Method(method.Receive()))) return;
    const auto body = assets_->Find(request_, method.Utf8(), address);
    ComPtr<ICoreWebView2HttpRequestHeaders> headers;
    if (!body || FAILED(request->get_Headers(&headers)) || !headers) return;
    for (const auto* name : {L"Range", L"Authorization", L"Upgrade", L"If-Range",
                             L"If-None-Match", L"If-Modified-Since", L"If-Match",
                             L"If-Unmodified-Since", L"Cache-Control", L"Pragma"}) {
      BOOL present = TRUE;
      if (FAILED(headers->Contains(name, &present)) || present) return;
    }
    // The stream has a copy of its own, so a reset cannot pull it away.
    ComPtr<IStream> stream;
    stream.Attach(::SHCreateMemStream(
        reinterpret_cast<const BYTE*>(body->data()),
        static_cast<UINT>(body->size())));
    ComPtr<ICoreWebView2WebResourceResponse> response;
    if (stream &&
        SUCCEEDED(environment_->CreateWebResourceResponse(
            stream.Get(), 200, L"OK",
            L"Content-Type: application/javascript; charset=utf-8\r\n"
            L"Cache-Control: no-store\r\n"
            L"X-Content-Type-Options: nosniff\r\n",
            &response))) {
      if (SUCCEEDED(args->put_Response(response.Get()))) {
        ::OutputDebugStringW(L"perimetr/office script-cache-hit\n");
      }
    }
  }

  // The runtime may not expose Origin here at all. Then the server's own check
  // is what remains; a visible wrong value is never sent.
  bool HasExpectedOrigin(ICoreWebView2WebResourceRequest* request) {
    ComPtr<ICoreWebView2HttpRequestHeaders> headers;
    BOOL present = FALSE;
    if (FAILED(request->get_Headers(&headers)) || !headers ||
        FAILED(headers->Contains(L"Origin", &present)) || !present) {
      return true;
    }
    CoString value;
    return SUCCEEDED(headers->GetHeader(L"Origin", value.Receive())) &&
           value.Utf8() == request_.base.origin;
  }

  void OnNavigationStarting(ICoreWebView2NavigationStartingEventArgs* args) {
    CoString uri;
    UINT64 id = 0;
    args->get_NavigationId(&id);
    const std::string address = SUCCEEDED(args->get_Uri(uri.Receive()))
                                    ? uri.Utf8()
                                    : std::string();
    if (!office::IsTopLevelAllowed(request_, stage_, address)) {
      args->put_Cancel(TRUE);
      if (office::IsBackLink(request_, stage_, address)) {
        ::PostMessageW(window_, WM_CLOSE, 0, 0);
        return;
      }
      // A redirect of the page being opened. Other attempts to leave are
      // simply ignored.
      if (stage_ < Stage::kEditing && id == navigation_) {
        Fail(L"redirect");
      }
      return;
    }
    if (stage_ == Stage::kSubmitted) {
      ::KillTimer(window_, kSubmitTimer);
      stage_ = Stage::kStarting;
    } else if (stage_ == Stage::kClosing && address != "about:blank") {
      stage_ = Stage::kEditing;  // The user chose to stay on the page.
    }
    navigation_ = id;
    address_ = address;
  }

  void OnFrameNavigationStarting(
      ICoreWebView2NavigationStartingEventArgs* args) {
    CoString uri;
    if (FAILED(args->get_Uri(uri.Receive())) ||
        !office::IsResourceAllowed(request_, uri.Utf8())) {
      args->put_Cancel(TRUE);
    }
  }

  void OnNavigationCompleted(ICoreWebView2NavigationCompletedEventArgs* args) {
    UINT64 id = 0;
    if (FAILED(args->get_NavigationId(&id)) || id != navigation_) {
      return;
    }
    BOOL success = FALSE;
    args->get_IsSuccess(&success);
    int status = 0;
    ComPtr<ICoreWebView2NavigationCompletedEventArgs2> details;
    if (SUCCEEDED(args->QueryInterface(IID_PPV_ARGS(&details)))) {
      details->get_HttpStatusCode(&status);
    }

    switch (stage_) {
      case Stage::kHealth:
        if (!leaf_seen_ || !success || status != 200) {
          Fail(L"base certificate or health");
          break;
        }
        stage_ = Stage::kRoot;
        navigation_ = 0;
        if (FAILED(webview_->Navigate(
                WideAscii(request_.base.origin + "/office-launch").c_str()))) {
          Fail(L"transfer");
        }
        break;
      case Stage::kRoot:
        if (!success || status != 200 || !form_served_) {
          Fail(L"transfer");
        } else {
          SubmitForm();
        }
        break;
      case Stage::kStarting:
        if (!success || status < 200 || status > 299) {
          start_refused_ =
              office::IsStartRefused(request_, stage_, status, address_);
          Fail(L"start");
        } else {
          ::KillTimer(window_, kOpenTimer);
          stage_ = Stage::kEditing;
        }
        break;
      case Stage::kClosing:
        if (success) {
          ::PostMessageW(window_, kFinishMessage, TRUE, 0);
        } else {
          stage_ = Stage::kEditing;  // The user chose to stay on the page.
        }
        break;
      default:
        break;
    }
  }

  void SubmitForm() {
    stage_ = Stage::kSubmitted;
    navigation_ = 0;
    // A page policy may block the form silently, so its navigation is awaited.
    ::SetTimer(window_, kSubmitTimer, kSubmitTimeoutMs, nullptr);
    const std::weak_ptr<OfficeSession> weak = weak_from_this();
    const HRESULT status = webview_->ExecuteScript(
        WideAscii(office::StartScript(request_)).c_str(),
        Callback<ICoreWebView2ExecuteScriptCompletedHandler>(
            [weak](HRESULT result, LPCWSTR json) -> HRESULT {
              const auto self = weak.lock();
              if (self && !self->finished_ &&
                  self->stage_ == Stage::kSubmitted &&
                  (FAILED(result) || json == nullptr ||
                   std::wcscmp(json, L"true") != 0)) {
                self->Fail(L"form");
              }
              return S_OK;
            })
            .Get());
    if (FAILED(status)) {
      Fail(L"script");
    }
  }

  void OnNewWindow(ICoreWebView2NewWindowRequestedEventArgs* args) {
    args->put_Handled(TRUE);
  }

  void OnExternalScheme(
      ICoreWebView2LaunchingExternalUriSchemeEventArgs* args) {
    args->put_Cancel(TRUE);
  }

  // Paste from the editor menu and repeated downloads keep the standard
  // prompt; camera, microphone, location and the rest are refused.
  void OnPermission(ICoreWebView2PermissionRequestedEventArgs* args) {
    COREWEBVIEW2_PERMISSION_KIND kind =
        COREWEBVIEW2_PERMISSION_KIND_UNKNOWN_PERMISSION;
    CoString uri;
    if (SUCCEEDED(args->get_PermissionKind(&kind)) &&
        (kind == COREWEBVIEW2_PERMISSION_KIND_CLIPBOARD_READ ||
         kind == COREWEBVIEW2_PERMISSION_KIND_MULTIPLE_AUTOMATIC_DOWNLOADS) &&
        SUCCEEDED(args->get_Uri(uri.Receive())) &&
        office::IsServerUri(request_, uri.Utf8())) {
      return;
    }
    args->put_State(COREWEBVIEW2_PERMISSION_STATE_DENY);
  }

  // The browser restarts its other helper processes by itself.
  void OnProcessFailed(ICoreWebView2ProcessFailedEventArgs* args) {
    COREWEBVIEW2_PROCESS_FAILED_KIND kind =
        COREWEBVIEW2_PROCESS_FAILED_KIND_BROWSER_PROCESS_EXITED;
    args->get_ProcessFailedKind(&kind);
    if (kind == COREWEBVIEW2_PROCESS_FAILED_KIND_BROWSER_PROCESS_EXITED ||
        kind == COREWEBVIEW2_PROCESS_FAILED_KIND_RENDER_PROCESS_EXITED) {
      Fail(L"browser process");
    }
  }

  void OnPageClosed(IUnknown*) {
    if (stage_ == Stage::kEditing || stage_ == Stage::kSaving ||
        stage_ == Stage::kClosing) {
      ::PostMessageW(window_, kFinishMessage, TRUE, 0);
    }
  }

  const HWND owner_;
  const office::Request request_;
  const std::wstring title_;
  const std::shared_ptr<const OfficeAssets> assets_;
  Done done_;

  HWND window_ = nullptr;
  std::shared_ptr<SessionFolder> folder_;
  ComPtr<ICoreWebView2Environment> environment_;
  ComPtr<ICoreWebView2Controller> controller_;
  ComPtr<ICoreWebView2_22> webview_;

  Stage stage_ = Stage::kCreating;
  UINT64 navigation_ = 0;  // The one whose completion matters.
  std::string address_;    // Where it went last, after any redirects.
  bool start_refused_ = false;
  bool close_answered_ = false;  // See OnCloseRequest.
  unsigned save_turn_ = 0;       // Makes late script results harmless.
  ULONGLONG save_started_ = 0;
  bool asking_ = false;
  bool close_wanted_ = false;  // False if only Windows asked for the save.
  bool quit_ = false;          // The application closes after the editor.
  bool session_end_ = false;
  bool leaf_seen_ = false;
  bool form_served_ = false;
  bool finished_ = false;
};

namespace {

const std::string* FindString(const flutter::EncodableMap& map,
                              const char* key) {
  const auto found = map.find(flutter::EncodableValue(std::string(key)));
  return found == map.end() ? nullptr
                            : std::get_if<std::string>(&found->second);
}

void ReplyFailure(flutter::MethodResult<flutter::EncodableValue>& result,
                  office::Outcome outcome = office::Outcome::kFailed) {
  // "Could not open the editor", in Russian. Never carries details.
  result.Error(office::ErrorCode(outcome),
               u8"\u041D\u0435 \u0443\u0434\u0430\u043B\u043E\u0441\u044C "
               u8"\u043E\u0442\u043A\u0440\u044B\u0442\u044C "
               u8"\u0440\u0435\u0434\u0430\u043A\u0442\u043E\u0440");
}

}  // namespace

OfficeBridge::OfficeBridge(flutter::BinaryMessenger* messenger, HWND owner)
    : owner_(owner),
      channel_(
          std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
              messenger,
              "perimetr/office",
              &flutter::StandardMethodCodec::GetInstance())),
      assets_(std::make_shared<OfficeAssets>()) {
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<Result> result) {
        if (call.method_name() == "open") {
          Open(call.arguments(), std::move(result));
        } else if (call.method_name() == "warm") {
          Warm(call.arguments(), *result);
        } else if (call.method_name() == "reset") {
          assets_->Reset();
          result->Success(flutter::EncodableValue(true));
        } else {
          result->NotImplemented();
        }
      });
}

OfficeBridge::~OfficeBridge() {
  channel_->SetMethodCallHandler(nullptr);
  assets_->Reset();
  if (const auto session = session_) {
    session->Shutdown();
  }
}

bool OfficeBridge::DeferClose() {
  const auto session = session_;
  if (!session) {
    return false;
  }
  session->RequestClose(true);
  return true;
}

bool OfficeBridge::BlockSessionEnd() {
  const auto session = session_;
  return session && session->BlockSessionEnd();
}

void OfficeBridge::OnSessionEnd(bool ending) {
  if (const auto session = session_) {
    session->OnSessionEnd(ending);
  }
}

void OfficeBridge::Warm(const flutter::EncodableValue* arguments,
                        Result& result) {
  const auto* map = arguments == nullptr
                        ? nullptr
                        : std::get_if<flutter::EncodableMap>(arguments);
  if (map == nullptr || map->size() != 3) {
    ReplyFailure(result);
    return;
  }
  const std::string* base = FindString(*map, "base");
  const std::string* origin = FindString(*map, "origin");
  const std::string* leaf = FindString(*map, "leaf");
  if (!base || !origin || !leaf) {
    ReplyFailure(result);
    return;
  }
  const auto scope = office::ParseAssetScope(*base, *origin, *leaf);
  if (!scope || !assets_->Warm(*scope)) {
    ReplyFailure(result);
    return;
  }
  result.Success(flutter::EncodableValue(true));
}

void OfficeBridge::Open(const flutter::EncodableValue* arguments,
                        std::shared_ptr<Result> result) {
  const auto* map = arguments == nullptr
                        ? nullptr
                        : std::get_if<flutter::EncodableMap>(arguments);
  if (session_ || map == nullptr || map->size() != 5) {
    ReplyFailure(*result);
    return;
  }
  const std::string* base = FindString(*map, "base");
  const std::string* origin = FindString(*map, "origin");
  const std::string* cap = FindString(*map, "cap");
  const std::string* title = FindString(*map, "title");
  const std::string* leaf = FindString(*map, "leaf");
  if (!base || !origin || !cap || !title || !leaf) {
    ReplyFailure(*result);
    return;
  }
  auto request = office::ParseRequest(*base, *origin, *cap, *leaf);
  const auto wide_title = Utf16FromUtf8(*title);
  if (!request || !wide_title) {
    ReplyFailure(*result);
    return;
  }

  session_ = std::make_shared<OfficeSession>(
      owner_, std::move(*request), office::CleanTitle(*wide_title), assets_,
      [this, result](office::Outcome outcome, bool quit) {
        session_.reset();
        if (quit) {
          ::PostMessageW(owner_, WM_CLOSE, 0, 0);
        }
        if (outcome == office::Outcome::kClosed) {
          result->Success(flutter::EncodableValue(true));
        } else {
          ReplyFailure(*result, outcome);
        }
      });
  // The session may end, and clear session_, before Start returns.
  const auto session = session_;
  session->Start();
}