import Cocoa
import FlutterMacOS
@preconcurrency import Security
import WebKit

class MainFlutterWindow: NSWindow {
  private var offline: FlutterMethodChannel?
  private var files: FlutterMethodChannel?
  private var office: FlutterMethodChannel?
  private var officeSheet: OfficeSheet?
  private let memory = OfficeVault()
  private var disk: OfficeVault?
  private var vault: OfficeVault { usingDisk ? disk! : memory }
  private var usingDisk = false
  private var diskID: UUID?
  private var qa: Bool { ProcessInfo.processInfo.environment["PERIMETR_AB45"] == "1" }
  @available(macOS 14.0, *) private func drop(_ id: UUID, _ reply: @escaping FlutterResult, _ n: Int = 0) {
    WKWebsiteDataStore.remove(forIdentifier: id) { [weak self] error in
      if error != nil && n < 8 {
        DispatchQueue.main.asyncAfter(deadline: .now()+0.5) { self?.drop(id,reply,n+1) }
      } else {
        if error == nil { UserDefaults.standard.removeObject(forKey: "ab45profile") }
        reply(error == nil)
      }
    }
  }
  private var showing = false
  override func awakeFromNib() {
    let controller = FlutterViewController()
    contentViewController = controller
    setContentSize(NSSize(width: 1080, height: 700))
    minSize = NSSize(width: 740, height: 540)
    center()
    title = "Периметр Облако · Тестовая сборка"
    RegisterGeneratedPlugins(registry: controller)
    super.awakeFromNib()
    files = FlutterMethodChannel(name: "perimetr/files", binaryMessenger: controller.engine.binaryMessenger)
    files?.setMethodCallHandler { [weak self] call, reply in
      let failure = FlutterError(code: "FILE", message: "Не удалось обработать файл", details: nil)
      guard let window = self, !window.showing else { reply(failure); return }
      let limit = 128 * 1024 * 1024 // maxFileBytes in core.dart
      let tooLarge = FlutterError(code: "too_large", message: "Файл слишком большой", details: nil)
      switch call.method {
      case "pick":
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Загрузить"
        window.showing = true
        panel.beginSheetModal(for: window) { answer in
          window.showing = false
          guard answer == .OK, let url = panel.url else { reply(nil); return }
          let active = url.startAccessingSecurityScopedResource()
          defer { if active { url.stopAccessingSecurityScopedResource() } }
          do {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize else { reply(failure); return }
            guard size <= limit else { reply(tooLarge); return }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let bytes = try file.read(upToCount: limit + 1) ?? Data()
            guard bytes.count == size else { reply(failure); return }
            reply(["name": url.lastPathComponent, "data": FlutterStandardTypedData(bytes: bytes)])
          } catch { reply(failure) }
        }
      case "save":
        guard let args = call.arguments as? [String:Any], let name = args["name"] as? String,
              !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains(":"),
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              let data = args["data"] as? FlutterStandardTypedData, data.data.count <= limit else { reply(failure); return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.prompt = "Сохранить"
        window.showing = true
        panel.beginSheetModal(for: window) { answer in
          window.showing = false
          guard answer == .OK, let url = panel.url else { reply(false); return }
          let active = url.startAccessingSecurityScopedResource()
          defer { if active { url.stopAccessingSecurityScopedResource() } }
          do { try data.data.write(to: url, options: .withoutOverwriting); reply(true) }
          catch CocoaError.fileWriteFileExists {
            reply(FlutterError(code: "exists", message: "Файл уже существует", details: nil))
          } catch { reply(failure) }
        }
      default: reply(FlutterMethodNotImplemented)
      }
    }
    offline = FlutterMethodChannel(name: "perimetr/offline", binaryMessenger: controller.engine.binaryMessenger)
    offline?.setMethodCallHandler { call, reply in
      guard call.method == "reveal" else { reply(FlutterMethodNotImplemented); return }
      let root = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Perimetr/Offline")
      let error = FlutterError(code: "OFFLINE", message: "Не удалось показать папку", details: nil)
      guard let path = call.arguments as? String, path.hasPrefix(root.path + "/") else { reply(error); return }
      let folder = URL(fileURLWithPath: path, isDirectory: true)
      let parts = Array(folder.pathComponents.dropFirst(root.pathComponents.count))
      guard parts.count >= 2, parts[1] == "files", parts[0].range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil,
            folder.standardizedFileURL.path == path, folder.resolvingSymlinksInPath().path == path,
            (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { reply(error); return }
      NSWorkspace.shared.activateFileViewerSelecting([folder]); reply(nil)
    }
    office = FlutterMethodChannel(name: "perimetr/office", binaryMessenger: controller.engine.binaryMessenger)
    office?.setMethodCallHandler { [weak self] call, reply in
      guard let window = self else { reply(FlutterMethodNotImplemented); return }
      // Flutter вызывает обработчики каналов в главном потоке.
      MainActor.assumeIsolated { window.handleOffice(call, reply) }
    }
    // Первый кадр приложения не ждёт запуска процессов WebKit.
    DispatchQueue.main.async { [weak self] in self?.vault.ignite() }
  }

  private func handleOffice(_ call: FlutterMethodCall, _ reply: @escaping FlutterResult) {
    switch call.method {
    case "abInit":
      guard qa, #available(macOS 14.0, *), disk == nil, !showing else { reply(false);return }
      if let raw = UserDefaults.standard.string(forKey: "ab45profile"), let id = UUID(uuidString: raw) {
        drop(id,reply)
      } else { reply(true) }
    case "abPick":
      guard qa, #available(macOS 14.0, *), !showing, let choice = call.arguments as? Bool else { reply(false);return }
      if choice && disk == nil {
        let id = UUID()
        diskID = id
        UserDefaults.standard.set(id.uuidString, forKey: "ab45profile")
        UserDefaults.standard.synchronize()
        disk = OfficeVault()
        disk?.configure(id)
      }
      usingDisk = choice
      reply(vault.persistent == choice)
    case "abReady":
      reply(qa && vault.prepared)
    case "abEnd":
      guard qa, !showing, #available(macOS 14.0, *) else {reply(false);return}
      usingDisk = false
      memory.reset(); disk?.reset();disk = nil
      guard let id = diskID else { reply(true); return }
      diskID = nil
      DispatchQueue.main.asyncAfter(deadline:.now()+0.6) { [weak self] in self?.drop(id,reply) }
    case "open":
      openOffice(call.arguments, reply)
    case "warm":
      guard let args = call.arguments as? [String: String], Set(args.keys) == ["base", "origin", "leaf"],
            let server = OfficeServer(args) else {
        reply(FlutterError(code: "OFFICE", message: "Некорректные параметры редактора", details: nil))
        return
      }
      reply(vault.warm(server))
    case "reset":
      officeSheet?.revoke()
      usingDisk = false; memory.reset();disk?.reset();disk = nil
      reply(nil)
    default:
      reply(FlutterMethodNotImplemented)
    }
  }

  func deferQuitForOffice() -> Bool {
    guard let editor = officeSheet else { return false }
    editor.requestQuit()
    return true
  }

  private func openOffice(_ arguments: Any?, _ reply: @escaping FlutterResult) {
    let started = DispatchTime.now().uptimeNanoseconds
    guard !showing, attachedSheet == nil else {
      reply(FlutterError(code: "OFFICE_BUSY", message: "Сначала закройте уже открытое окно", details: nil))
      return
    }
    guard let target = OfficeTarget(arguments) else {
      reply(FlutterError(code: "OFFICE", message: "Некорректные параметры редактора", details: nil))
      return
    }
    showing = true
    vault.acquire(target.server) { [weak self] slot in
      self?.showing = slot != nil
      guard let window = self, let slot = slot else {
        // Выход из учётной записи во время открытия: старый код доступа не используем.
        reply(FlutterError(code: "OFFICE", message: "Сеанс завершён", details: nil))
        return
      }
      if window.qa {
        let ms = (DispatchTime.now().uptimeNanoseconds - started)/1_000_000
        let line = "AB45 disk=\(slot.data.isPersistent ? 1 : 0) warm=\(slot.prepared == nil ? 0 : 1) acquire=\(ms)\n"
        FileHandle.standardError.write(Data(line.utf8))
      }
      window.present(target, slot, started, reply)
    }
  }

  private func present(_ target: OfficeTarget, _ slot: OfficeSlot, _ started: UInt64,
                       _ reply: @escaping FlutterResult) {
    let size = NSSize(width: max(frame.width - 48, 700), height: max(frame.height - 48, 480))
    let editor = OfficeSheet(target, vault: vault, slot: slot, started: started, size: size)
    officeSheet = editor
    beginSheet(editor.window) { _ in
      self.officeSheet = nil
      self.showing = false
      if editor.startRefused {
        reply(FlutterError(code: "OFFICE_START_REFUSED", message: "Не удалось начать сеанс", details: nil))
      } else {
        reply(editor.opened)
      }
      if editor.quitAfter { DispatchQueue.main.async { NSApp.terminate(nil) } }
    }
    editor.start()
  }
}

/// Проверенные параметры открытия. Значения не попадают в ошибки и журналы.
private struct OfficeTarget {
  let server: OfficeServer
  let cap: String
  let title: String

  init?(_ arguments: Any?) {
    guard let args = arguments as? [String: Any], let server = OfficeServer(args),
          let cap = args["cap"] as? String, cap.utf8.count == 43,
          cap.range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil,
          let title = args["title"] as? String, !title.isEmpty, title.utf8.count <= 255,
          title.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
    self.server = server
    self.cap = cap
    self.title = title
  }
}

/// Проверенный сервер: пара адресов и закреплённый сертификат, без данных пользователя.
private struct OfficeServer: Equatable {
  let ip: String
  let basePort: Int
  let officePort: Int
  let leaf: SecCertificate
  private let der: Data

  var base: String { "https://\(ip):\(basePort)" }
  var origin: String { "https://\(ip):\(officePort)" }

  static func == (a: OfficeServer, b: OfficeServer) -> Bool {
    a.ip == b.ip && a.basePort == b.basePort && a.officePort == b.officePort && a.der == b.der
  }

  init?(_ args: [String: Any]) {
    guard let base = OfficeServer.endpoint(args["base"]),
          let office = OfficeServer.endpoint(args["origin"]),
          base.ip == office.ip, base.port != office.port,
          let encoded = args["leaf"] as? String, encoded.utf8.count <= 32 * 1024,
          let der = Data(base64Encoded: encoded),
          let leaf = SecCertificateCreateWithData(nil, der as CFData),
          SecCertificateCopyData(leaf) as Data == der else { return nil }
    ip = base.ip
    basePort = base.port
    officePort = office.port
    self.leaf = leaf
    self.der = der
  }

  /// Только каноничный вид https://частный-IPv4:порт, без пути и учётных данных.
  private static func endpoint(_ value: Any?) -> (ip: String, port: Int)? {
    guard let text = value as? String, text.hasPrefix("https://") else { return nil }
    let parts = text.dropFirst(8).split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 2, let port = Int(parts[1]), String(port) == parts[1],
          (1024...65535).contains(port) else { return nil }
    let labels = parts[0].split(separator: ".", omittingEmptySubsequences: false)
    let octets = labels.compactMap { label -> Int? in
      guard let number = Int(label), (0...255).contains(number), String(number) == label else { return nil }
      return number
    }
    guard labels.count == 4, octets.count == 4,
          octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1]))
            || (octets[0] == 192 && octets[1] == 168) else { return nil }
    return (String(parts[0]), port)
  }

  func isBase(_ url: URL) -> Bool { matches(url, basePort) }
  func isOffice(_ url: URL) -> Bool { matches(url, officePort) }
  func isDrive(_ url: URL) -> Bool { isBase(url) && url.path == "/drive" }

  private func matches(_ url: URL, _ port: Int) -> Bool {
    url.scheme == "https" && url.host == ip && url.port == port && url.user == nil && url.password == nil
  }

  /// Запрещает всё, кроме узла редактора и двух адресов приложения.
  func contentRules(warmPaths: [String]? = nil) -> String? {
    let host = ip.replacingOccurrences(of: ".", with: "\\.")
    let block: [String: Any] = ["trigger": ["url-filter": ".*"], "action": ["type": "block"]]
    func allow(_ filter: String, _ types: [String]? = nil) -> [String: Any] {
      var trigger: [String: Any] = ["url-filter": filter, "url-filter-is-case-sensitive": true]
      if let types = types { trigger["resource-type"] = types }
      return ["trigger": trigger, "action": ["type": "ignore-previous-rules"]]
    }
    if let paths = warmPaths {
      let root = "^https://\(host):\(officePort)/"
      let version = "[0-9]+[.][0-9]+[.][0-9]+-[0-9a-f]+"
      let limited = [block, allow(root + "office-warm$", ["document"]), allow(root + "office-assets$")]
        + paths.map { allow(root + version + $0.replacingOccurrences(of: ".", with: "[.]") + "$") }
      guard let data = try? JSONSerialization.data(withJSONObject: limited) else { return nil }
      return String(data: data, encoding: .utf8)
    }
    let rules = [
      block,
      allow("^https://\(host):\(officePort)/"),
      allow("^wss://\(host):\(officePort)/"),
      allow("^blob:https://\(host):\(officePort)/"),
      allow("^data:"),
      allow("^about:"),
      allow("^https://\(host):\(basePort)/health$", ["document"]),
      // Сам переход всегда отменяет делегат: это сигнал закрыть редактор.
      allow("^https://\(host):\(basePort)/drive", ["document", "popup"]),
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: rules) else { return nil }
    return String(data: data, encoding: .utf8)
  }
}

/// Точное совпадение сертификата, срок действия и имя узла. Доверие задаётся
/// только этому объекту SecTrust, системные настройки не меняются.
private func officeTrusts(_ trust: SecTrust, leaf: SecCertificate, host: String) -> Bool {
  guard SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
        let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let presented = chain.first,
        SecCertificateCopyData(presented) as Data == SecCertificateCopyData(leaf) as Data,
        SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString)) == errSecSuccess,
        SecTrustSetAnchorCertificates(trust, [leaf] as CFArray) == errSecSuccess,
        SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else { return false }
  return SecTrustEvaluateWithError(trust, nil)
}

/// Общая проверка TLS для редактора и прогрева.
@MainActor
private func officeAnswer(_ challenge: URLAuthenticationChallenge, _ server: OfficeServer, ports: [Int],
                          _ completionHandler: @escaping @MainActor @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void,
                          refused: @escaping @MainActor @Sendable () -> Void) {
  let space = challenge.protectionSpace
  guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust else {
    completionHandler(.rejectProtectionSpace, nil)
    return
  }
  guard space.host == server.ip, ports.contains(space.port), let trust = space.serverTrust else {
    completionHandler(.cancelAuthenticationChallenge, nil)
    return
  }
  let leaf = server.leaf
  let host = server.ip
  DispatchQueue.global(qos: .userInitiated).async {
    let trusted = officeTrusts(trust, leaf: leaf, host: host)
    DispatchQueue.main.async {
      if trusted {
        completionHandler(.useCredential, URLCredential(trust: trust))
      } else {
        completionHandler(.cancelAuthenticationChallenge, nil)
        refused()
      }
    }
  }
}

/// Хранилище данных WebKit в памяти. Одновременно им пользуется одно окно.
@MainActor
private final class OfficeSlot {
  enum State { case idle, leased, draining }

  var data = WKWebsiteDataStore.nonPersistent()
  var server: OfficeServer?
  var state = State.idle
  /// Ещё ни одна страница сервера не работала с этим хранилищем.
  var pristine = true
  var prepareAfterDrain = false
  var prepared: WKWebView?
  weak var view: WKWebView?
  /// Ожидающее открытие; получает ответ ровно один раз.
  var waiter: (@MainActor (Bool) -> Void)?
  var asks = 0

  init(_ server: OfficeServer? = nil) { self.server = server }

  func answer(_ usable: Bool) {
    let waiting = waiter
    waiter = nil
    waiting?(usable)
  }
}

/// Хранилище одного входа на одном сервере. Между окнами сохраняется только
/// кэш открытых файлов; куки и всё состояние страниц удаляются. Если очистка
/// не подтверждена, хранилище заменяется новым.
@MainActor
private final class OfficeVault {
  private var slot = OfficeSlot() { didSet { starter = nil } }
  @available(macOS 14.0, *) func configure(_ id: UUID) { slot.data = WKWebsiteDataStore(forIdentifier:id);ignite() }
  var prepared: Bool { slot.state == .idle && slot.prepared != nil }
  var persistent: Bool { slot.data.isPersistent }
  private var starter: WKWebView?
  private var warmer: OfficeWarmer?
  private var lists: [String: WKContentRuleList] = [:]
  /// Меняется при выходе: поздние ответы прежнего сеанса отбрасываются.
  private var epoch = 0

  private static var privateTypes: Set<String> {
    WKWebsiteDataStore.allWebsiteDataTypes()
      .subtracting([WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeDiskCache])
  }

  /// Запускает процессы WebKit на пустой странице, без обращений к сети.
  func ignite() {
    guard starter == nil, slot.server == nil else { return }
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = slot.data
    let view = WKWebView(frame: .zero, configuration: configuration)
    view.loadHTMLString("<!doctype html>", baseURL: nil)
    starter = view
  }

  /// true — прогрев начат; false — он не нужен или хранилище занято.
  func warm(_ server: OfficeServer) -> Bool {
    guard warmer == nil, slot.state == .idle, slot.waiter == nil else { return false }
    bind(server)
    guard slot.prepared == nil else { return false }
    let used = slot
    used.state = .leased
    used.pristine = false
    let started = OfficeWarmer(server, used) { [weak self] complete in
      guard let self = self, self.slot === used else { return }
      if complete, let view = used.view {
        // Preloaded, inert HTML only. No document view is ever put back here.
        used.prepared = view
        used.view = nil
        self.warmer?.stop()
        self.warmer = nil
        used.state = .idle
      } else {
        self.endWarm()
      }
    }
    warmer = started
    rules(server, warmOnly: true) { [weak started] list in started?.start(list) }
    return true
  }

  private func endWarm() {
    guard let ended = warmer else { return }
    warmer = nil
    ended.stop()
    release(slot)
  }

  /// Отдаёт чистое хранилище. Прогрев прерывается, ожидание очистки ограничено.
  /// nil — за это время пользователь вышел.
  func acquire(_ server: OfficeServer, _ ready: @escaping @MainActor (OfficeSlot?) -> Void) {
    endWarm()
    bind(server)
    let wanted = slot
    let turn = epoch
    wanted.asks += 1
    let ask = wanted.asks
    wanted.waiter = { [weak self] usable in
      guard let self = self, turn == self.epoch else { ready(nil); return }
      if !usable { self.slot = OfficeSlot(server) }
      self.slot.state = .leased
      self.slot.pristine = false
      ready(self.slot)
    }
    if wanted.state == .idle { check(wanted) }
    guard wanted.waiter != nil else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
      if wanted.asks == ask { wanted.answer(false) }
    }
  }

  private func bind(_ server: OfficeServer) {
    if slot.server == nil {
      slot.server = server
    } else if slot.server != server {
      starter = nil
      slot = OfficeSlot(server)
    }
  }

  /// Последняя проверка перед повторным использованием.
  private func check(_ slot: OfficeSlot) {
    if slot.pristine { slot.answer(true); return }
    slot.data.httpCookieStore.getAllCookies { cookies in
      guard cookies.isEmpty else { slot.answer(false); return }
      slot.data.fetchDataRecords(ofTypes: OfficeVault.privateTypes) { records in
        slot.answer(records.isEmpty)
      }
    }
  }

  /// Вызывается при закрытии окна. Хранилище прежнего сеанса просто отпускается.
  func release(_ slot: OfficeSlot, prepareNext: Bool = false) {
    guard slot === self.slot else { return }
    slot.prepareAfterDrain = prepareNext
    slot.state = .draining
    drain(slot, 0)
  }

  /// Очистка начинается, только когда прежний WKWebView освобождён: иначе
  /// страница могла бы записать данные уже после неё.
  private func drain(_ slot: OfficeSlot, _ attempt: Int) {
    guard slot === self.slot else { return }
    guard slot.view != nil else {
      slot.data.httpCookieStore.getAllCookies { [weak self] cookies in self?.wipe(slot, cookies[...]) }
      return
    }
    guard attempt < 100 else {
      if slot.waiter != nil { slot.answer(false) } else { self.slot = OfficeSlot() }
      return
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in self?.drain(slot, attempt + 1) }
  }

  private func wipe(_ slot: OfficeSlot, _ cookies: ArraySlice<HTTPCookie>) {
    guard slot === self.slot else { return }
    if let cookie = cookies.first {
      slot.data.httpCookieStore.delete(cookie) { [weak self] in self?.wipe(slot, cookies.dropFirst()) }
      return
    }
    slot.data.removeData(ofTypes: OfficeVault.privateTypes, modifiedSince: .distantPast) { [weak self] in
      guard let self = self, slot === self.slot else { return }
      slot.state = .idle
      if slot.waiter != nil {
        self.check(slot)
      } else if slot.prepareAfterDrain, let server = slot.server {
        // Never re-enter on a failed preload or recycle a document view.
        slot.prepareAfterDrain = false
        let turn = self.epoch
        // A newly allocated store discards all 12 cached assets. Reuse only
        // the HTTP cache of the same login, never a document view. An open
        // arriving during verification supersedes this background work.
        let ask = slot.asks
        slot.data.httpCookieStore.getAllCookies { [weak self] remaining in
          guard let self = self, self.epoch == turn, self.slot === slot,
                slot.asks == ask, slot.state == .idle, slot.waiter == nil else { return }
          guard remaining.isEmpty else { self.slot = OfficeSlot(server); return }
          slot.data.fetchDataRecords(ofTypes: OfficeVault.privateTypes) { [weak self] records in
            guard let self = self, self.epoch == turn, self.slot === slot,
                  slot.asks == ask, slot.state == .idle, slot.waiter == nil else { return }
            guard records.isEmpty else { self.slot = OfficeSlot(server); return }
            _ = self.warm(server)
          }
        }
      }
    }
  }

  /// Список ограничений компилируется один раз для точной пары адресов.
  func rules(_ server: OfficeServer, warmOnly: Bool = false, _ ready: @escaping @MainActor (WKContentRuleList?) -> Void) {
    let name = (warmOnly ? "warm-" : "") + "perimetr-office-\(server.ip)-\(server.basePort)-\(server.officePort)"
    if let list = lists[name] { ready(list); return }
    guard let text = server.contentRules(warmPaths: warmOnly ? OfficeWarmer.scripts : nil), let store = WKContentRuleListStore.default() else {
      ready(nil)
      return
    }
    let turn = epoch
    store.compileContentRuleList(forIdentifier: name, encodedContentRuleList: text) { [weak self] list, _ in
      if let self = self, turn == self.epoch {
        self.lists[name] = list
      } else {
        store.removeContentRuleList(forIdentifier: name) { _ in }
        ready(nil)
        return
      }
      ready(list)
    }
  }

  /// Выход: новое хранилище, без кэша и правил прежнего сеанса.
  func reset() {
    epoch += 1
    starter = nil
    endWarm()
    let old = slot
    slot = OfficeSlot()
    old.answer(false)
    for name in lists.keys {
      WKContentRuleListStore.default()?.removeContentRuleList(forIdentifier: name) { _ in }
    }
    lists.removeAll()
    // Открытое окно закрывается обычным порядком и уносит своё хранилище с собой.
    guard old.state != .leased else { return }
    old.data.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {
      withExtendedLifetime(old) {}
    }
  }
}

/// Прогрев: пустая страница на адресе редактора заранее загружает его открытые
/// скрипты, не выполняя их. Документа, пользователя и кода доступа здесь нет.
@MainActor
private final class OfficeWarmer: NSObject, WKNavigationDelegate {
  static let scripts = [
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
  ]

  private let server: OfficeServer
  private let webView: WKWebView
  private var done: (@MainActor (Bool) -> Void)?
  private var page: String { server.origin + "/office-warm" }

  init(_ server: OfficeServer, _ slot: OfficeSlot, _ done: @escaping @MainActor (Bool) -> Void) {
    self.server = server
    self.done = done
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = slot.data
    configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
    webView = WKWebView(frame: .zero, configuration: configuration)
    slot.view = webView
    super.init()
    webView.navigationDelegate = self
  }

  func start(_ list: WKContentRuleList?) {
    guard done != nil else { return }
    // Без списка ограничений ничего не загружаем.
    guard let list = list, let url = URL(string: page) else { finish(false); return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.finish(false) }
    webView.configuration.userContentController.add(list)
    webView.loadSimulatedRequest(URLRequest(url: url), responseHTML: "<!doctype html><head></head><body></body>")
  }

  func stop() {
    done = nil
    webView.navigationDelegate = nil
    webView.stopLoading()
  }

  private func finish(_ complete: Bool) {
    let report = done
    done = nil
    report?(complete)
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    let script = """
      if (location.origin !== origin || !document.head) return 0;
      const response = await fetch(origin + '/office-assets', {
        cache: 'no-store', credentials: 'omit', redirect: 'error', mode: 'same-origin'
      });
      if (!response.ok) return 0;
      const entries = await response.json();
      if (!Array.isArray(entries) || !entries.length || entries.length > 32) return 0;
      const prefix = String(entries[0]).split('/')[1];
      if (!/^[0-9]{1,3}[.][0-9]{1,3}[.][0-9]{1,3}-[0-9a-f]{32}$/.test(prefix)) return 0;
      const targets = paths.map(p => '/' + prefix + p).filter(p => entries.includes(p));
      const loaded = await Promise.all(targets.map((path) => new Promise((resolve) => {
        const link = document.createElement('link');
        link.rel = 'preload';
        link.as = path.endsWith('.css') ? 'style' : path.endsWith('.wasm') ? 'fetch' : 'script';
        if (link.as === 'fetch') link.crossOrigin = 'anonymous';
        link.onload = () => resolve(true);
        link.onerror = () => resolve(false);
        link.href = origin + path;
        document.head.append(link);
      })));
      return loaded.filter(Boolean).length;
      """
    let arguments: [String: Any] = ["origin": server.origin, "paths": OfficeWarmer.scripts]
    webView.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .defaultClient) { [weak self] result in
      let count = (try? result.get()) as? Int ?? -1
      try? FileHandle.standardError.write(contentsOf: Data("PERF32 warm_count=\(count)\n".utf8))
      self?.finish(count == OfficeWarmer.scripts.count)
    }
  }

  @objc(webView:didReceiveAuthenticationChallenge:completionHandler:)
  func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
               completionHandler: @escaping @MainActor @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
    officeAnswer(challenge, server, ports: [server.officePort], completionHandler) { [weak self] in
      self?.finish(false)
    }
  }

  @objc(webView:decidePolicyForNavigationAction:decisionHandler:)
  func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
               decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
    let own = navigationAction.targetFrame?.isMainFrame == true
      && navigationAction.request.url?.absoluteString == page && !navigationAction.shouldPerformDownload
    decisionHandler(own ? .allow : .cancel)
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
    finish(false)
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    finish(false)
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    finish(false)
  }
}

@MainActor
private final class OfficeSheet: NSObject, WKNavigationDelegate, WKUIDelegate {
  private enum Phase { case health, form, page, ready }

  let window: NSWindow
  private let target: OfficeServer
  private var cap: String
  private let vault: OfficeVault
  private let slot: OfficeSlot
  private let started: UInt64
  private let webView: WKWebView
  private let cover = NSVisualEffectView()
  private let message = NSTextField(wrappingLabelWithString: "Открываем документ…")
  private let spinner = NSProgressIndicator()
  private var phase = Phase.health
  private var polling = false
  private var failed = false
  private(set) var startRefused = false
  var opened: Bool { phase == .ready && !failed && !crashed }
  private var crashed = false
  private var closing = false
  private var closeAttempt = 0
  /// Закрывалось всё приложение: после сохранения выход продолжается.
  private(set) var quitAfter = false
  private var finished = false

  init(_ document: OfficeTarget, vault: OfficeVault, slot: OfficeSlot, started: UInt64, size: NSSize) {
    target = document.server
    cap = document.cap
    self.vault = vault
    self.slot = slot
    self.started = started
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = slot.data
    configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
    if let prepared = slot.prepared {
      slot.prepared = nil
      webView = prepared
    } else {
      webView = WKWebView(frame: .zero, configuration: configuration)
    }
    slot.view = webView
    window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                      styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    super.init()
    window.isReleasedWhenClosed = false
    // Иначе AppKit отклоняет выход сам и applicationShouldTerminate не вызывается.
    window.preventsApplicationTerminationWhenModal = false
    window.minSize = NSSize(width: 640, height: 420)
    window.title = document.title
    webView.navigationDelegate = self
    webView.uiDelegate = self
    layout()
  }

  private func layout() {
    let back = NSButton(title: "‹ Назад к файлам", target: self, action: #selector(requestClose))
    back.bezelStyle = .rounded
    let name = NSTextField(labelWithString: window.title)
    name.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
    name.lineBreakMode = .byTruncatingMiddle
    name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    let bar = NSStackView(views: [back, name])
    bar.spacing = 12

    message.alignment = .center
    message.isSelectable = false
    spinner.style = .spinning
    spinner.startAnimation(nil)
    let status = NSStackView(views: [spinner, message])
    status.orientation = .vertical
    status.spacing = 12
    cover.material = .windowBackground
    cover.blendingMode = .withinWindow
    cover.state = .active
    cover.addSubview(status)

    guard let content = window.contentView else { return }
    for view in [bar, webView, cover] as [NSView] {
      view.translatesAutoresizingMaskIntoConstraints = false
      content.addSubview(view)
    }
    status.translatesAutoresizingMaskIntoConstraints = false
    var constraints = [
      bar.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
      bar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
      bar.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -12),
      status.centerXAnchor.constraint(equalTo: cover.centerXAnchor),
      status.centerYAnchor.constraint(equalTo: cover.centerYAnchor),
      status.widthAnchor.constraint(lessThanOrEqualToConstant: 460),
    ]
    for view in [webView, cover] as [NSView] {
      constraints += [
        view.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 8),
        view.leadingAnchor.constraint(equalTo: content.leadingAnchor),
        view.trailingAnchor.constraint(equalTo: content.trailingAnchor),
        view.bottomAnchor.constraint(equalTo: content.bottomAnchor),
      ]
    }
    NSLayoutConstraint.activate(constraints)
  }

  func start() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
      self?.fail("Редактор не ответил вовремя. Закройте окно и попробуйте ещё раз.")
    }
    guard let health = URL(string: target.base + "/health") else {
      fail("Не удалось подготовить защищённое окно редактора.")
      return
    }
    vault.rules(target) { [weak self] list in
      guard let self = self, !self.failed, !self.finished else { return }
      // Без списка ограничений ничего не загружаем.
      guard let list = list else {
        self.fail("Не удалось подготовить защищённое окно редактора.")
        return
      }
      self.webView.configuration.userContentController.removeAllContentRuleLists()
      self.webView.configuration.userContentController.add(list)
      self.webView.configuration.userContentController.addUserScript(WKUserScript(source:"performance.setResourceTimingBufferSize(4000)", injectionTime:.atDocumentStart,forMainFrameOnly:false))
      // Render only the fixed transfer form under Base's origin. The health
      // endpoint itself has a self-only form-action policy and is not HTML.
      let html = "<!doctype html><meta name=referrer content=strict-origin><body></body>"
      self.webView.loadSimulatedRequest(URLRequest(url: health), responseHTML: html)
    }
  }

  // MARK: Запуск и готовность

  /// Код доступа передаётся аргументом и уходит только в теле POST.
  private func submit() {
    let script = """
      if (location.origin !== base || !document.body) return false;
      const meta = document.createElement('meta');
      meta.name = 'referrer';
      meta.content = 'strict-origin';
      (document.head || document.documentElement).append(meta);
      const form = document.createElement('form');
      form.method = 'POST';
      form.action = action;
      const field = document.createElement('input');
      field.type = 'hidden';
      field.name = 'cap';
      field.value = cap;
      form.append(field);
      document.body.append(form);
      form.submit();
      return true;
      """
    let arguments = ["base": target.base, "action": target.origin + "/start", "cap": cap]
    cap = ""
    webView.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .defaultClient) { [weak self] result in
      // После ухода со страницы ответ может не прийти: важен только явный отказ.
      guard let self = self, self.phase == .form, (try? result.get()) as? Bool != true else { return }
      self.fail("Не удалось запустить редактор.")
    }
  }

  private func poll() {
    guard phase == .page, !failed, !finished else { return }
    let script = "document.body?.dataset.error != null ? 'error' : String(document.body?.dataset.ready || '')"
    webView.evaluateJavaScript(script, in: nil, in: .defaultClient) { [weak self] result in
      guard let self = self, self.phase == .page, !self.failed, !self.finished else { return }
      switch (try? result.get()) as? String {
      case "yes":
        self.phase = .ready
        self.reportTiming()
        self.spinner.stopAnimation(nil)
        self.cover.isHidden = true
        self.window.makeFirstResponder(self.webView)
        if ProcessInfo.processInfo.environment["PERIMETR_AB45"] == "1" {
          DispatchQueue.main.asyncAfter(deadline:.now()+1.1) { [weak self] in self?.requestClose() }
        }
      case "error":
        self.fail("Редактор не смог открыть документ. Закройте окно и попробуйте ещё раз.")
      default:
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in self?.poll() }
      }
    }
  }

  /// Только числа: без адресов, имён и данных документа. -1 — нет данных.
  private func reportTiming() {
    let elapsed = (DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
    let script = """
      let frames = 0, resources = 0, cached = 0, transfer = 0, encoded = 0, sized = true;
      const visit = (view) => {
        try {
          const entries = view.performance.getEntriesByType('resource');
          frames++;
          for (const entry of entries) {
            resources++;
            if (typeof entry.transferSize !== 'number') { sized = false; continue; }
            transfer += entry.transferSize;
            encoded += entry.encodedBodySize;
            if (entry.transferSize === 0 && entry.encodedBodySize > 0) cached++;
          }
          for (let i = 0; i < view.length; i++) visit(view[i]);
        } catch (_) {}
      };
      visit(window);
      const img = window.frames[0]?.document.querySelectorAll('canvas') || [];
      const alive = Array.from(img).some(c=>c.width>100 && c.height>100 && c.getBoundingClientRect().width>100);
      const stages = [Number(document.body.dataset.app || -1), Number(document.body.dataset.doc || -1),alive ? 1 : 0];
      return [...(sized ? [frames, resources, cached, transfer, encoded] : [frames, resources, -1, -1, -1]), ...stages];
      """
    webView.callAsyncJavaScript(script, arguments: [:], in: nil, in: .defaultClient) { result in
      var values = (try? result.get()) as? [Int] ?? []
      if values.count != 8 { values = Array(repeating: -1,count:8) }
      FileHandle.standardError.write(Data("AB45 app=\(values[5]) doc=\(values[6]) canvas=\(values[7])\n".utf8))
      let line = "PERF32 ready_ms=\(elapsed) frames=\(values[0]) resources=\(values[1])"
        + " cached=\(values[2]) transfer_bytes=\(values[3]) encoded_bytes=\(values[4])\n"
      try? FileHandle.standardError.write(contentsOf: Data(line.utf8))
    }
  }

  private func fail(_ text: String) {
    if phase != .ready && !finished { FileHandle.standardError.write(Data("AB45 failed=1\n".utf8)) }
    guard phase != .ready, !failed, !finished else { return }
    webView.stopLoading()
    show(text)
  }

  private func show(_ text: String) {
    failed = true
    spinner.stopAnimation(nil)
    spinner.isHidden = true
    message.stringValue = text
    cover.isHidden = false
  }

  // MARK: Закрытие

  /// Сначала сохранение. Без вопроса окно закрывается, только когда страница
  /// сообщила о версии, подтверждённой Диском. Каждая попытка проверяет заново.
  @objc func requestClose() { close(quit: false) }

  func requestQuit() { close(quit: true) }

  private func close(quit: Bool) {
    guard !finished else { return }
    quitAfter = quitAfter || quit
    guard !closing else { return }
    guard phase == .page || phase == .ready, !crashed else { finish(); return }
    closing = true
    closeAttempt += 1
    let script = """
      if (typeof window.perimetrClose !== 'function') return 'none';
      window.perimetrClose(15000);
      return 'wait';
      """
    askPage(script, closeAttempt, until: Date().addingTimeInterval(18))
  }

  /// Функция страницы видна только в её собственном мире, поэтому .page.
  private func askPage(_ script: String, _ attempt: Int, until limit: Date) {
    webView.callAsyncJavaScript(script, arguments: [:], in: nil, in: .page) { [weak self] result in
      self?.handleSave((try? result.get()) as? String, attempt)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
      guard let self = self, self.closing, !self.finished, attempt == self.closeAttempt else { return }
      if Date() >= limit {
        self.askToLose(attempt)
      } else {
        self.askPage("return document.body?.dataset.close ?? null;", attempt, until: limit)
      }
    }
  }

  private func handleSave(_ state: String?, _ attempt: Int) {
    guard closing, !finished, attempt == closeAttempt else { return }
    switch state {
    case "saved": finish()
    case "unsaved": askToLose(attempt)
    case "none": checkOldPage(attempt)
    default: break
    }
  }

  /// Старый сервер без автосохранения. WKWebView не вызывает beforeunload при
  /// удалении, поэтому страница и её фреймы опрашиваются явно.
  private func checkOldPage(_ attempt: Int) {
    closeAttempt += 1
    let next = closeAttempt
    let script = """
      const pending = (view) => {
        try {
          const event = view.document.createEvent('BeforeUnloadEvent');
          event.initEvent('beforeunload', false, true);
          view.dispatchEvent(event);
          if (event.defaultPrevented || event.returnValue) return true;
          for (let i = 0; i < view.length; i++) if (pending(view[i])) return true;
          return false;
        } catch (_) { return true; }
      };
      return pending(window);
      """
    webView.callAsyncJavaScript(script, arguments: [:], in: nil, in: .defaultClient) { [weak self] result in
      guard let self = self, self.closing, !self.finished, next == self.closeAttempt else { return }
      if (try? result.get()) as? Bool == false { self.finish() } else { self.askToLose(next) }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.askToLose(next) }
  }

  private func askToLose(_ attempt: Int) {
    guard closing, !finished, attempt == closeAttempt else { return }
    closeAttempt += 1
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "Правки не сохранены"
    alert.informativeText = "Диск не подтвердил последние правки. Остаться в документе или закрыть его и потерять их?"
    alert.addButton(withTitle: "Остаться")
    alert.addButton(withTitle: "Закрыть и потерять правки")
    alert.beginSheetModal(for: window) { [weak self] answer in
      guard let self = self, !self.finished else { return }
      self.closing = false
      if answer == .alertSecondButtonReturn { self.finish(); return }
      self.quitAfter = false
      self.webView.callAsyncJavaScript("window.perimetrStay?.();", arguments: [:], in: nil, in: .page) { _ in }
    }
  }

  func revoke() { finish() }

  private func finish() {
    guard !finished else { return }
    finished = true
    webView.navigationDelegate = nil
    webView.uiDelegate = nil
    webView.stopLoading()
    webView.removeFromSuperview()
    vault.release(slot, prepareNext: opened)
    // endSheet может освободить self, поэтому дальше нужна только локальная ссылка.
    let sheet = window
    sheet.sheetParent?.endSheet(sheet)
    sheet.orderOut(nil)
  }

  // MARK: WKNavigationDelegate
  // Селекторы указаны явно: проверки не должны отключиться из-за отличий
  // сигнатур в разных версиях SDK.

  @objc(webView:didReceiveAuthenticationChallenge:completionHandler:)
  func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
               completionHandler: @escaping @MainActor @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
    officeAnswer(challenge, target, ports: [target.basePort, target.officePort], completionHandler) { [weak self] in
      self?.fail("Защищённое соединение не установлено: сервер редактора не прошёл проверку.")
    }
  }

  @objc(webView:decidePolicyForNavigationAction:decisionHandler:)
  func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
               decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
    guard let url = navigationAction.request.url, !navigationAction.shouldPerformDownload else {
      decisionHandler(.cancel)
      return
    }
    let frame = navigationAction.targetFrame
    if let frame = frame, !frame.isMainFrame {
      let text = url.absoluteString
      let allowed = target.isOffice(url) || text == "about:blank" || text == "about:srcdoc"
        || text.hasPrefix("blob:\(target.origin)/")
      decisionHandler(allowed && (phase == .page || phase == .ready) ? .allow : .cancel)
      return
    }
    if target.isDrive(url) {
      decisionHandler(.cancel)
      requestClose()
      return
    }
    guard frame != nil else { decisionHandler(.cancel); return }
    if allowsMain(navigationAction, url) {
      decisionHandler(.allow)
    } else {
      decisionHandler(.cancel)
      fail("Сервер направил редактор на недопустимый адрес.")
    }
  }

  private func allowsMain(_ action: WKNavigationAction, _ url: URL) -> Bool {
    switch phase {
    case .health:
      return url.absoluteString == target.base + "/health"
    case .form:
      guard url.absoluteString == target.origin + "/start", action.request.httpMethod == "POST" else { return false }
      phase = .page
      return true
    case .page:
      // Перенаправления после /start; повторная отправка кода доступа запрещена.
      let repeated: [WKNavigationType] = [.reload, .backForward, .formResubmitted]
      return target.isOffice(url) && !repeated.contains(action.navigationType)
    case .ready:
      return false
    }
  }

  @objc(webView:decidePolicyForNavigationResponse:decisionHandler:)
  func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
               decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
    guard navigationResponse.isForMainFrame else {
      decisionHandler(navigationResponse.canShowMIMEType ? .allow : .cancel)
      return
    }
    let code = (navigationResponse.response as? HTTPURLResponse)?.statusCode ?? 0
    if code == 403 && phase == .page && !polling && !finished &&
        navigationResponse.response.url?.absoluteString == target.origin + "/start" {
      startRefused = true
      decisionHandler(.cancel)
      finish()
      return
    }
    if (code == 200 || (phase == .health && code == 0)), navigationResponse.canShowMIMEType {
      decisionHandler(.allow)
    } else {
      decisionHandler(.cancel)
      fail("Сервер не открыл редактор (код \(code)). Закройте окно и попробуйте ещё раз.")
    }
  }

  func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
    guard phase == .page, !polling else { return }
    polling = true
    poll()
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    guard phase == .health, !failed, !finished else { return }
    phase = .form
    submit()
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
    loadFailed(error)
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    loadFailed(error)
  }

  private func loadFailed(_ error: Error) {
    let error = error as NSError
    // Собственные отмены (в том числе WebKit 102) уже обработаны выше.
    if error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled { return }
    if error.domain == "WebKitErrorDomain" && error.code == 102 { return }
    fail("Нет связи с редактором (код \(error.code)). Проверьте сеть организации.")
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    guard !finished else { return }
    crashed = true
    show("Редактор неожиданно остановился. Последние изменения могли не сохраниться. Закройте окно и откройте документ снова.")
  }

  // MARK: WKUIDelegate

  /// Новые окна не создаются и во внешний браузер не передаются.
  func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
               for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
    if let url = navigationAction.request.url, target.isDrive(url) { requestClose() }
    return nil
  }
}
