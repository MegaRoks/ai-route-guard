// AI Route Guard — значок в строке меню для службы ai-route-guard.
// Служба (root) держит маршруты Claude/ChatGPT и пишет состояние в STATUS_PATH.
// Приложение только читает его, показывает, уведомляет и даёт кнопки.

import AppKit
import UserNotifications

let STATUS_PATH = "/var/run/ai-route-guard/status.json"
let TRIGGER_PATH = "/Library/Application Support/ai-route-guard/check-now"
let LOG_PATH = "/var/log/ai-route-guard.log"
let DAEMON_PLIST = "/Library/LaunchDaemons/local.ai-route-guard.plist"
let LOGIN_AGENT = NSHomeDirectory() + "/Library/LaunchAgents/local.ai-route-guard.app.plist"
let HAPP_DOWN_NOTIFY_AFTER: TimeInterval = 15

struct Status: Decodable {
    let version: String
    let ts: Int
    let happ_if: String
    let verdict: String
    let country: String
    let egress_ip: String
    let primary_if: String
    let othervpn: Bool
    let claude_via: String
    let openai_total: Int
    let openai_via_happ: Int
    let openai6_open: Int?   // незакрытые IPv6-адреса; служба старой версии поле не пишет
    let problem: String
    let last_fix: Int
    let fix_tries: Int

    var claudeOK: Bool { !happ_if.isEmpty && claude_via == happ_if }
    var openaiOK: Bool { openai_total > 0 && openai_via_happ == openai_total && (openai6_open ?? 0) == 0 }
}

enum Level { case ok, blocked, alert, noService }

func readStatus() -> Status? {
    guard let data = FileManager.default.contents(atPath: STATUS_PATH),
          let st = try? JSONDecoder().decode(Status.self, from: data) else { return nil }
    // Служба пишет файл каждые ~2 с; старше 20 с — считаем, что она не работает.
    if Date().timeIntervalSince1970 - Double(st.ts) > 20 { return nil }
    return st
}

func level(_ st: Status?) -> Level {
    guard let st = st else { return .noService }
    if !st.problem.isEmpty || st.verdict == "deny" { return .alert }
    if st.happ_if.isEmpty || st.verdict != "ok" || !st.claudeOK || !st.openaiOK { return .blocked }
    return .ok
}

func hhmm(_ epoch: Int) -> String {
    let f = DateFormatter(); f.dateFormat = "dd.MM HH:mm"
    return f.string(from: Date(timeIntervalSince1970: TimeInterval(epoch)))
}

func lastLogLines(_ n: Int) -> [String] {
    guard let h = FileHandle(forReadingAtPath: LOG_PATH) else { return [] }
    defer { try? h.close() }
    let size = (try? h.seekToEnd()) ?? 0
    try? h.seek(toOffset: size > 4096 ? size - 4096 : 0)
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

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    var timer: Timer?
    var status: Status?
    var prevLevel: Level?
    var prevProblem = ""
    var prevVerdict = ""
    var happDownSince: Date?
    var happDownNotified = false
    var notificationsViaUN = true

    func applicationDidFinishLaunching(_ n: Notification) {
        menu.delegate = self
        item.menu = menu
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            self.notificationsViaUN = granted
        }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
    }

    // MARK: состояние и значок

    func refresh() {
        status = readStatus()
        let lv = level(status)
        updateButton(lv)
        notifyOnChanges(lv)
        prevLevel = lv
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
        switch lv {
        case .ok: return "Claude и ChatGPT идут через Happ"
        case .alert: return st.problem.isEmpty ? "Выход Happ в запрещённой стране — ИИ заблокирован" : "Сбой сети: " + st.problem
        case .blocked:
            if st.happ_if.isEmpty { return "Happ не подключён — ИИ заблокирован" }
            if st.verdict != "ok" { return "Проверяю выход Happ — ИИ пока заблокирован" }
            if !st.claudeOK { return "Claude не идёт через Happ" }
            return "Claude идёт через Happ, ChatGPT — не полностью"
        case .noService: return ""
        }
    }

    // MARK: уведомления

    func notify(_ title: String, _ body: String) {
        if notificationsViaUN {
            let c = UNMutableNotificationContent()
            c.title = title; c.body = body; c.sound = .default
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil)) { err in
                if err != nil { DispatchQueue.main.async { self.notificationsViaUN = false; self.notify(title, body) } }
            }
        } else {
            let esc = { (s: String) in s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
            runAppleScript("display notification \"\(esc(body))\" with title \"\(esc(title))\" sound name \"Basso\"")
        }
    }

    func notifyOnChanges(_ lv: Level) {
        let st = status
        if lv == .noService, prevLevel != nil, prevLevel != .noService {
            notify("AI Route Guard", "Служба не отвечает: маршруты Claude и ChatGPT никто не охраняет.")
        }
        if let st = st {
            if !st.problem.isEmpty && prevProblem.isEmpty {
                notify("Сбой сети", st.problem + (st.othervpn ? ". Переподключаю другой VPN." : ""))
            }
            if st.verdict == "deny" && prevVerdict != "deny" {
                notify("Выход Happ в \(st.country)", "Claude и ChatGPT заблокированы, пока выход не сменится.")
            }
            if st.happ_if.isEmpty {
                if happDownSince == nil { happDownSince = Date() }
                if !happDownNotified, let t = happDownSince, Date().timeIntervalSince(t) >= HAPP_DOWN_NOTIFY_AFTER {
                    notify("Happ не подключён", "Claude и ChatGPT заблокированы, пока Happ не вернётся.")
                    happDownNotified = true
                }
            } else { happDownSince = nil; happDownNotified = false }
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

        if let st = status {
            if !st.country.isEmpty { m.addItem(info("Выход: \(st.country) · \(st.egress_ip)")) }
            m.addItem(info(st.happ_if.isEmpty ? "Happ: не подключён"
                                              : "Happ: подключён (\(st.happ_if))" + (st.primary_if == st.happ_if ? ", основной" : ", НЕ основной")))
            m.addItem(info("Claude: " + via(st.claude_via, st.happ_if)))
            m.addItem(info("ChatGPT: " + openaiLine(st)))
            if let n = st.openai6_open, n > 0 { m.addItem(info("ChatGPT: не закрыто IPv6-адресов: \(n)")) }
            m.addItem(info("Другой VPN: " + (st.othervpn ? "подключён" : "не запущен")))
            if st.last_fix > 0 { m.addItem(info("Последнее автоисправление сети: " + hhmm(st.last_fix))) }
        } else {
            m.addItem(info("Нет свежего состояния от службы (\(STATUS_PATH))"))
        }

        m.addItem(.separator())
        m.addItem(action("Проверить сейчас", #selector(checkNow), enabled: status != nil))
        m.addItem(action("Переподключить другой VPN", #selector(reconnectOtherVPN)))
        m.addItem(action("Открыть журнал", #selector(openLog)))

        let events = NSMenuItem(title: "Последние события", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        let lines = lastLogLines(10)
        if lines.isEmpty { sub.addItem(info("Журнал пуст")) }
        for l in lines.reversed() { sub.addItem(info(l)) }
        events.submenu = sub
        m.addItem(events)

        m.addItem(.separator())
        let installed = FileManager.default.fileExists(atPath: DAEMON_PLIST)
        m.addItem(action(installed ? "Обновить службу…" : "Установить службу…", #selector(installService)))
        if installed { m.addItem(action("Удалить службу…", #selector(uninstallService))) }
        let login = action("Запускать при входе", #selector(toggleLogin))
        login.state = FileManager.default.fileExists(atPath: LOGIN_AGENT) ? .on : .off
        m.addItem(login)
        m.addItem(.separator())
        m.addItem(action("Выйти", #selector(quit)))
    }

    func openaiLine(_ st: Status) -> String {
        if st.openai_total == 0 { return "адреса ещё не известны, маршрутов нет" }
        if st.openai_via_happ > 0 && !st.happ_if.isEmpty { return "через Happ · \(st.openai_via_happ) из \(st.openai_total) адресов" }
        return "заблокирован · \(st.openai_total) адресов под защитой"
    }

    func via(_ v: String, _ happ: String) -> String {
        if v == "blackhole" { return "заблокирован" }
        if !happ.isEmpty && v == happ { return "через Happ" }
        return "через \(v.isEmpty ? "?" : v) — НЕ через Happ"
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

    @objc func reconnectOtherVPN() {
        let script = """
        tell application "OtherVPN"
            set names to {}
            repeat with c in connections
                if state of c is "Connected" then set end of names to (name of c as text)
            end repeat
            repeat with n in names
                disconnect (contents of n)
            end repeat
            delay 4
            repeat with n in names
                connect (contents of n)
            end repeat
        end tell
        set AppleScript's text item delimiters to ", "
        return names as text
        """
        let r = runAppleScript(script)
        notify("Другой VPN", r.ok ? (r.result.isEmpty ? "Нет подключённых соединений другой VPN" : "Переподключено: \(r.result)")
                                   : "Не получилось: \(r.result)")
    }

    @objc func openLog() {
        NSWorkspace.shared.open(URL(fileURLWithPath: LOG_PATH))
    }

    func runPrivileged(_ scriptName: String, prompt: String) {
        guard let path = Bundle.main.path(forResource: scriptName, ofType: "sh") else {
            notify("AI Route Guard", "В приложении нет \(scriptName).sh"); return
        }
        let q = path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let r = runAppleScript("do shell script \"/bin/bash \" & quoted form of \"\(q)\" with prompt \"\(prompt)\" with administrator privileges")
        if r.ok { notify("AI Route Guard", scriptName == "install" ? "Служба установлена" : "Служба удалена") }
        else if !r.result.contains("-128") && !r.result.lowercased().contains("cancel") { notify("AI Route Guard", "Ошибка: \(r.result)") }
        refresh()
    }

    @objc func installService() { runPrivileged("install", prompt: "AI Route Guard устанавливает службу маршрутов для Claude и ChatGPT.") }
    @objc func uninstallService() { runPrivileged("uninstall", prompt: "AI Route Guard удаляет службу и её маршруты.") }

    @objc func toggleLogin() {
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: LOGIN_AGENT) {
                try fm.removeItem(atPath: LOGIN_AGENT)
                notify("AI Route Guard", "Запуск при входе выключен")
                return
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

    @objc func quit() { NSApp.terminate(nil) }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
