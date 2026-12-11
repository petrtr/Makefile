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
            do {
                try p.run()
                p.waitUntilExit()
            } catch {
                let message = error.localizedDescription
                Task { @MainActor in report(script, message) }
                return
            }
            guard p.terminationStatus != 0 else { return }
            let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let text = message.isEmpty ? "Код завершения \(p.terminationStatus)" : message
            Task { @MainActor in report(script, text) }
        }
    }

    @MainActor
    private static func report(_ script: String, _ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Не удалось открыть редактор"
        alert.informativeText = "Команда: \(script)\n\n\(message.prefix(500))\n\nКоманду можно изменить в настройках (⌘,)."
        alert.runModal()
    }
}

/// Окно настроек (⌘,).
struct SettingsView: View {
    @AppStorage(EditorLauncher.commandKey) private var editorCommand = ""
    @State private var trustReset = false

    var body: some View {
        Form {
            Section {
                TextField("Команда редактора", text: $editorCommand, prompt: Text("code -g {file}:{line}"))
                    .font(.system(.body, design: .monospaced))
                Text("{file} — путь к файлу, {line} — строка цели. Например: code -g {file}:{line}, subl {file}:{line}, xed -l {line} {file}. Если поле пустое, файл открывается в приложении для текста по умолчанию.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text("Открывать Makefile в редакторе")
            }

            Section {
                HStack {
                    Text("make -p разрешён для Makefile, которым вы доверились.")
                        .font(.callout)
                    Spacer()
                    Button(trustReset ? "Сброшено" : "Сбросить доверие") {
                        UserDefaults.standard.removeObject(forKey: "trustedMakefiles")
                        trustReset = true
                    }
                    .disabled(trustReset)
                }
            } header: {
                Text("Доверенные файлы")
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .padding(.vertical, 8)
    }
}
