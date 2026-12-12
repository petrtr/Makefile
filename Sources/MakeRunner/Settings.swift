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

/// Окно настроек (⌘,).
struct SettingsView: View {
    @AppStorage(EditorLauncher.commandKey) private var editorCommand = ""
    @ObservedObject private var store = AppStore.shared
    /// Откуда взято окружение команд; nil — ещё читается.
    @State private var environmentSource: ShellEnvironment.Source?
    @State private var reloadingEnvironment = false
    @AppStorage(FinderDefaults.autoAssignKey) private var assignOpenedFiles = true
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
            Toggle(L("Открывать в MakeRunner каждый открытый в нём Makefile"), isOn: $assignOpenedFiles)
            Text(L("У Makefile нет расширения, поэтому macOS не может назначить приложение сразу для всех таких файлов. MakeRunner назначает себя для каждого файла, который вы в нём открыли: дальше двойной клик по этому файлу откроет MakeRunner. Вручную то же делает Finder: «Свойства» (⌘I) → «Открывать в программе»."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(L("Назначить для недавних файлов")) { assignRecent() }
                    .disabled(AppStore.shared.recent.isEmpty && AppStore.shared.projects.isEmpty)
                Spacer()
            }
            HStack(alignment: .firstTextBaseline) {
                Text(mkStatus)
                    .font(.callout)
                    .id(finderRefresh)
                Spacer()
                Button(L("Открывать *.mk в MakeRunner")) { assignMk() }
                    .disabled(FinderDefaults.ownsMkFiles)
                    .id(finderRefresh)
            }
            if let finderStatus {
                Text(finderStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var mkStatus: String {
        if FinderDefaults.ownsMkFiles { return L("Файлы *.mk открываются в MakeRunner.") }
        if let name = FinderDefaults.mkHandlerName { return L("Файлы *.mk открываются в «%@».", name) }
        return L("Для файлов *.mk приложение не назначено.")
    }

    private func assignRecent() {
        let store = AppStore.shared
        var files = store.projects.map(\.url)
        for url in store.recent where !files.contains(url) { files.append(url) }
        Task {
            let done = await FinderDefaults.assign(files)
            finderStatus = L("Назначено файлов: %@ из %@.", done, files.count)
        }
    }

    private func assignMk() {
        Task {
            do {
                try await FinderDefaults.assignMkFiles()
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
