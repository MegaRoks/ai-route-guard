// Окно «Настройки» и собственное окошко уведомления.

import AppKit
import SwiftUI

// MARK: настройки

enum ServiceState { case missing, outdated, current }

final class SettingsModel: ObservableObject {
    @Published var service: ServiceState = .missing
    @Published var running = false
    @Published var paused = false          // защиту выключили при выходе
    @Published var login = false
    @Published var systemNotes = false     // разрешены ли системные уведомления
    @Published var serviceVersion = ""
    @Published var vpnID = DEFAULT_VPN
    @Published var vpns: [String] = []
    @Published var canChooseVPN = false    // служба старой версии выбирать VPN не умеет
    @Published var log: [String] = []
    @Published var notes = notesEnabled() {
        didSet { UserDefaults.standard.set(notes, forKey: NOTES_KEY) }
    }
}

let NOTES_KEY = "notifications"
func notesEnabled() -> Bool { UserDefaults.standard.object(forKey: NOTES_KEY) as? Bool ?? true }

// Окно с вкладками в шапке, как в настройках обычных приложений macOS.
func makeSettingsWindow(_ model: SettingsModel, _ app: AppDelegate) -> NSWindow {
    let tabs = NSTabViewController()
    tabs.tabStyle = .toolbar
    func add<V: View>(_ title: String, _ symbol: String, _ view: V) {
        let c = NSHostingController(rootView: view)
        c.sizingOptions = .preferredContentSize
        c.title = title
        let item = NSTabViewItem(viewController: c)
        item.label = title
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        tabs.addTabViewItem(item)
    }
    add("Основные", "gearshape", GeneralTab(model: model, app: app))
    add("Журнал", "list.bullet.rectangle", LogTab(model: model, app: app))
    add("О программе", "info.circle", AboutTab(model: model))
    let w = NSWindow(contentViewController: tabs)
    w.styleMask = [.titled, .closable, .miniaturizable]
    w.toolbarStyle = .preference
    w.isReleasedWhenClosed = false
    w.center()
    return w
}

let TAB_WIDTH: CGFloat = 540

struct GeneralTab: View {
    @ObservedObject var model: SettingsModel
    let app: AppDelegate

    var body: some View {
        Form {
            Section {
                Toggle("Запускать при входе", isOn: Binding(get: { model.login }, set: { _ in app.toggleLogin() }))
                Toggle("Сообщать о блокировке и сбоях", isOn: $model.notes)
                if model.notes && !model.systemNotes {
                    LabeledContent("Уведомления выключены в macOS") { Button("Включить…") { app.openNotificationSettings() } }
                }
            }
            Section {
                Picker("VPN для ИИ", selection: Binding(get: { model.vpnID }, set: { id in DispatchQueue.main.async { app.chooseVPN(id) } })) {
                    ForEach(choices, id: \.self) { id in
                        Text(displayName(id) + (model.vpns.contains(id) ? "" : " — не найден")).tag(id)
                    }
                }
                .disabled(!model.canChooseVPN)
            } footer: {
                Text("В списке только поддерживаемые VPN-клиенты.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("Служба") {
                LabeledContent("Состояние", value: serviceText)
                HStack {
                    Button(model.service == .missing ? "Установить…" : model.service == .outdated ? "Обновить…" : "Переустановить…") { app.installService() }
                    if model.service != .missing { Button("Удалить…", role: .destructive) { app.uninstallService() } }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: TAB_WIDTH, height: 400)
    }

    // Выбранный VPN остаётся в списке, даже если его удалили из системы
    var choices: [String] { model.vpns.contains(model.vpnID) ? model.vpns : [model.vpnID] + model.vpns }

    var serviceText: String {
        switch model.service {
        case .missing: return "не установлена"
        case .outdated: return "отличается от версии в приложении, обновите"
        case .current: return model.paused ? "защита выключена" : model.running ? "работает" : "установлена, но не отвечает"
        }
    }
}

struct LogTab: View {
    @ObservedObject var model: SettingsModel
    let app: AppDelegate

    var body: some View {
        VStack(alignment: .trailing, spacing: 12) {
            ScrollView {
                Text(model.log.isEmpty ? "Журнал пуст" : model.log.reversed().joined(separator: "\n"))
                    .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Text("Новые записи сверху").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Открыть файл журнала") { app.openLog() }
            }
        }
        .padding(20)
        .frame(width: TAB_WIDTH, height: 420)
    }
}

struct AboutTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        VStack(spacing: 6) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 96, height: 96)
            Text("AI Route Guard").font(.title2.bold())
            Text("Версия \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")")
                .foregroundStyle(.secondary).textSelection(.enabled)
            if !model.serviceVersion.isEmpty {
                Text("Служба \(model.serviceVersion)").foregroundStyle(.secondary)
            }
            Text("Пускает Claude и ChatGPT только через выбранный VPN: \(displayName(model.vpnID)). Нет его — трафик к ним блокируется.")
                .multilineTextAlignment(.center).padding(.top, 8)
            Link("Версии и изменения", destination: URL(string: RELEASES_URL)!)
                .padding(.top, 4)
        }
        .padding(24)
        .frame(width: TAB_WIDTH, height: 310)
    }
}

// MARK: окошко уведомления

struct NoteView: View {
    let title: String
    let text: String
    let buttons: [NoteButton]
    let press: (NoteButton) -> Void
    let close: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
                if !buttons.isEmpty {
                    HStack { ForEach(buttons, id: \.rawValue) { b in Button(b.title) { press(b) } } }.padding(.top, 6)
                }
            }
            Spacer(minLength: 0)
            Button(action: close) { Image(systemName: "xmark") }
                .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Закрыть")
        }
        .padding(14)
        .frame(width: 360, alignment: .leading)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color(nsColor: .separatorColor)))
    }
}

// Окошки стоят столбиком в правом верхнем углу. Не забирают фокус и видны на всех рабочих столах.
final class NotePanels {
    private var panels: [(id: String, panel: NSPanel)] = []

    func show(id: String, title: String, text: String, buttons: [NoteButton], autoClose: TimeInterval?, press: @escaping (NoteButton) -> Void) {
        close(id)
        let view = NoteView(title: title, text: text, buttons: buttons,
                            press: { [weak self] b in self?.close(id); press(b) },
                            close: { [weak self] in self?.close(id) })
        let host = NSHostingView(rootView: view)
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panels.append((id, panel))
        layout()
        panel.orderFrontRegardless()
        if let t = autoClose {
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self, weak panel] in
                guard let self = self, let panel = panel, self.panels.contains(where: { $0.panel === panel }) else { return }
                self.close(id)
            }
        }
    }

    func close(_ id: String) {
        for p in panels where p.id == id { p.panel.close() }
        panels.removeAll { $0.id == id }
        layout()
    }

    private func layout() {
        guard let area = NSScreen.screens.first?.visibleFrame else { return }
        var top = area.maxY - 12
        for p in panels {
            p.panel.setFrameTopLeftPoint(NSPoint(x: area.maxX - p.panel.frame.width - 12, y: top))
            top -= p.panel.frame.height + 10
        }
    }
}
