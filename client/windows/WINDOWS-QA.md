# Windows QA: ONLYOFFICE window

The runner serves `perimetr/office`, method `open`. The editor runs in WebView2
inside a modal window owned by the Flutter window. Only the portable policy test ran on Linux, not the Windows application.

## Dependencies

- **WebView2 SDK 1.0.2903.40**, pinned in `webview2.cmake`. The build downloads
  nothing. Get `Microsoft.Web.WebView2` of exactly this version from nuget.org,
  check it with `dotnet nuget verify <file>`, then either save it as
  `windows/third_party/microsoft.web.webview2.1.0.2903.40.nupkg` or set
  `PERIMETR_WEBVIEW2_NUPKG` to its path.
- NuGet SHA-256: `ef128016dd1e51c59178c827ed5b8aa3322c57afa8675d930f8109505542ad74`. Verify the package signature separately.
- **WebView2 Runtime 131 or newer** on the test machine. The loader is static,
  so no extra DLL is shipped.

## Contract

- Exactly five string arguments: `base`, `origin`, `cap`, `title`, `leaf`.
  Loopback, public addresses, ports below 1024 and a trailing slash are refused.
- The leaf must be currently valid and have the server's **IP address in its
  SAN**. A certificate with only a DNS name is refused, even though Dart can
  accept one through the profile's `host`.
- The private CA must **not** be installed in Windows. The leaf is compared in
  the certificate error callback; without that callback the open fails.
- Returns `true` when the window is closed, otherwise the error `OFFICE` with a
  fixed text. A 403 from the server on `POST /start` gives `OFFICE_START_REFUSED`
  instead, as on macOS: Dart retries only on that code. The failed step is visible only in the debugger output (DebugView)
  as `perimetr/office failed: <step>`, without addresses or the capability.

## Regression check

Covers argument validation and URL rules; needs neither Flutter nor WebView2.

    cmake -S windows/test -B build/office_policy_test
    cmake --build build/office_policy_test --config Release
    ctest --test-dir build/office_policy_test -C Release --output-on-failure

## Still to verify on Windows

1. Debug and Release builds.
2. The server sees `POST /start` once, with `Origin` equal to `base`.
3. `/health` verifies Base. The isolated local `/office-launch` form must not reach Base.
4. A different leaf on either port, or an expired one, fails the open. On the
   `origin` port the capability must not reach the server.
5. Editing, co-editing over WebSocket, clipboard, fonts, printing and
   "Download as". Downloads use the standard Edge UI and folder.
6. Links to other sites, new windows and `mailto:` do nothing; a packet capture
   shows no connections to other hosts.
7. Closing: during loading, with unsaved changes (stay and leave), by a second
   click while the page hangs, and by ending the application.
8. The main window is blocked while the editor is open and gets focus back.
   Check moving between monitors with different scaling.
9. No `%TEMP%\perimetr-office-*` folder remains. One left by a crash or a quick
   exit is removed at the next open.

## Known limits

- WebSocket may bypass the WebView2 request filter. Other hosts are then blocked
  by the resolver rule, but other ports on the server's address are not. WebRTC
  is not restricted separately.
- If a CA trusted by Windows issued a different certificate for the `origin`
  port only, no callback would fire there and the difference would be missed.
- `perimetr/files` never replaces an existing file when saving, as on macOS. Use the shared Flutter client from the QA integration tree, with an employee session supplied by the supervised launcher.