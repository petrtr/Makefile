import AppKit
import MakeRunnerCore
import SwiftUI
import UniformTypeIdentifiers

/// Панель вывода внизу окна: выбор запуска, статус, вывод, поле ввода.
struct RunConsoleView: View {
    @ObservedObject var project: MakefileProject
    @ObservedObject var session: RunSession
    @State private var input = ""
    /// Показывать набираемый пароль открытым текстом.
    @State private var revealSecret = false
    /// Доступ к окну вывода для кнопки поиска.
    @State private var output = OutputController()
    @FocusState private var inputFocused: Bool
    /// Когда поле ответа последний раз потеряло фокус: при замене поля на поле пароля (и обратно)
    /// SwiftUI создаёт его заново, и фокус надо вернуть.
    @State private var inputBlurredAt: Date?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            // Печатать можно и в поле ниже, и прямо в выводе (щелчок по нему), как в Терминале.
            OutputTextView(session: session, output: session.output, controller: output) { columns in
                project.terminalColumns = columns
            }
            if session.state.isActive {
                Divider()
                inputBar
            } else if session.processAlive {
                Divider()
                backgroundBar
            }
        }
        .onChange(of: session.id) { _ in
            input = ""
            revealSecret = false
            focusIfRequested()
        }
    }

    private func focusIfRequested() {
        // Фокус в поле ответа — только при явном запуске; иначе он уводил бы фокус из списка целей.
        guard session.focusInputOnStart, session.state.isActive else { return }
        DispatchQueue.main.async { inputFocused = true }
    }

    /// Возвращает фокус в поле ответа, если он был там только что (поле пересоздано).
    private func restoreInputFocus() {
        let justLost = inputBlurredAt.map { Date().timeIntervalSince($0) < 0.5 } ?? false
        guard inputFocused || justLost else { return }
        DispatchQueue.main.async { inputFocused = true }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Picker(L("Запуск"), selection: $project.activeRunID) {
                ForEach(project.runs) { run in
                    RunPickerLabel(session: run).tag(Optional(run.id))
                }
            }
            .labelsHidden()
            .frame(maxWidth: 260)
            .help(L("Выбрать запуск"))

            RunStatusView(session: session)

            DiagnosticNavigator(output: session.output)

            Spacer()

            if session.state.isActive {
                Button {
                    session.stop()
                } label: {
                    Label(L("Стоп"), systemImage: "stop.fill")
                }
                .help(L("Остановить, как Ctrl+C (⌘.)"))
            } else {
                Button {
                    project.run(session.request, focusInput: true)
                } label: {
                    Label(L("Ещё раз"), systemImage: "arrow.clockwise")
                }
                .help(L("Запустить %@ снова (⇧⌘R)", session.redactedCommandLine))
            }

            Button {
                output.scrollToEnd()
            } label: {
                Label(L("В конец вывода"), systemImage: "arrow.down.to.line")
                    .labelStyle(.iconOnly)
            }
            .help(L("Прокрутить к концу вывода"))

            Button {
                output.toggleFind()
            } label: {
                Label(L("Поиск по выводу"), systemImage: "magnifyingglass")
                    .labelStyle(.iconOnly)
            }
            .help(L("Поиск по выводу (⌘F). Повторный щелчок скрывает поиск"))

            Menu {
                Button(L("Скопировать вывод")) {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(session.plainText, forType: .string)
                }
                Button(L("Сохранить вывод…")) { saveOutput() }
                Button(L("Очистить вывод")) { session.output.clear() }
                Divider()
                Button(L("Убрать завершённые запуски")) { project.clearFinishedRuns() }
            } label: {
                Label(L("Ещё"), systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(L("Скопировать, сохранить или очистить вывод"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    /// Сохраняет вывод запуска в текстовый файл.
    private func saveOutput() {
        let panel = NSSavePanel()
        panel.title = L("Сохранить вывод")
        panel.allowedContentTypes = [.plainText]
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let stamp = formatter.string(from: session.startedAt)
        panel.nameFieldStringValue = "\(session.title) \(stamp).log"
        panel.directoryURL = project.folder
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let header = "$ \(session.redactedCommandLine)\n# \(project.url.path)\n\n"
        do {
            try (header + session.plainText).write(to: url, atomically: true, encoding: .utf8)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
            Image(systemName: session.looksLikePasswordPrompt ? "lock.fill" : "chevron.right")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Group {
                if session.looksLikePasswordPrompt && !revealSecret {
                    SecureField(L("Пароль (Enter — отправить)"), text: $input)
                } else {
                    TextField(L("Ответ команде (Enter — отправить) или щёлкните по выводу и печатайте там"), text: $input)
                }
            }
            .textFieldStyle(.plain)
            .font(.system(.body, design: .monospaced))
            .focused($inputFocused)
            .onAppear(perform: focusIfRequested)
            .onChange(of: inputFocused) { focused in
                if focused { session.refreshPasswordHint() } else { inputBlurredAt = Date() }
            }
            .onChange(of: session.looksLikePasswordPrompt) { _ in restoreInputFocus() }
            .onSubmit {
                session.sendLine(input)
                input = ""
                revealSecret = false
                inputFocused = true
            }
            .accessibilityLabel(L("Ответ команде"))

            if session.looksLikePasswordPrompt {
                Button {
                    revealSecret.toggle()
                    restoreInputFocus()
                } label: {
                    Label(revealSecret ? L("Скрыть ввод") : L("Показать ввод"),
                          systemImage: revealSecret ? "eye.slash" : "eye")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help(revealSecret ? L("Скрыть набираемый текст") : L("Показать набираемый текст"))
            }

            Button("Ctrl+C") { session.sendInterrupt() }
                .help(L("Отправить прерывание"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    /// make завершился, но запущенные им процессы (сервер в фоне и т.п.) ещё живы.
    private var backgroundBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(L("make завершился, но запущенные им фоновые процессы ещё работают"))
                .font(.callout)
            Spacer()
            Button(L("Завершить")) { session.stop() }
                .help(L("Остановить оставшиеся процессы"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }
}

/// Число ошибок и предупреждений в выводе и переход между ними (⌘' / ⇧⌘', как в Xcode).
/// Отдельный view: он следит за выводом, а остальная шапка при каждой новой строке не перерисовывается.
private struct DiagnosticNavigator: View {
    @ObservedObject var output: RunOutput

    var body: some View {
        let index = output.diagnostics
        if !index.items.isEmpty {
            HStack(spacing: 6) {
                Button {
                    output.selectDiagnostic(forward: true)
                } label: {
                    HStack(spacing: 6) {
                        if index.errorCount > 0 {
                            Label(String(index.errorCount), systemImage: "xmark.octagon.fill")
                                .foregroundStyle(.red)
                        }
                        if index.warningCount > 0 {
                            Label(String(index.warningCount), systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        }
                        if let current = index.current {
                            Text(L("%@ из %@", current + 1, index.items.count))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .labelStyle(.titleAndIcon)
                    .monospacedDigit()
                }
                .buttonStyle(.borderless)
                .help(L("Ошибок: %@, предупреждений: %@. Щелчок — к следующей (⌘')",
                        index.errorCount, index.warningCount))

                ControlGroup {
                    Button {
                        output.selectDiagnostic(forward: false)
                    } label: {
                        Label(L("Предыдущая ошибка"), systemImage: "chevron.up")
                    }
                    .help(L("Предыдущая ошибка или предупреждение (⇧⌘')"))
                    Button {
                        output.selectDiagnostic(forward: true)
                    } label: {
                        Label(L("Следующая ошибка"), systemImage: "chevron.down")
                    }
                    .help(L("Следующая ошибка или предупреждение (⌘')"))
                }
                .labelStyle(.iconOnly)
                .controlSize(.small)
                .fixedSize()
            }
            .font(.callout)
        }
    }
}

/// Строка в списке запусков: имя цели, время и итог.
private struct RunPickerLabel: View {
    @ObservedObject var session: RunSession

    var body: some View {
        Text("\(session.title) · \(session.startedAt.formatted(date: .omitted, time: .standard))\(suffix)")
    }

    private var suffix: String {
        switch session.state {
        case .starting, .running: return L(" · идёт")
        case .finished(0): return " · ✓"
        case let .finished(code): return L(" · код %@", code)
        case .stopped: return L(" · остановлен")
        case .failed: return L(" · ошибка")
        }
    }
}

/// Статус запуска и время выполнения.
struct RunStatusView: View {
    @ObservedObject var session: RunSession

    var body: some View {
        HStack(spacing: 6) {
            icon
            Text(statusText)
                .foregroundStyle(statusColor)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(Self.duration(from: session.startedAt, to: session.endedAt ?? context.date))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var icon: some View {
        switch session.state {
        case .starting, .running: ProgressView().controlSize(.small)
        case .finished(0): Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .finished: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        case .stopped: Image(systemName: "stop.circle.fill").foregroundStyle(.orange)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
        }
    }

    private var statusText: String {
        switch session.state {
        case .starting: return L("Запуск…")
        case .running: return L("Выполняется")
        case .finished(0): return L("Готово")
        case let .finished(code): return L("Ошибка, код %@", code)
        case .stopped: return L("Остановлено")
        case let .failed(message): return message
        }
    }

    private var statusColor: Color {
        switch session.state {
        case .finished(0): return .primary
        case .finished, .failed: return .red
        default: return .primary
        }
    }

    static func duration(from start: Date, to end: Date) -> String {
        let seconds = max(0, Int(end.timeIntervalSince(start)))
        if seconds < 60 { return L("%@ с", seconds) }
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}
