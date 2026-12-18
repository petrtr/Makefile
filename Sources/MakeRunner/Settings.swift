import AppKit
import MakeRunnerCore
import SwiftUI
import UniformTypeIdentifiers

/// Открытие файла в редакторе на нужной строке.
enum EditorLauncher {
    /// Ключ настройки: команда редактора с подстановками {file} и {line}.
    static let commandKey = "editorCommand"

    @MainActor
    static func open(_ file: URL, line: Int?) {
        // 1. Команда из настроек, например `code -g {file}:{line}`.
        let command = (UserDefaults.standard.string(forKey: commandKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !command.isEmpty {
            runCommand(command, file: file, line: line ?? 1)
            return
        }

        // 2. Приложение для простого текста (у Makefile нет расширения, «по умолчанию» он может
        //    открыться в Xcode или не открыться вовсе).
        let app = NSWorkspace.shared.urlForApplication(toOpen: .plainText)
        // VS Code умеет открыть файл сразу на строке.
        if let line, let app, Bundle(url: app)?.bundleIdentifier == "com.microsoft.VSCode",
           let url = URL(string: "vscode://file" + (file.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file.path) + ":\(line)") {
            NSWorkspace.shared.open(url)
            return
        }
        if let app {
            NSWorkspace.shared.open([file], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(file)
        }
    }

    private static func runCommand(_ template: String, file: URL, line: Int) {
        let script = template
            .replacingOccurrences(of: "{file}", with: MakefileProject.shellQuote(file.path))
            .replacingOccurrences(of: "{line}", with: String(line))
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", script]
            // PATH из login-shell: там обычно лежат `code`, `subl` и т.п.
            p.environment = ShellEnvironment.environment
            p.currentDirectoryURL = file.deletingLastPathComponent()
            let errors = Pipe()
            p.standardError = errors
            p.standardOutput = FileHandle.nullDevice
            let stderr: Data
            do {
                try p.run()
                // Сначала читаем: если ошибок больше, чем вмещает канал, команда ждала бы нас вечно.
                stderr = errors.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
            } catch {
                let message = error.localizedDescription
                Task { @MainActor in report(script, message) }
                return
            }
            guard p.terminationStatus != 0 else { return }
            let message = String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let text = message.isEmpty ? L("Код завершения %@", p.terminationStatus) : message
            Task { @MainActor in report(script, text) }
        }
    }

    @MainActor
    private static func report(_ script: String, _ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("Не удалось открыть редактор")
        alert.informativeText = L("Команда: %@\n\n%@\n\nКоманду можно изменить в настройках (⌘,).", script, message.prefix(500))
        alert.runModal()
    }
}

/// Открытие папки в терминале: Терминал macOS или другой, выбранный в настройках.
enum TerminalLauncher {
    /// Ключ настройки: bundle id приложения терминала.
    static let appKey = "terminalApp"
    static let defaultApp = "com.apple.Terminal"

    struct App: Hashable, Identifiable {
        let id: String
        let name: String
    }

    /// Терминалы, которые открывают окно в папке, если передать им папку (`open -a iTerm папка`).
    static let known: [App] = [
        App(id: "com.apple.Terminal", name: "Terminal"),
        App(id: "com.googlecode.iterm2", name: "iTerm"),
        App(id: "com.mitchellh.ghostty", name: "Ghostty"),
        App(id: "dev.warp.Warp-Stable", name: "Warp"),
        App(id: "net.kovidgoyal.kitty", name: "kitty"),
        App(id: "com.github.wez.wezterm", name: "WezTerm"),
    ]

    /// Установленные из известных терминалов (Терминал macOS есть всегда).
    static var installed: [App] {
        known.filter { $0.id == defaultApp || NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.id) != nil }
    }

    @MainActor
    static func open(_ folder: URL) {
        let chosen = UserDefaults.standard.string(forKey: appKey) ?? defaultApp
        let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: chosen)
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: defaultApp)
        guard let app else { return NSSound.beep() }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([folder], withApplicationAt: app, configuration: configuration) { _, error in
            guard let error else { return }
            let message = error.localizedDescription
            Task { @MainActor in
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = L("Не удалось открыть терминал")
                alert.informativeText = L("Папка: %@\n\n%@\n\nТерминал можно выбрать в настройках (⌘,).", folder.path, message)
                alert.runModal()
            }
        }
    }
}

/// Окно настроек (⌘,).
struct SettingsView: View {
    @AppStorage(EditorLauncher.commandKey) private var editorCommand = ""
    @AppStorage(TerminalLauncher.appKey) private var terminalApp = TerminalLauncher.defaultApp
    @ObservedObject private var store = AppStore.shared
    /// Откуда взято окружение команд; nil — ещё читается.
    @State private var environmentSource: ShellEnvironment.Source?
    @State private var reloadingEnvironment = false
    /// Результат последнего назначения в разделе «Двойной клик в Finder».
    @State private var finderStatus: String?
    /// Меняется после назначения, чтобы перечитать, кто открывает *.mk.
    @State private var finderRefresh = 0

    var body: some View {
        Form {
            Section {
                TextField(L("Команда редактора"), text: $editorCommand, prompt: Text("code -g {file}:{line}"))
                    .font(.system(.body, design: .monospaced))
                Text(L("{file} — путь к файлу, {line} — строка цели. Например: code -g {file}:{line}, subl {file}:{line}, xed -l {line} {file}. Если поле пустое, файл открывается в приложении для текста по умолчанию."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text(L("Открывать Makefile в редакторе"))
            }

            Section {
                Picker(L("Приложение"), selection: $terminalApp) {
                    ForEach(TerminalLauncher.installed) { app in
                        Text(app.name).tag(app.id)
                    }
                }
                Text(L("Кнопка «Терминал» на панели инструментов и «Файл → Открыть в Терминале» (⌥⌘T) открывают окно терминала в папке Makefile."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text(L("Терминал"))
            }

            Section {
                finderSection
            } header: {
                Text(L("Двойной клик в Finder"))
            }

            Section {
                HStack(alignment: .firstTextBaseline) {
                    Text(environmentSource.map(Self.describe) ?? L("Читается…"))
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(L("Перечитать окружение")) { reloadEnvironment() }
                        .disabled(reloadingEnvironment || environmentSource == nil)
                }
                Text(L("make запускается с переменными окружения вашей оболочки (PATH, nvm, pyenv…). Если вы поменяли .zprofile или .zshrc, перечитайте окружение: изменения подействуют на следующие запуски."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text(L("Окружение команд"))
            }

            Section {
                if store.trustedPaths.isEmpty {
                    Text(L("Доверенных файлов нет."))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(store.trustedPaths, id: \.self) { path in
                        HStack {
                            Text(path)
                                .font(.callout)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(path)
                            Spacer()
                            Button(L("Отозвать")) { store.untrust(path) }
                        }
                    }
                    Button(L("Отозвать у всех")) { store.resetTrust() }
                }
                Text(L("Для этих файлов make сам читает Makefile: список целей из подключённых файлов, «Вычислить», пробный прогон. Доверие привязано к пути: если файл изменится, например после git pull, make прочитает уже новую версию."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text(L("Доверенные файлы"))
            }
        }
        .formStyle(.grouped)
        .onAppear {
            DispatchQueue.global(qos: .userInitiated).async {
                let source = ShellEnvironment.source
                DispatchQueue.main.async { environmentSource = source }
            }
        }
        .frame(width: 520)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var finderSection: some View {
        if FinderDefaults.appURL == nil {
            Text(L("Доступно, когда MakeRunner запущен как приложение (make run или make install), а не через swift run."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            HStack(alignment: .firstTextBaseline) {
                Text(finderHandlerStatus)
                    .font(.callout)
                    .id(finderRefresh)
                Spacer()
                Button(L("Открывать в MakeRunner")) { makeDefault() }
                    .disabled(FinderDefaults.isDefault)
                    .id(finderRefresh)
            }
            Text(L("Для Makefile, GNUmakefile и файлов *.mk. Вернуть другое приложение можно в Finder: «Свойства» (⌘I) → «Открывать в программе» → «Изменить всё»."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let finderStatus {
                Text(finderStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var finderHandlerStatus: String {
        if FinderDefaults.isDefault { return L("Makefile открываются в MakeRunner.") }
        if let name = FinderDefaults.currentHandlerName { return L("Makefile открываются в «%@».", name) }
        return L("Для Makefile приложение не назначено.")
    }

    private func makeDefault() {
        Task {
            do {
                try await FinderDefaults.makeDefault()
                finderStatus = nil
            } catch {
                finderStatus = L("Не удалось назначить: %@", error.localizedDescription)
            }
            finderRefresh += 1
        }
    }

    private func reloadEnvironment() {
        reloadingEnvironment = true
        environmentSource = nil
        DispatchQueue.global(qos: .userInitiated).async {
            ShellEnvironment.reload()
            let source = ShellEnvironment.source
            DispatchQueue.main.async {
                environmentSource = source
                reloadingEnvironment = false
            }
        }
    }

    private static func describe(_ source: ShellEnvironment.Source) -> String {
        switch source {
        case let .interactiveShell(shell):
            return L("Окружение взято из интерактивной оболочки %@, как в Терминале.", shell)
        case let .loginShellPath(shell):
            return L("Интерактивная оболочка %@ не ответила за 6 секунд (например, .zshrc запускает tmux): взят только PATH из login-оболочки, без .zshrc.", shell)
        case .fallback:
            return L("Оболочка не ответила: используется PATH приложения и стандартные папки Homebrew.")
        }
    }
}
