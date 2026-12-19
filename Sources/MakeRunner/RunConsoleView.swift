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
    /// Только что скопировали вывод: кнопка ненадолго показывает галочку.
    @State private var justCopied = false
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
                let canRepeat = project.resolveRun(session.request) != nil
                Button {
                    project.run(session.request, focusInput: true)
                } label: {
                    Label(L("Ещё раз"), systemImage: "arrow.clockwise")
                }
                .disabled(!canRepeat)
                .help(!canRepeat
                      ? L("Исходная команда изменена или удалена")
                      : L("Запустить %@ снова (⇧⌘R)", session.redactedCommandLine))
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

            Button {
                copyOutput()
            } label: {
                Label(L("Скопировать вывод"), systemImage: justCopied ? "checkmark" : "doc.on.doc")
                    .labelStyle(.iconOnly)
            }
            .help(justCopied ? L("Вывод скопирован") : L("Скопировать весь вывод в буфер обмена"))

            Menu {
                Button(L("Скопировать вывод")) { copyOutput() }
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

    /// Кладёт весь вывод запуска в буфер обмена (без цветов и escape-последовательностей).
    private func copyOutput() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(session.plainText, forType: .string)
        justCopied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { justCopied = false }
    }

    /// Сохраняет вывод запуска в текстовый файл.
    private func saveOutput() {
        let panel = NSSavePanel()
        panel.title = L("Сохранить вывод")
        panel.allowedContentTypes = [.plainText]
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let stamp = formatter.string(from: session.startedAt)
        panel.message = L("Известные секретные параметры будут скрыты. Проверьте вывод программ перед отправкой лога.")
        let name = session.exportTitle.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "\(name.prefix(60)) \(stamp).log"
        panel.directoryURL = project.folder
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try session.exportedLog.write(to: url, atomically: true, encoding: .utf8)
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

/// Число ошибок и предупреждений в выводе и переход между ними.
/// Щелчок по числу ошибок — только по ошибкам, по числу предупреждений — только по предупреждениям
/// (с ⇧ — назад); стрелки ˄ ˅ и ⌘' / ⇧⌘' (как в Xcode) — по всем подряд.
/// Отдельный view: он следит за выводом, а остальная шапка при каждой новой строке не перерисовывается.
private struct DiagnosticNavigator: View {
    @ObservedObject var output: RunOutput

    var body: some View {
        let index = output.diagnostics
        if !index.items.isEmpty {
            HStack(spacing: 6) {
                if index.errorCount > 0 {
                    badge(index.errorCount, severity: .error, systemImage: "xmark.octagon.fill", color: .red)
                        .help(L("Ошибок: %@. Щелчок — к следующей ошибке (⌥⌘'), с ⇧ — к предыдущей", index.errorCount))
                }
                if index.warningCount > 0 {
                    badge(index.warningCount, severity: .warning, systemImage: "exclamationmark.triangle.fill",
                          color: .orange)
                        .help(L("Предупреждений: %@. Щелчок — к следующему, с ⇧ — к предыдущему", index.warningCount))
                }
                if let position = index.position {
                    Text(L("%@ из %@", position.index, position.total))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                ControlGroup {
                    Button {
                        output.selectDiagnostic(forward: false)
                    } label: {
                        Label(L("Предыдущая ошибка или предупреждение"), systemImage: "chevron.up")
                    }
                    .help(L("Предыдущая ошибка или предупреждение (⇧⌘')"))
                    Button {
                        output.selectDiagnostic(forward: true)
                    } label: {
                        Label(L("Следующая ошибка или предупреждение"), systemImage: "chevron.down")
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

    /// Число ошибок (предупреждений). Щелчок — переход только по ним; выделено, если сейчас идём по ним.
    private func badge(_ count: Int, severity: Diagnostic.Severity, systemImage: String, color: Color) -> some View {
        let active = output.diagnostics.current != nil && output.diagnostics.filter == severity
        return Button {
            let backward = NSEvent.modifierFlags.contains(.shift)
            output.selectDiagnostic(forward: !backward, only: severity)
        } label: {
            Label(String(count), systemImage: systemImage)
                .labelStyle(.titleAndIcon)
                .monospacedDigit()
                .foregroundStyle(color)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(color.opacity(active ? 0.18 : 0), in: RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.borderless)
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
