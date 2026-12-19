import AppKit
import MakeRunnerCore
import SwiftUI

/// Карточка своей команды: название, текст команды, запуск.
/// Команда выполняется в папке Makefile оболочкой пользователя, как если бы её набрали в Терминале:
/// работают `|`, `2>&1`, `&&`, `grep`, `tail` и всё остальное.
struct CustomCommandView: View {
    @ObservedObject var project: MakefileProject
    let command: CustomCommand

    @State private var name: String
    @FocusState private var nameFocused: Bool

    init(project: MakefileProject, command: CustomCommand) {
        self.project = project
        self.command = command
        _name = State(initialValue: command.name)
    }

    private var key: String { MakefileProject.commandTag(command.id) }

    /// Команда с несохранённой правкой: запускается именно она.
    private var edited: CustomCommand {
        project.editedCommand(id: command.id) ?? command
    }

    private var isModified: Bool { project.draft(for: key) != nil }

    private var run: RunSession? { project.latestRun(forCommand: command) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header

                DetailSection(L("Команда")) {
                    CommandDraftEditor(project: project, key: key, original: command.command,
                                       modifiedNote: L("Изменено и не сохранено: запустится эта версия. Сохраните или верните сохранённую."))
                    if let target = command.sourceTarget, !edited.secretBindings.isEmpty {
                        let slots = edited.secretBindings.map { "$\($0.position) = \($0.name)" }.joined(separator: ", ")
                        Text(L("Из параметров цели %@ при запуске подставляются %@.", target, slots))
                            .font(.caption)
                    }
                    Text(L("Выполняется в папке %@ оболочкой %@, как в Терминале: работают конвейеры, перенаправления (2>&1), && и любые программы.", project.folder.path, shellName))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    if !project.makeChoosesThisFile && edited.command.contains("make") {
                        Label(L("make без -f выберет в этой папке другой файл. Чтобы запускать этот, пишите: make -f %@ …", project.url.lastPathComponent),
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                actions

                DetailSection(L("Примеры")) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Self.examples, id: \.self) { example in
                            Button {
                                project.setDraft(example, for: key, original: command.command)
                            } label: {
                                Text(example)
                                    .font(.system(.callout, design: .monospaced))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(L("Подставить в поле команды"))
                        }
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // Название сохраняется сразу, текст команды — только кнопкой «Сохранить».
        .onChange(of: name) { _ in
            guard var saved = project.customCommand(id: command.id) else { return }
            saved.name = name
            project.updateCustomCommand(saved)
        }
        .onAppear {
            // Новая команда: сразу можно печатать название.
            if command.name.isEmpty { nameFocused = true }
        }
    }

    static let examples = [
        // Код именно make, даже если grep не нашёл строк или tail завершился успешно.
        #"/bin/zsh -f -c 'make check 2>&1 | grep -E "error:|failed|passed at|Executed|BUILD" | tail -30; exit $pipestatus[1]'"#,
        #"/bin/zsh -f -c 'make test 2>&1 | tail -50; exit $pipestatus[1]'"#,
        "make clean && make build",
        "git status --short",
    ]

    private var shellName: String {
        URL(fileURLWithPath: RunSession.commandShell(ProcessInfo.processInfo.environment["SHELL"])).lastPathComponent
    }

    private func start() {
        project.runCustomCommand(id: command.id)
    }

    // MARK: Части

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            TextField(L("Название команды"), text: $name)
                .textFieldStyle(.plain)
                .font(.largeTitle.weight(.semibold))
                .focused($nameFocused)
                .accessibilityLabel(L("Название команды"))
            Spacer()
            if let run { RunBadge(session: run) }
        }
    }

    private var actions: some View {
        HStack(spacing: 10) {
            if let run {
                RunOrStopButton(session: run, canRun: edited.isRunnable, start: start)
            } else {
                RunCommandButton(canRun: edited.isRunnable, start: start)
            }

            if isModified {
                Button {
                    project.saveDraft(ofCommand: command.id)
                } label: {
                    Label(L("Сохранить"), systemImage: "square.and.arrow.down")
                }
                .disabled(!edited.isRunnable)
                .help(L("Сохранить изменённую команду вместо прежней"))
                Button {
                    project.saveDraftAsNew(for: key, name: L("%@ (копия)", command.title))
                } label: {
                    Label(L("Сохранить как новую"), systemImage: "plus.square.on.square")
                }
                .disabled(!edited.isRunnable)
                .help(L("Сохранить изменённую команду отдельной командой, а эту оставить как была"))
            }

            Button {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(project.shellCommand(for: project.memory.request(for: edited)), forType: .string)
            } label: {
                Label(L("Скопировать"), systemImage: "doc.on.doc")
            }
            .disabled(!edited.isRunnable)
            .help(L("Скопировать команду вместе с переходом в папку Makefile"))

            Button {
                project.openInTerminal()
            } label: {
                Label(L("Терминал"), systemImage: "terminal")
            }
            .help(L("Открыть Терминал в папке Makefile (⌥⌘T)"))

            Spacer()

            Button(role: .destructive) {
                project.deleteCustomCommand(id: command.id)
            } label: {
                Label(L("Удалить"), systemImage: "trash")
            }
            .help(L("Удалить эту команду"))
        }
    }
}

/// Поле команды с черновиком: правка не сохраняется сама, поле и пометка показывают, что команда
/// отличается от исходной, «Вернуть» возвращает исходную.
struct CommandDraftEditor: View {
    @ObservedObject var project: MakefileProject
    /// Ключ черновика: имя цели или `commandTag` своей команды.
    let key: String
    let original: String
    let modifiedNote: String

    private var text: Binding<String> {
        Binding(get: { project.draft(for: key) ?? original },
                set: { project.setDraft($0, for: key, original: original) })
    }

    var body: some View {
        let current = project.draft(for: key) ?? original
        let modified = current != original
        let lines = max(1, current.components(separatedBy: "\n").count)
        VStack(alignment: .leading, spacing: 6) {
            CommandTextEditor(text: text)
                .padding(6)
                .frame(height: min(160, CGFloat(lines) * 18 + 16))
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(modified ? Color.orange.opacity(0.08) : Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(modified ? Color.orange : Color(nsColor: .separatorColor), lineWidth: modified ? 2 : 1))
                .accessibilityLabel(L("Команда"))
            if modified {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Label(modifiedNote, systemImage: "pencil.circle.fill")
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button {
                        project.setDraft(nil, for: key, original: original)
                    } label: {
                        Label(L("Вернуть"), systemImage: "arrow.uturn.backward")
                    }
                    .controlSize(.small)
                    .help(L("Вернуть исходную команду: %@", original))
                }
                .font(.caption)
                Text(L("Исходная: %@", original))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
        }
    }
}

/// «Запустить» или, пока команда идёт, «Стоп». Следит за запуском, чтобы кнопка менялась, когда он кончится.
private struct RunOrStopButton: View {
    @ObservedObject var session: RunSession
    let canRun: Bool
    let start: () -> Void

    var body: some View {
        if session.state.isActive {
            Button {
                session.stop()
            } label: {
                Label(L("Стоп"), systemImage: "stop.fill")
            }
            .help(L("Остановить, как Ctrl+C (⌘.)"))
        } else {
            RunCommandButton(canRun: canRun, start: start)
        }
    }
}

private struct RunCommandButton: View {
    let canRun: Bool
    let start: () -> Void

    var body: some View {
        Button(action: start) {
            Label(L("Запустить"), systemImage: "play.fill")
        }
        .disabled(!canRun)
        .help(L("Запустить команду (⌘↩)"))
    }
}

/// Своя команда в быстром запуске.
extension CustomCommand {
    /// Подходит ли под запрос: по названию или по тексту команды.
    func matches(_ query: String) -> Bool {
        query.isEmpty || title.localizedCaseInsensitiveContains(query) || command.localizedCaseInsensitiveContains(query)
    }
}

/// Поле для текста команды: моноширинный шрифт и без «умных» кавычек, тире и автозамены —
/// иначе `"error:"` превратилось бы в `“error:”`, и оболочка поняла бы команду иначе.
struct CommandTextEditor: NSViewRepresentable {
    @Binding var text: String

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            text.wrappedValue = view.string
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.delegate = context.coordinator
        view.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        view.drawsBackground = false
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.smartInsertDeleteEnabled = false
        view.string = text
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.text = $text
        guard let view = scroll.documentView as? NSTextView, view.string != text else { return }
        view.string = text
    }
}
