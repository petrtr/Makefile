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
            OutputTextView(session: session, output: session.output, controller: output)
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
                .help(L("Запустить %@ снова (⇧⌘R)", session.commandLine))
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
        panel.nameFieldStringValue = "\(session.target.isEmpty ? "make" : session.target) \(stamp).log"
        panel.directoryURL = project.folder
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let header = "$ \(session.commandLine)\n# \(project.url.path)\n\n"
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

/// Строка в списке запусков: имя цели, время и итог.
private struct RunPickerLabel: View {
    @ObservedObject var session: RunSession

    var body: some View {
        Text("\(session.target) · \(session.startedAt.formatted(date: .omitted, time: .standard))\(suffix)")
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

/// Текстовое поле с выводом. NSTextView, потому что вывод бывает длинным и
/// его удобно выделять и искать (⌘F). Пока команда идёт, нажатия клавиш
/// в этом окне уходят прямо в её терминал.
struct OutputTextView: NSViewRepresentable {
    @ObservedObject var session: RunSession
    @ObservedObject var output: RunOutput
    var controller: OutputController?

    final class Coordinator {
        var sessionID: UUID?
        /// Абсолютный номер следующего непримененного изменения (см. `RunOutput.ops(since:)`).
        var applied = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        // Явная связка TextKit 1: хранилище → разметка → контейнер → view.
        // NSTextView не удерживает хранилище, поэтому его держит сам TerminalTextView.
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 200))
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.borderType = .noBorder
        scroll.autohidesScrollers = true

        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let contentSize = scroll.contentSize
        let container = NSTextContainer(containerSize: NSSize(width: contentSize.width, height: .greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layout.addTextContainer(container)

        let tv = TerminalTextView(frame: NSRect(origin: .zero, size: contentSize), textContainer: container)
        tv.ownedStorage = storage
        tv.minSize = NSSize(width: 0, height: contentSize.height)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = true
        tv.usesFindBar = true
        tv.isIncrementalSearchingEnabled = true
        tv.drawsBackground = true
        tv.backgroundColor = .textBackgroundColor
        tv.textColor = .textColor
        tv.textContainerInset = NSSize(width: 6, height: 6)
        tv.font = AnsiParser.font
        tv.setAccessibilityLabel(L("Вывод команды"))
        // Ссылки `файл:строка` — подчёркнуты, цвет текста свой.
        tv.linkTextAttributes = [
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
        ]

        scroll.documentView = tv
        controller?.textView = tv
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let tv = scroll.documentView as? TerminalTextView, let storage = tv.textStorage else { return }
        let c = context.coordinator

        let session = self.session
        if session.state.isActive {
            tv.sendInput = { [weak session] data in
                guard let session else { return }
                session.send(data)
            }
        } else {
            tv.sendInput = nil
        }
        tv.showsTerminalFocus = session.state.isActive
        tv.onColumnsChange = { [weak session] columns in session?.resize(columns: columns) }

        // Прокручиваем вниз, только если пользователь и так был внизу.
        let visible = scroll.contentView.documentVisibleRect
        let wasAtBottom = visible.maxY >= tv.bounds.height - 24

        if c.sessionID != session.id {
            // Другой запуск: показываем его вывод целиком и в конце.
            rebuild(storage, c)
            c.sessionID = session.id
            session.resize(columns: RunSession.terminalColumns)
            tv.outputChanged()
            tv.scrollToEndOfDocument(nil)
            return
        }

        guard c.applied < output.opsEnd else { return }
        if let ops = output.ops(since: c.applied) {
            storage.beginEditing()
            for op in ops {
                switch op {
                case let .append(text): storage.append(text)
                case let .deleteBack(n): storage.deleteLastCharacters(n)
                case .clearLine: storage.clearCurrentLine()
                case let .trimHead(n): storage.deleteCharacters(in: NSRange(location: 0, length: min(n, storage.length)))
                }
            }
            storage.endEditing()
            c.applied = output.opsEnd
        } else {
            // Отстали дальше, чем хранится изменений: берём текст целиком.
            rebuild(storage, c)
        }
        tv.outputChanged()
        if wasAtBottom { tv.scrollToEndOfDocument(nil) }
    }

    private func rebuild(_ storage: NSTextStorage, _ c: Coordinator) {
        storage.beginEditing()
        storage.setAttributedString(output.transcript)
        storage.endEditing()
        c.applied = output.opsEnd
    }
}

/// Связь SwiftUI-кнопок с окном вывода (NSTextView).
final class OutputController {
    weak var textView: NSTextView?

    func scrollToEnd() {
        textView?.scrollToEndOfDocument(nil)
    }

    /// Открывает строку поиска над выводом, а если она уже открыта — скрывает.
    /// Фокус в сам вывод не переводим: иначе набранное ушло бы в команду.
    func toggleFind() {
        guard let tv = textView, let scroll = tv.enclosingScrollView else { return }
        let item = NSMenuItem()
        if isFindBarShown(in: scroll) {
            item.tag = NSTextFinder.Action.hideFindInterface.rawValue
            tv.performTextFinderAction(item)
            // На некоторых версиях macOS строка не исчезает сама: прячем явно.
            scroll.isFindBarVisible = false
            scroll.findBarView?.isHidden = true
            scroll.tile()
        } else {
            scroll.findBarView?.isHidden = false
            item.tag = NSTextFinder.Action.showFindInterface.rawValue
            tv.performTextFinderAction(item)
        }
    }

    /// Видна ли строка поиска. isFindBarVisible не всегда совпадает с тем, что на экране.
    private func isFindBarShown(in scroll: NSScrollView) -> Bool {
        if let bar = scroll.findBarView {
            return scroll.isFindBarVisible && bar.window != nil && !bar.isHidden && bar.frame.height > 1
        }
        return scroll.isFindBarVisible
    }
}

/// NSTextView, который в режиме терминала отправляет нажатия клавиш в процесс.
/// ⌘-сочетания (копировать, найти, выделить всё) работают как обычно.
final class TerminalTextView: NSTextView {
    /// Хранилище текста: NSTextView сам его не удерживает.
    var ownedStorage: NSTextStorage?

    /// Ширина окна в символах изменилась (для размера терминала идущей команды).
    var onColumnsChange: ((Int) -> Void)?

    /// nil — обычный просмотр; иначе сюда уходят байты с клавиатуры.
    var sendInput: ((Data) -> Void)? {
        didSet { if sendInput == nil { markedInput = nil } }
    }

    /// Режим терминала: рамка и мигающий курсор в конце вывода.
    var showsTerminalFocus = false {
        didSet {
            guard oldValue != showsTerminalFocus else { return }
            updateTerminalVisuals()
        }
    }

    /// Курсор — отдельный маленький view поверх текста. Рисование самого текста не трогаем.
    private let cursorView: NSView = {
        let v = NSView()
        v.wantsLayer = true
        v.isHidden = true
        v.setAccessibilityElement(false)
        return v
    }()
    private var blinkTimer: Timer?

    /// Составной ввод (метод ввода, «мёртвые» клавиши вроде ⌥E): ещё не отправлен.
    private var markedInput: String?
    private lazy var terminalInputContext = NSTextInputContext(client: self)

    /// Самая большая вставка (⌘V), которую отправляем в команду.
    private static let maxPaste = 64 * 1024

    private var isFocused: Bool { window?.firstResponder === self }

    override var acceptsFirstResponder: Bool { true }

    override var inputContext: NSTextInputContext? {
        // Вывод не редактируемый, и у обычного NSTextView метода ввода тогда нет.
        sendInput != nil ? terminalInputContext : super.inputContext
    }

    // MARK: Ссылки

    /// Щелчок по `файл:строка` открывает файл в редакторе на этой строке.
    override func clicked(onLink link: Any, at charIndex: Int) {
        let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:))
        if let url, let target = RunOutput.parseLink(url) {
            EditorLauncher.open(URL(fileURLWithPath: target.path), line: target.line)
        } else {
            super.clicked(onLink: link, at: charIndex)
        }
    }

    // MARK: Поиск

    /// ⌘F из меню: строку поиска могли спрятать кнопкой 🔍, показываем её снова.
    override func performTextFinderAction(_ sender: Any?) {
        if (sender as? NSValidatedUserInterfaceItem)?.tag == NSTextFinder.Action.showFindInterface.rawValue {
            enclosingScrollView?.findBarView?.isHidden = false
        }
        super.performTextFinderAction(sender)
    }

    override func performFindPanelAction(_ sender: Any?) {
        enclosingScrollView?.findBarView?.isHidden = false
        super.performFindPanelAction(sender)
    }

    // MARK: Фокус, размер, курсор

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        // firstResponder окна меняется после возврата из этого метода.
        DispatchQueue.main.async { [weak self] in self?.updateTerminalVisuals() }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        DispatchQueue.main.async { [weak self] in self?.updateTerminalVisuals() }
        return ok
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if cursorView.superview !== self { addSubview(cursorView) }
        updateTerminalVisuals()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = newSize.width != frame.width
        super.setFrameSize(newSize)
        guard widthChanged else { return }
        // Ширина окна в символах — для следующих запусков (stty cols).
        let padding = (textContainer?.lineFragmentPadding ?? 5) * 2
        let usable = newSize.width - textContainerInset.width * 2 - padding
        if usable > 0 {
            let columns = max(40, Int(usable / AnsiParser.charWidth))
            if columns != RunSession.terminalColumns {
                RunSession.terminalColumns = columns
                onColumnsChange?(columns)
            }
        }
        // Строки перенеслись по-новому: курсор переезжает вместе с концом текста.
        if showsTerminalFocus {
            DispatchQueue.main.async { [weak self] in self?.positionCursor() }
        }
    }

    /// Вызывается после изменения вывода: курсор переезжает в конец текста.
    func outputChanged() {
        guard showsTerminalFocus else { return }
        positionCursor()
        cursorView.isHidden = false
    }

    /// Рамка, вид курсора и мигание в зависимости от режима и фокуса.
    private func updateTerminalVisuals() {
        let accent = NSColor.controlAccentColor
        let active = showsTerminalFocus && window != nil
        let focused = active && isFocused

        // Рамка вокруг области вывода, пока клавиатура идёт в команду.
        if let scroll = enclosingScrollView {
            scroll.wantsLayer = true
            scroll.layer?.borderWidth = focused ? 2 : 0
            scroll.layer?.borderColor = accent.withAlphaComponent(0.7).cgColor
        }

        guard active else {
            cursorView.isHidden = true
            blinkTimer?.invalidate()
            blinkTimer = nil
            return
        }

        positionCursor()
        cursorView.isHidden = false
        if focused {
            // Как в Терминале: залитый мигающий блок.
            cursorView.layer?.backgroundColor = accent.withAlphaComponent(0.75).cgColor
            cursorView.layer?.borderWidth = 0
            if blinkTimer == nil {
                let timer = Timer(timeInterval: 0.55, repeats: true) { [weak self] _ in
                    guard let self else { return }
                    self.cursorView.isHidden.toggle()
                }
                RunLoop.main.add(timer, forMode: .common)
                blinkTimer = timer
            }
        } else {
            // Нет фокуса: пустой контур, щелчок по выводу вернёт ввод.
            cursorView.layer?.backgroundColor = NSColor.clear.cgColor
            cursorView.layer?.borderWidth = 1
            cursorView.layer?.borderColor = accent.withAlphaComponent(0.6).cgColor
            blinkTimer?.invalidate()
            blinkTimer = nil
        }
    }

    /// Ставит курсор сразу после последнего символа вывода.
    private func positionCursor() {
        let font = AnsiParser.font
        let width = max(2, ceil(AnsiParser.charWidth))
        let origin = textContainerOrigin
        guard let lm = layoutManager, let tc = textContainer else { return }

        let padding = tc.lineFragmentPadding
        var rect = NSRect(x: origin.x + padding, y: origin.y, width: width,
                          height: ceil(lm.defaultLineHeight(for: font)))
        if lm.numberOfGlyphs > 0 {
            lm.ensureLayout(for: tc)
            let extra = lm.extraLineFragmentRect
            if extra.height > 0 {
                // Текст кончается переводом строки: курсор в начале новой строки.
                rect.origin = NSPoint(x: origin.x + extra.minX + padding, y: origin.y + extra.minY)
                rect.size.height = extra.height
            } else {
                let last = lm.boundingRect(forGlyphRange: NSRange(location: lm.numberOfGlyphs - 1, length: 1), in: tc)
                rect.origin = NSPoint(x: origin.x + last.maxX, y: origin.y + last.minY)
                rect.size.height = last.height
            }
        }
        cursorView.frame = rect
    }

    // MARK: Клавиатура

    override func keyDown(with event: NSEvent) {
        guard let send = sendInput else { return super.keyDown(with: event) }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        // ⌘-сочетания оставляем приложению.
        if flags.contains(.command) { return super.keyDown(with: event) }

        // Идёт составной ввод (метод ввода): клавиши обрабатывает он.
        if markedInput != nil {
            interpretKeyEvents([event])
            return
        }

        switch event.keyCode {
        case 116: scrollPageUp(nil); return            // Page Up — листаем вывод
        case 121: scrollPageDown(nil); return          // Page Down
        case 48 where flags.contains(.control):        // Ctrl+Tab — уйти из вывода к другим элементам
            if flags.contains(.shift) { window?.selectPreviousKeyView(nil) } else { window?.selectNextKeyView(nil) }
            return
        default: break
        }

        // nil — обычный символ; пустые данные — клавиша, которую терминалу не передаём.
        if let bytes = Self.specialBytes(for: event, flags: flags) {
            if !bytes.isEmpty {
                send(bytes)
                scrollToEndOfDocument(nil)
            }
            return
        }

        // Обычные символы — через систему ввода: так работают раскладки, ⌥-символы,
        // «мёртвые» клавиши и методы ввода (китайский, японский).
        interpretKeyEvents([event])
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        guard let send = sendInput else { return super.insertText(string, replacementRange: replacementRange) }
        markedInput = nil
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        guard !text.isEmpty else { return }
        send(Data(text.utf8))
        scrollToEndOfDocument(nil)
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard sendInput != nil else {
            return super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        }
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        markedInput = text.isEmpty ? nil : text
    }

    override func unmarkText() {
        guard sendInput != nil else { return super.unmarkText() }
        if let text = markedInput, !text.isEmpty { sendInput?(Data(text.utf8)) }
        markedInput = nil
    }

    override func hasMarkedText() -> Bool {
        sendInput != nil ? markedInput != nil : super.hasMarkedText()
    }

    override func markedRange() -> NSRange {
        guard sendInput != nil else { return super.markedRange() }
        guard let text = markedInput else { return NSRange(location: NSNotFound, length: 0) }
        return NSRange(location: textStorage?.length ?? 0, length: (text as NSString).length)
    }

    override func doCommand(by selector: Selector) {
        // Команды редактирования (перемещение по тексту и т.п.) в режиме терминала не нужны.
        guard sendInput == nil else { return }
        super.doCommand(by: selector)
    }

    /// Окно для кандидатов метода ввода — у курсора.
    override func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard sendInput != nil, let window else {
            return super.firstRect(forCharacterRange: range, actualRange: actualRange)
        }
        return window.convertToScreen(convert(cursorView.frame, to: nil))
    }

    // MARK: Вставка

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), sendInput != nil {
            return NSPasteboard.general.string(forType: .string) != nil
        }
        return super.validateUserInterfaceItem(item)
    }

    /// Вставка (⌘V) уходит в команду как набранный текст.
    override func paste(_ sender: Any?) {
        guard sendInput != nil,
              let raw = NSPasteboard.general.string(forType: .string) else { return super.paste(sender) }
        // Как в терминале: перевод строки — это нажатие Return.
        let text = raw.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")

        if text.utf8.count > Self.maxPaste {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L("Слишком большой текст для вставки")
            alert.informativeText = L("В команду можно вставить не больше 64 КБ за раз.")
            runSheet(alert) { _ in }
            return
        }

        // Несколько строк — это несколько ответов подряд: спрашиваем.
        let lines = text.split(separator: "\r", omittingEmptySubsequences: false)
        let multiLine = lines.count > 2 || (lines.count == 2 && !lines[1].isEmpty)
        guard multiLine else { return sendPasted(text) }
        let alert = NSAlert()
        alert.messageText = L("Вставить несколько строк?")
        alert.informativeText = L("Строк в тексте: %@. Каждая уйдёт в команду как отдельный ответ с Enter.", lines.count)
        alert.addButton(withTitle: L("Вставить"))
        alert.addButton(withTitle: L("Отмена"))
        runSheet(alert) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.sendPasted(text) }
        }
    }

    private func sendPasted(_ text: String) {
        sendInput?(Data(text.utf8))
        scrollToEndOfDocument(nil)
    }

    private func runSheet(_ alert: NSAlert, _ completion: @escaping (NSApplication.ModalResponse) -> Void) {
        if let window { alert.beginSheetModal(for: window, completionHandler: completion) }
        else { completion(alert.runModal()) }
    }

    // MARK: Байты для клавиш

    /// Клавиши, которые терминал передаёт особыми последовательностями.
    private static func specialBytes(for event: NSEvent, flags: NSEvent.ModifierFlags) -> Data? {
        switch event.keyCode {
        case 36, 76: return Data([0x0D])                 // Return, Enter
        case 51: return flags.contains(.option) ? Data([0x1B, 0x7F]) : Data([0x7F])   // Backspace, ⌥Backspace — слово
        case 117: return Data("\u{1B}[3~".utf8)          // Delete (вперёд)
        case 48: return flags.contains(.shift) ? Data("\u{1B}[Z".utf8) : Data([0x09])  // Tab, Shift+Tab
        case 53: return Data([0x1B])                     // Esc
        case 126: return Data("\u{1B}[A".utf8)           // ↑
        case 125: return Data("\u{1B}[B".utf8)           // ↓
        case 124: return Data("\u{1B}[C".utf8)           // →
        case 123: return Data("\u{1B}[D".utf8)           // ←
        case 115: return Data("\u{1B}[H".utf8)           // Home
        case 119: return Data("\u{1B}[F".utf8)           // End
        default: break
        }

        guard flags.contains(.control) else {
            // Функциональные клавиши (F1 и т.п.) не отправляем.
            if let chars = event.characters, !chars.isEmpty,
               chars.unicodeScalars.allSatisfy({ (0xF700...0xF8FF).contains($0.value) }) { return Data() }
            return nil
        }

        // Ctrl+буква → управляющий символ (Ctrl+C = 0x03, Ctrl+D = 0x04, Ctrl+Z = 0x1A).
        // Система обычно уже даёт его в characters.
        if let scalar = event.characters?.unicodeScalars.first, event.characters?.unicodeScalars.count == 1,
           scalar.value < 0x20 || scalar.value == 0x7F {
            return Data([UInt8(scalar.value)])
        }
        // При русской (и любой не латинской) раскладке — по физической клавише.
        if let letter = letterKeys[event.keyCode] {
            return Data([letter - 0x60])
        }
        switch event.charactersIgnoringModifiers {
        case "[": return Data([0x1B])
        case "\\": return Data([0x1C])
        case "]": return Data([0x1D])
        case " ", "2", "@": return Data([0x00])
        default: return Data()   // прочие Ctrl-сочетания не отправляем
        }
    }

    /// Физические клавиши букв (раскладка ANSI) → строчная латинская буква.
    private static let letterKeys: [UInt16: UInt8] = {
        let map: [UInt16: Character] = [
            0: "a", 1: "s", 2: "d", 3: "f", 4: "h", 5: "g", 6: "z", 7: "x", 8: "c", 9: "v",
            11: "b", 12: "q", 13: "w", 14: "e", 15: "r", 16: "y", 17: "t", 31: "o", 32: "u",
            34: "i", 35: "p", 37: "l", 38: "j", 40: "k", 45: "n", 46: "m",
        ]
        return map.mapValues { $0.asciiValue! }
    }()
}
