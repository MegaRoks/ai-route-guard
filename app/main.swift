// AI Route Guard — значок в строке меню для службы ai-route-guard.
// Служба (root) держит маршруты Claude/ChatGPT и пишет состояние в STATUS_PATH.
// Приложение только читает его, показывает, уведомляет и даёт кнопки.

import AppKit
import ServiceManagement
import SwiftUI
import UserNotifications

let STATUS_PATH = "/var/run/ai-route-guard/status.json"
let TRIGGER_PATH = "/Library/Application Support/ai-route-guard/check-now"
let PAUSE_PATH = "/Library/Application Support/ai-route-guard/paused"   // есть файл - защита выключена
let LOG_PATH = "/var/log/ai-route-guard.log"
let DAEMON_PLIST = "/Library/LaunchDaemons/local.ai-route-guard.plist"
let DAEMON_SCRIPT = "/usr/local/sbin/ai-route-guard"
let LOGIN_AGENT = NSHomeDirectory() + "/Library/LaunchAgents/local.ai-route-guard.app.plist"
let DEFAULT_VPN = "su.ffg.happ"
var vpnName = "Happ"      // имя выбранного VPN для текстов
let BLOCKED_NOTIFY_AFTER: TimeInterval = 4    // короткое переключение VPN - не повод для уведомления

struct Status: Decodable {
    let version: String
    let ts: Int
    let happ_if: String       // туннель выбранного VPN: имя поля осталось с тех пор, когда им был только Happ
    let verdict: String
    let country: String
    let egress_ip: String
    let primary_if: String
    let claude_via: String
    let openai_total: Int
    let openai_via_happ: Int
    let openai6_open: Int?   // незакрытые IPv6-адреса; служба старой версии поле не пишет
    let problem: String
    let vpn_id: String?      // выбранный VPN и знает ли его macOS; служба старой версии поля не пишет
    let vpn_found: Bool?
    let paused: Bool?        // защиту выключили при выходе; служба старой версии поле не пишет
    let bypass: String?      // ИИ идёт в обход маршрутов; служба старой версии поле не пишет

    var bypassed: Bool { !(bypass ?? "").isEmpty }
    var claudeOK: Bool { !happ_if.isEmpty && claude_via == happ_if }
    var openaiOK: Bool { openai_total > 0 && openai_via_happ == openai_total && (openai6_open ?? 0) == 0 }
}

// Уведомление о состоянии: у каждого вида одна запись в Центре уведомлений и кнопки под ситуацию.
// Первая кнопка срабатывает и при нажатии на само уведомление.
enum Note: String, CaseIterable {
    case blocked, denied, network, bypass, service, access

    var buttons: [NoteButton] {
        switch self {
        case .blocked: return [.openVPN]
        case .denied: return [.openVPN, .checkNow]
        case .network, .bypass: return [.openNetwork]
        case .service: return [.openLog]
        case .access: return [.allowNotes]
        }
    }
}

enum NoteButton: String {
    case openVPN, checkNow, openNetwork, openLog, allowNotes

    var title: String {
        switch self {
        case .openVPN: return "Открыть \(vpnName)"
        case .checkNow: return "Проверить снова"
        case .openNetwork: return "Настройки сети"
        case .openLog: return "Открыть журнал"
        case .allowNotes: return "Включить уведомления"
        }
    }
}

enum Level { case ok, blocked, alert, noService }

func readStatus() -> Status? {
    guard let data = FileManager.default.contents(atPath: STATUS_PATH),
          let st = try? JSONDecoder().decode(Status.self, from: data) else { return nil }
    // Служба пишет файл каждые ~2 с, но при медленной сети ждёт ответов сайтов до 25 с. Старше 45 с — не работает.
    if Date().timeIntervalSince1970 - Double(st.ts) > 45 { return nil }
    return st
}

func level(_ st: Status?) -> Level {
    guard let st = st, st.paused != true else { return .noService }
    if st.bypassed || !st.problem.isEmpty || st.verdict == "deny" { return .alert }
    if st.happ_if.isEmpty || st.verdict != "ok" || !st.claudeOK || !st.openaiOK { return .blocked }
    return .ok
}

func isVPNID(_ id: String) -> Bool { id.range(of: "^[A-Za-z0-9][A-Za-z0-9.-]{0,127}$", options: .regularExpression) != nil }

// Имя программы по идентификатору; не установлена - сам идентификатор
func displayName(_ id: String) -> String {
    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
        return url.deletingPathExtension().lastPathComponent
    }
    return id == DEFAULT_VPN ? "Happ" : id
}

// Идентификаторы VPN из `scutil --nc list`: последнее поле строки вида [VPN:su.ffg.happ]
func systemVPNs() -> [String] {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/scutil"); p.arguments = ["--nc", "list"]
    p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return [] }
    let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    p.waitUntilExit()
    return parseVPNs(text)
}

func parseVPNs(_ text: String) -> [String] {
    let ids = text.split(separator: "\n").compactMap { line -> String? in
        guard let last = line.split(separator: " ").last, last.hasPrefix("[VPN:"), last.hasSuffix("]") else { return nil }
        let id = String(last.dropFirst(5).dropLast())
        return isVPNID(id) ? id : nil
    }
    return Array(Set(ids)).sorted()
}

func lastLogLines(_ n: Int) -> [String] {
    guard let h = FileHandle(forReadingAtPath: LOG_PATH) else { return [] }
    defer { try? h.close() }
    let size = (try? h.seekToEnd()) ?? 0
    try? h.seek(toOffset: size > 32768 ? size - 32768 : 0)
    let text = String(decoding: h.readDataToEndOfFile(), as: UTF8.self)
    return Array(text.split(separator: "\n").map(String.init).suffix(n))
}

@discardableResult
func runAppleScript(_ source: String) -> (ok: Bool, result: String) {
    var err: NSDictionary?
    let out = NSAppleScript(source: source)?.executeAndReturnError(&err)
    if let err = err { return (false, (err[NSAppleScript.errorMessage] as? String) ?? "\(err)") }
    return (true, out?.stringValue ?? "")
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    var timer: Timer?
    var status: Status?
    var prevLevel: Level?
    var prevProblem = ""
    var prevBypassed = false
    var prevVerdict = ""
    var blockedSince: Date?
    var blockedReason = ""
    var blockedText = ""       // о чём уже сообщили; пусто - ни о чём
    let panels = NotePanels()
    let settings = SettingsModel()
    var settingsWindow: NSWindow?
    var lastVPNScan = Date.distantPast
    var nextUpdateCheck = Date.distantPast
    var latestVersion = ""

    func applicationDidFinishLaunching(_ n: Notification) {
        menu.delegate = self
        item.menu = menu
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        registerButtons()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            // Если уведомления выключены, macOS отказывает молча, без запроса - просим включить сами
            DispatchQueue.main.async {
                self.settings.systemNotes = granted
                if !granted && notesEnabled() { self.askForAccess() }
            }
        }
        resumeProtection()
        moveLoginItem()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
    }

    // MARK: состояние и значок

    func refresh() {
        status = readStatus()
        updateVPNName()
        let lv = level(status)
        updateButton(lv)
        notifyOnChanges(lv)
        prevLevel = lv
        if settingsWindow?.isVisible == true { updateSettings() }
        checkUpdate()
    }

    func checkUpdate() {
        guard Date() >= nextUpdateCheck else { return }
        nextUpdateCheck = Date().addingTimeInterval(UPDATE_RETRY)
        fetchLatestVersion { [weak self] version in
            guard let self = self, let version = version else { return }
            self.latestVersion = version
            self.nextUpdateCheck = Date().addingTimeInterval(UPDATE_EVERY)
        }
    }

    // Имя VPN стоит и на кнопках уведомлений, поэтому при смене VPN кнопки регистрируем заново.
    func registerButtons() {
        UNUserNotificationCenter.current().setNotificationCategories(Set(Note.allCases.map { note in
            UNNotificationCategory(identifier: note.rawValue,
                                   actions: note.buttons.map { UNNotificationAction(identifier: $0.rawValue, title: $0.title) },
                                   intentIdentifiers: [])
        }))
    }

    func updateVPNName() {
        let name = displayName(status?.vpn_id ?? settings.vpnID)
        if name != vpnName { vpnName = name; registerButtons() }
    }

    func updateButton(_ lv: Level) {
        let (dot, color): (String, NSColor) = {
            switch lv {
            case .ok: return ("●", .systemGreen)
            case .blocked: return ("●", .systemOrange)
            case .alert: return ("●", .systemRed)
            case .noService: return ("○", .secondaryLabelColor)
            }
        }()
        let s = NSMutableAttributedString(string: dot, attributes: [.foregroundColor: color])
        let label = status.map { $0.country.isEmpty ? "AI" : $0.country } ?? "AI"
        s.append(NSAttributedString(string: " " + label, attributes: [.font: NSFont.menuBarFont(ofSize: 0)]))
        item.button?.attributedTitle = s
        item.button?.toolTip = headline(lv)
    }

    func headline(_ lv: Level) -> String {
        guard let st = status else { return "Служба не работает — ИИ без защиты маршрутов" }
        if st.paused == true { return "Защита выключена — ИИ идёт по обычным маршрутам" }
        switch lv {
        case .ok: return "Claude и ChatGPT идут через \(vpnName)"
        case .alert:
            if st.bypassed { return "ИИ идёт мимо \(vpnName) — отключите другой VPN или прокси" }
            return st.problem.isEmpty ? "Выход \(vpnName) в запрещённой стране — ИИ заблокирован" : "Сбой сети: " + st.problem
        case .blocked:
            if st.vpn_found == false { return "\(vpnName) не найден — ИИ заблокирован, выберите VPN в настройках" }
            if st.happ_if.isEmpty { return "\(vpnName) не подключён — ИИ заблокирован" }
            if st.verdict != "ok" { return "Проверяю выход \(vpnName) — ИИ пока заблокирован" }
            if !st.claudeOK { return "Claude не идёт через \(vpnName)" }
            return "Claude идёт через \(vpnName), ChatGPT — не полностью"
        case .noService: return ""
        }
    }

    // MARK: уведомления

    // Системное уведомление, если macOS разрешает, иначе своё окошко: оно не требует разрешений.
    func notify(_ title: String, _ body: String, _ note: Note? = nil) {
        if note != nil && !notesEnabled() { return }
        let id = note?.rawValue ?? UUID().uuidString
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { s in
            guard s.authorizationStatus == .authorized && s.alertSetting == .enabled else {
                DispatchQueue.main.async { self.showPanel(id, title, body, note) }
                return
            }
            let c = UNMutableNotificationContent()
            c.title = title; c.body = body; c.sound = .default
            if let note = note { c.categoryIdentifier = note.rawValue }
            center.add(UNNotificationRequest(identifier: id, content: c, trigger: nil)) { err in
                if err != nil { DispatchQueue.main.async { self.showPanel(id, title, body, note) } }
            }
        }
    }

    func askForAccess() {
        panels.show(id: Note.access.rawValue, title: "Включите уведомления",
                    text: "macOS не разрешает приложению уведомления. Без них о блокировке ИИ сообщит только окошко вроде этого.",
                    buttons: Note.access.buttons, autoClose: 60) { [weak self] in self?.press($0) }
    }

    func checkAccess() {
        UNUserNotificationCenter.current().getNotificationSettings { s in
            let ok = s.authorizationStatus == .authorized && s.alertSetting == .enabled
            DispatchQueue.main.async {
                if self.settings.systemNotes != ok { self.settings.systemNotes = ok }
                if ok { self.panels.close(Note.access.rawValue) }
            }
        }
    }

    // Окошко о проблеме висит, пока она не уйдёт или его не закроют; остальные закрываются сами.
    func showPanel(_ id: String, _ title: String, _ body: String, _ note: Note?) {
        let lasting = note != nil
        if lasting { NSSound(named: "Basso")?.play() }
        panels.show(id: id, title: title, text: body, buttons: note?.buttons ?? [], autoClose: lasting ? nil : 8) { [weak self] in self?.press($0) }
    }

    // Проблема ушла — убираем её уведомление.
    func clear(_ note: Note) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [note.rawValue])
        panels.close(note.rawValue)
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive r: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        var button = NoteButton(rawValue: r.actionIdentifier)
        if r.actionIdentifier == UNNotificationDefaultActionIdentifier {
            button = Note(rawValue: r.notification.request.content.categoryIdentifier)?.buttons.first
        }
        DispatchQueue.main.async {
            if let button = button { self.press(button) }
            done()
        }
    }

    func press(_ button: NoteButton) {
        switch button {
        case .openVPN: openVPN()
        case .checkNow: checkNow()
        case .openNetwork: openNetwork()
        case .openLog: openLog()
        case .allowNotes: openNotificationSettings()
        }
    }

    func notifyOnChanges(_ lv: Level) {
        let st = status
        if lv == .noService, st == nil, prevLevel != nil, prevLevel != .noService {
            notify("AI Route Guard", "Служба не отвечает: маршруты Claude и ChatGPT никто не охраняет.", .service)
        }
        if lv != .noService, prevLevel == .noService { clear(.service) }
        if let st = st {
            if !st.problem.isEmpty && prevProblem.isEmpty {
                notify("Сбой сети", st.problem + ". Переподключите VPN.", .network)
            }
            if st.problem.isEmpty && !prevProblem.isEmpty { clear(.network) }
            if st.bypassed && !prevBypassed {
                notify("ИИ идёт мимо \(vpnName)", "\(st.bypass ?? ""). Отключите другой VPN или прокси.", .bypass)
            }
            if !st.bypassed && prevBypassed { clear(.bypass) }
            prevBypassed = st.bypassed
            if st.verdict == "deny" && prevVerdict != "deny" {
                notify("Выход \(vpnName) в \(st.country)", "Claude и ChatGPT заблокированы, пока выход не сменится.", .denied)
            }
            if st.verdict != "deny" && prevVerdict == "deny" { clear(.denied) }
            // Любая причина оранжевого значка: нет Happ, выход не проверен, ИИ идёт через Happ не полностью
            if lv == .blocked {
                let text = headline(lv)
                if blockedSince == nil || text != blockedReason { blockedReason = text; blockedSince = Date() }
                if text != blockedText, let since = blockedSince, Date().timeIntervalSince(since) >= BLOCKED_NOTIFY_AFTER {
                    if st.vpn_found == false { notify("\(vpnName) не найден", "Claude и ChatGPT заблокированы. Выберите другой VPN в настройках.", .blocked) }
                    else if st.happ_if.isEmpty { notify("\(vpnName) не подключён", "Claude и ChatGPT заблокированы, пока \(vpnName) не вернётся.", .blocked) }
                    else { notify("Проблема с доступом к ИИ", text, .blocked) }
                    blockedText = text
                }
            } else {
                if !blockedText.isEmpty { clear(.blocked) }
                blockedSince = nil; blockedText = ""
            }
            prevProblem = st.problem
            prevVerdict = st.verdict
        }
    }

    // MARK: меню

    func menuNeedsUpdate(_ m: NSMenu) {
        refresh()
        m.removeAllItems()
        let lv = level(status)
        m.addItem(info(headline(lv), bold: true))

        if let st = status, st.paused == true {
            m.addItem(action("Включить защиту", #selector(resumeProtection)))
        } else if let st = status {
            if !st.country.isEmpty { m.addItem(info("Выход: \(st.country) · \(st.egress_ip)")) }
            m.addItem(info(st.happ_if.isEmpty ? "\(vpnName): " + (st.vpn_found == false ? "не найден" : "не подключён")
                                              : "\(vpnName): подключён (\(st.happ_if))"))
            if !st.primary_if.isEmpty && st.problem.isEmpty && st.primary_if != st.happ_if {
                m.addItem(info("Обычный трафик: через \(st.primary_if), не через \(vpnName)"))
            }
            if let b = st.bypass, !b.isEmpty { m.addItem(info("В обход \(vpnName): " + b)) }
            m.addItem(info("Claude: " + via(st.claude_via, st.happ_if)))
            m.addItem(info("ChatGPT: " + openaiLine(st)))
            if let n = st.openai6_open, n > 0 { m.addItem(info("ChatGPT: не закрыто IPv6-адресов: \(n)")) }
        } else {
            m.addItem(info("Нет свежего состояния от службы (\(STATUS_PATH))"))
        }

        m.addItem(.separator())
        m.addItem(action("Проверить сейчас", #selector(checkNow), enabled: status != nil && status?.paused != true))
        if let st = status, st.paused != true, st.happ_if.isEmpty || st.verdict == "deny" { m.addItem(action("Открыть \(vpnName)", #selector(openVPN))) }
        if let st = status, st.bypassed || !st.problem.isEmpty { m.addItem(action("Открыть настройки сети", #selector(openNetwork))) }
        // Службу пора поставить или обновить - пункт прямо в меню; остальное в настройках
        switch serviceState() {
        case .missing: m.addItem(action("Установить службу…", #selector(installService)))
        case .outdated: m.addItem(action("Обновить службу…", #selector(installService)))
        case .current: break
        }
        let own = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        if isNewer(latestVersion, than: own) { m.addItem(action("Скачать версию \(latestVersion)…", #selector(openUpdate))) }

        m.addItem(.separator())
        checkAccess()   // ответ придёт позже, пункт ниже опирается на прошлую проверку
        if !settings.systemNotes && notesEnabled() { m.addItem(action("Включить уведомления…", #selector(openNotificationSettings))) }
        m.addItem(action("Настройки…", #selector(openSettings)))
        m.addItem(action("Выйти", #selector(quit)))
    }

    func openaiLine(_ st: Status) -> String {
        if st.openai_total == 0 { return "адреса ещё не известны, маршрутов нет" }
        if st.openai_via_happ > 0 && !st.happ_if.isEmpty { return "через \(vpnName) · \(st.openai_via_happ) из \(st.openai_total) адресов" }
        return "заблокирован · \(st.openai_total) адресов под защитой"
    }

    func via(_ v: String, _ happ: String) -> String {
        if v == "blackhole" { return "заблокирован" }
        if !happ.isEmpty && v == happ { return "через \(vpnName)" }
        return "через \(v.isEmpty ? "?" : v) — НЕ через \(vpnName)"
    }

    func info(_ title: String, bold: Bool = false) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        if bold { i.attributedTitle = NSAttributedString(string: title, attributes: [.font: NSFont.boldSystemFont(ofSize: 13)]) }
        i.isEnabled = false
        return i
    }

    func action(_ title: String, _ sel: Selector, enabled: Bool = true) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: enabled ? sel : nil, keyEquivalent: "")
        i.target = self
        return i
    }

    // MARK: действия

    @objc func checkNow() {
        if !FileManager.default.createFile(atPath: TRIGGER_PATH, contents: Data()) {
            notify("AI Route Guard", "Не удалось попросить службу проверить: нет доступа к \(TRIGGER_PATH). Обновите службу.")
        }
    }

    @objc func openVPN() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: status?.vpn_id ?? DEFAULT_VPN) else {
            notify("AI Route Guard", "Приложение \(vpnName) не найдено."); return
        }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc func openNetwork() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension")!)
    }

    @objc func openUpdate() {
        NSWorkspace.shared.open(URL(string: RELEASES_URL + "/tag/" + latestVersion)!)
    }

    // MARK: окно настроек

    func serviceState() -> ServiceState {
        let fm = FileManager.default
        guard fm.fileExists(atPath: DAEMON_PLIST), fm.fileExists(atPath: DAEMON_SCRIPT) else { return .missing }
        guard let own = Bundle.main.path(forResource: "guard", ofType: "sh") else { return .current }
        guard fm.contentsEqual(atPath: own, andPath: DAEMON_SCRIPT) else { return .outdated }
        guard let plist = Bundle.main.path(forResource: "local.ai-route-guard", ofType: "plist") else { return .current }
        return fm.contentsEqual(atPath: plist, andPath: DAEMON_PLIST) ? .current : .outdated
    }

    func updateSettings() {
        settings.service = serviceState()
        settings.running = status != nil
        settings.paused = status?.paused == true
        settings.login = loginEnabled()
        settings.canChooseVPN = status?.vpn_id != nil
        settings.vpnID = status?.vpn_id ?? DEFAULT_VPN
        scanVPNs()
        settings.serviceVersion = status?.version ?? ""
        let lines = lastLogLines(200)
        if settings.log != lines { settings.log = lines }   // не сбрасываем выделение без нужды
        checkAccess()
    }

    // Список VPN из macOS; в фоне и не чаще раза в 10 с
    func scanVPNs() {
        guard Date().timeIntervalSince(lastVPNScan) > 10 else { return }
        lastVPNScan = Date()
        DispatchQueue.global().async {
            let found = systemVPNs()
            DispatchQueue.main.async { if self.settings.vpns != found { self.settings.vpns = found } }
        }
    }

    @objc func openSettings() {
        updateSettings()
        if settingsWindow == nil { settingsWindow = makeSettingsWindow(settings, self) }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc func openNotificationSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(Bundle.main.bundleIdentifier ?? "")")!)
    }

    @objc func openLog() {
        NSWorkspace.shared.open(URL(fileURLWithPath: LOG_PATH))
    }

    func runPrivileged(_ scriptName: String, arg: String? = nil, prompt: String, done: String) {
        guard let path = Bundle.main.path(forResource: scriptName, ofType: "sh") else {
            notify("AI Route Guard", "В приложении нет \(scriptName).sh"); return
        }
        let q = path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let argument = arg.map { " & \" \" & quoted form of \"\($0)\"" } ?? ""   // arg проверен вызывающим
        let r = runAppleScript("do shell script \"/bin/bash \" & quoted form of \"\(q)\"\(argument) with prompt \"\(prompt)\" with administrator privileges")
        if r.ok { notify("AI Route Guard", done) }
        else if !r.result.contains("-128") && !r.result.lowercased().contains("cancel") { notify("AI Route Guard", "Ошибка: \(r.result)") }
        refresh()
    }

    @objc func installService() { runPrivileged("install", prompt: "AI Route Guard устанавливает службу маршрутов для Claude и ChatGPT.", done: "Служба установлена") }
    @objc func uninstallService() { runPrivileged("uninstall", prompt: "AI Route Guard удаляет службу и её маршруты.", done: "Служба удалена") }

    func chooseVPN(_ id: String) {
        guard id != settings.vpnID, isVPNID(id) else { return }
        runPrivileged("set-vpn", arg: id, prompt: "AI Route Guard будет пускать Claude и ChatGPT только через \(displayName(id).filter { $0 != "\"" && $0 != "\\" }).",
                      done: "VPN для ИИ: \(displayName(id))")
        updateSettings()
    }

    // Запуск при входе - штатный объект входа macOS. Свой файл в LaunchAgents - запасной путь и наследие прежних версий.
    func loginEnabled() -> Bool {
        SMAppService.mainApp.status == .enabled || FileManager.default.fileExists(atPath: LOGIN_AGENT)
    }

    func moveLoginItem() {
        guard FileManager.default.fileExists(atPath: LOGIN_AGENT) else { return }
        if SMAppService.mainApp.status != .enabled { try? SMAppService.mainApp.register() }
        if SMAppService.mainApp.status == .enabled { try? FileManager.default.removeItem(atPath: LOGIN_AGENT) }
    }

    @objc func toggleLogin() {
        let fm = FileManager.default
        defer { updateSettings() }
        do {
            if loginEnabled() {
                if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
                if fm.fileExists(atPath: LOGIN_AGENT) { try fm.removeItem(atPath: LOGIN_AGENT) }
                notify("AI Route Guard", "Запуск при входе выключен")
                return
            }
            try? SMAppService.mainApp.register()
            switch SMAppService.mainApp.status {
            case .enabled:
                notify("AI Route Guard", "Запуск при входе включён")
                return
            case .requiresApproval:   // запуск запретили в Системных настройках, разрешить можно только там
                SMAppService.openSystemSettingsLoginItems()
                notify("AI Route Guard", "Разрешите AI Route Guard в «Объектах входа».")
                return
            default: break
            }
            let plist: [String: Any] = [
                "Label": "local.ai-route-guard.app",
                "ProgramArguments": ["/usr/bin/open", "-a", Bundle.main.bundlePath],
                "RunAtLoad": true,
            ]
            try fm.createDirectory(atPath: (LOGIN_AGENT as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: URL(fileURLWithPath: LOGIN_AGENT), options: .atomic)
            notify("AI Route Guard", "Запуск при входе включён")
        } catch {
            notify("AI Route Guard", "Не удалось изменить запуск при входе: \(error.localizedDescription)")
        }
    }

    // MARK: выход

    @objc func resumeProtection() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: PAUSE_PATH) else { return }
        do { try fm.removeItem(atPath: PAUSE_PATH) }
        catch { notify("AI Route Guard", "Не удалось включить защиту: \(error.localizedDescription)") }
    }

    // Служба работает и без приложения, поэтому при выходе спрашиваем, что делать с защитой.
    // Старая служба выключаться не умеет, а при выходе из системы и перезагрузке вопроса нет.
    @objc func quit() {
        guard let st = status, st.paused == false else { NSApp.terminate(nil); return }
        let a = NSAlert()
        a.messageText = "Оставить защиту включённой?"
        a.informativeText = "Служба работает и без значка в меню: если \(vpnName) отключится, Claude и ChatGPT будут заблокированы.\n\n"
            + "Если выключить защиту, они пойдут по обычным маршрутам, пока вы снова не запустите приложение."
        a.addButton(withTitle: "Оставить и выйти")
        a.addButton(withTitle: "Выключить и выйти")
        a.addButton(withTitle: "Отмена")
        NSApp.activate(ignoringOtherApps: true)
        switch a.runModal() {
        case .alertFirstButtonReturn: NSApp.terminate(nil)
        case .alertSecondButtonReturn:
            if FileManager.default.createFile(atPath: PAUSE_PATH, contents: Data()) { NSApp.terminate(nil) }
            else { notify("AI Route Guard", "Не удалось выключить защиту: нет доступа к \(PAUSE_PATH).") }
        default: break
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
