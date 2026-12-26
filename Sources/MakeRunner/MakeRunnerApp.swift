import AppKit
import MakeRunnerCore
import SwiftUI

@main
struct MakeRunnerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = AppStore.shared

    init() {
        LegacyDefaults.migrate()
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    var body: some Scene {
        WindowGroup(AppDelegate.windowTitle, id: "main", for: UUID.self) { $windowID in
            ContentView(windowID: windowID)
                .environmentObject(store)
                .frame(minWidth: 760, minHeight: 460)
                .handlesExternalEvents(preferring: store.activeWindowID == windowID ? ["*"] : [], allowing: ["*"])
                .onOpenURL { url in
                    if url.isFileURL { store.open(url, in: windowID) }
                }
        } defaultValue: {
            store.activeWindowID
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(L("Новое окно")) { store.newWindow() }
                    .keyboardShortcut("n")
                Button(L("Открыть Makefile…")) { store.showOpenPanel(in: store.activeWindowID) }
                    .keyboardShortcut("o")
                RecentMakefilesMenu(recent: store.recent) { store.openInNewWindow($0) }
            }
            CommandGroup(after: .newItem) {
                Button(L("Перечитать Makefile")) {
                    if let p = store.selectedProject { Task { await p.reload() } }
                }
                .keyboardShortcut("r")
                .disabled(store.selectedProject == nil)
                // Пока открыт один файл, ⌘W остаётся у «Закрыть окно».
                Button(L("Закрыть Makefile")) {
                    if let p = store.selectedProject { store.close(p) }
                }
                .keyboardShortcut(store.activeWindow.projects.count > 1 ? KeyboardShortcut("w") : nil)
                .disabled(store.selectedProject == nil)
                Divider()
                Button(L("Открыть в Терминале")) { store.selectedProject?.openInTerminal() }
                    .keyboardShortcut("t", modifiers: [.command, .option])
                    .disabled(store.selectedProject == nil)
                Button(L("Показать в Finder")) { store.selectedProject?.revealInFinder() }
                    .disabled(store.selectedProject == nil)
            }
            CommandMenu(L("Запуск")) {
                Button(L("Запустить выбранную цель")) { RunCommands.runSelected() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(store.selectedProject == nil)
                Button(L("Запустить снова")) { RunCommands.runAgain() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(store.selectedProject == nil)
                Button(L("Остановить")) { RunCommands.stop() }
                    .keyboardShortcut(".", modifiers: .command)
                    .disabled(store.selectedProject == nil)
                Button(L("Быстрый запуск…")) { store.selectedProject?.showQuickRun = true }
                    .keyboardShortcut("k", modifiers: .command)
                    .disabled(store.selectedProject == nil)
                Button(L("Новая своя команда")) { store.selectedProject?.addCustomCommand() }
                    .disabled(store.selectedProject == nil)
                Divider()
                Button(L("Следующая ошибка или предупреждение")) { RunCommands.showDiagnostic(forward: true) }
                    .keyboardShortcut("'", modifiers: .command)
                    .disabled(store.selectedProject == nil)
                Button(L("Предыдущая ошибка или предупреждение")) { RunCommands.showDiagnostic(forward: false) }
                    .keyboardShortcut("'", modifiers: [.command, .shift])
                    .disabled(store.selectedProject == nil)
                Button(L("Следующая ошибка")) { RunCommands.showDiagnostic(forward: true, only: .error) }
                    .keyboardShortcut("'", modifiers: [.command, .option])
                    .disabled(store.selectedProject == nil)
                Button(L("Предыдущая ошибка")) { RunCommands.showDiagnostic(forward: false, only: .error) }
                    .keyboardShortcut("'", modifiers: [.command, .option, .shift])
                    .disabled(store.selectedProject == nil)
                Divider()
                Button(L("Обзор Makefile")) { store.selectedProject?.selection = MakefileProject.overviewTag }
                    .keyboardShortcut("0", modifiers: .command)
                    .disabled(store.selectedProject == nil)
            }
        }

        Settings {
            SettingsView()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    static let windowTitle = "MakeRunner"
    @MainActor static var isTerminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Нужно при запуске без .app (swift run): иначе нет иконки в Dock и меню.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        // После смены окна системное «Закрыть окно» иногда перехватывает ⌘W у
        // «Закрыть Makefile». В окне с несколькими файлами сначала закрываем один.
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
                  event.characters?.lowercased() == "w" || event.charactersIgnoringModifiers?.lowercased() == "w"
            else { return event }
            let store = AppStore.shared
            guard let window = event.window, window === WindowEvents.Observer.window(for: store.activeWindowID),
                  window.attachedSheet == nil, store.activeWindow.projects.count > 1,
                  let project = store.selectedProject else { return event }
            store.close(project)
            return nil
        }
        // PATH из login-shell считаем заранее, чтобы первый запуск не ждал.
        DispatchQueue.global(qos: .utility).async { _ = ShellEnvironment.environment }
        // Один раз предлагаем открывать Makefile из Finder в MakeRunner (после того как окно появится).
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { FinderDefaults.offerOnce() }
    }

    /// Выход при идущих командах — только после подтверждения.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let running = RunSession.alive.values
        guard !running.isEmpty else { return .terminateNow }
        let names = running.map(\.title).sorted().joined(separator: ", ")
        let alert = NSAlert()
        alert.messageText = L("Остановить запущенные команды и выйти?")
        alert.informativeText = L("Ещё работают: %@.", names)
        alert.addButton(withTitle: L("Остановить и выйти"))
        alert.addButton(withTitle: L("Отмена"))
        guard alert.runModal() == .alertFirstButtonReturn else {
            let store = AppStore.shared
            store.presentWindow?(store.activeWindowID)
            return .terminateCancel
        }
        // Ждём до 3 секунд, пока команды завершатся по SIGTERM, остальных добиваем SIGKILL.
        let sessions = Array(running)
        sessions.forEach { $0.beginTermination() }
        Self.finishTermination(sessions, deadline: Date().addingTimeInterval(3))
        return .terminateLater
    }

    @MainActor
    private static func finishTermination(_ sessions: [RunSession], deadline: Date) {
        Task { @MainActor in
            while Date() < deadline && sessions.contains(where: { $0.isGroupAlive }) {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            sessions.forEach { $0.killNow() }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Закрытие окон при ⌘Q не должно менять состав сохранённой сессии.
        Self.isTerminating = true
        ProjectMemoryStore.flushPending()
        RunSession.alive.values.forEach { $0.terminateNow() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

/// Действия меню «Запуск». Смотрят на выбранный файл и цель в момент вызова.
@MainActor
enum RunCommands {
    private static var project: MakefileProject? { AppStore.shared.selectedProject }

    /// Запускает цель, выбранную в списке (или показанную в карточке).
    static func runSelected() {
        if let project, let id = project.selection.flatMap(MakefileProject.commandID(fromTag:)) {
            return project.runCustomCommand(id: id)
        }
        guard let project, let name = project.selection, name != MakefileProject.overviewTag,
              project.target(named: name) != nil else { return NSSound.beep() }
        project.runTarget(name)
    }

    /// Повторяет запуск, показанный в панели вывода, с теми же параметрами.
    static func runAgain() {
        guard let project, let run = project.activeRun ?? project.runs.first else { return NSSound.beep() }
        project.run(run.request, focusInput: true)
    }

    /// Останавливает запуск в панели вывода (или оставшиеся после него фоновые процессы).
    static func stop() {
        guard let run = project?.activeRun, run.state.isActive || run.processAlive else { return NSSound.beep() }
        run.stop()
    }

    /// Переходит к следующей или предыдущей ошибке (предупреждению) в выводе панели.
    static func showDiagnostic(forward: Bool, only severity: Diagnostic.Severity? = nil) {
        if project?.activeRun?.output.selectDiagnostic(forward: forward, only: severity) != true { NSSound.beep() }
    }
}

/// До выпуска приложение называлось local.makerunner.MakeRunner. Настройки, история и доверенные файлы
/// лежали под этим именем: один раз переносим их, не затирая уже сохранённое под новым.
enum LegacyDefaults {
    static let oldDomain = "local.makerunner.MakeRunner"
    private static let doneKey = "migratedFromLegacyDomain"

    static func migrate() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKey) else { return }
        defaults.set(true, forKey: doneKey)
        guard Bundle.main.bundleIdentifier != oldDomain,
              let old = defaults.persistentDomain(forName: oldDomain) else { return }
        for (key, value) in old where defaults.object(forKey: key) == nil {
            defaults.set(value, forKey: key)
        }
    }
}
