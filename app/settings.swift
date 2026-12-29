// Окно «Настройки» и собственное окошко уведомления.

import AppKit
import SwiftUI

// MARK: настройки

enum ServiceState { case missing, outdated, current }

final class SettingsModel: ObservableObject {
    @Published var service: ServiceState = .missing
    @Published var running = false
    @Published var login = false
    @Published var systemNotes = false     // разрешены ли системные уведомления
    @Published var log: [String] = []
    @Published var notes = notesEnabled() {
        didSet { UserDefaults.standard.set(notes, forKey: NOTES_KEY) }
    }
}

let NOTES_KEY = "notifications"
func notesEnabled() -> Bool { UserDefaults.standard.object(forKey: NOTES_KEY) as? Bool ?? true }

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    let app: AppDelegate

    var body: some View {
        Form {
            Section("Общие") {
                Toggle("Запускать при входе", isOn: Binding(get: { model.login }, set: { _ in app.toggleLogin() }))
            }
            Section("Уведомления") {
                Toggle("Сообщать о блокировке и сбоях", isOn: $model.notes)
                LabeledContent("Разрешение macOS", value: model.systemNotes ? "есть" : "нет")
                if !model.systemNotes {
                    Text("Пока разрешения нет, приложение показывает своё окошко в углу экрана.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                HStack {
                    Button("Показать пробное") { app.testNote() }
                    Button(model.systemNotes ? "Настройки уведомлений macOS…" : "Включить уведомления…") { app.openNotificationSettings() }
                }
            }
            Section("Служба") {
                LabeledContent("Состояние", value: serviceText)
                HStack {
                    Button(model.service == .missing ? "Установить…" : model.service == .outdated ? "Обновить…" : "Переустановить…") { app.installService() }
                    if model.service != .missing { Button("Удалить…", role: .destructive) { app.uninstallService() } }
                }
            }
            Section("Последние события") {
                Text(model.log.isEmpty ? "Журнал пуст" : model.log.joined(separator: "\n"))
                    .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Открыть журнал") { app.openLog() }
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 700)
    }

    var serviceText: String {
        switch model.service {
        case .missing: return "не установлена"
        case .outdated: return "отличается от версии в приложении, обновите"
        case .current: return model.running ? "работает, версия актуальна" : "установлена, но не отвечает"
        }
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
