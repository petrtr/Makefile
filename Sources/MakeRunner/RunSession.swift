import AppKit
import Foundation
import MakeRunnerCore

/// Вывод одного запуска. Отдельный объект, чтобы частые обновления вывода не перерисовывали
/// весь остальной интерфейс (список запусков, кнопки, значки).
final class RunOutput: ObservableObject {
    /// Изменение вывода, которое окно применяет к своему тексту.
    enum Op {
        case append(NSAttributedString)
        case deleteBack(Int)
        case clearLine
        /// Начало ссылки могло прийти в предыдущей порции. Смещение — от конца вывода в UTF-16.
        case link(URL, fromEnd: Int, length: Int)
        /// Обрезать столько символов с начала (ограничение истории).
        case trimHead(Int)

        /// Журнал и текстовое поле должны применять изменения одинаково.
        func apply(to text: NSMutableAttributedString) {
            switch self {
            case let .append(chunk): text.append(chunk)
            case let .deleteBack(n): text.deleteLastCharacters(n)
            case .clearLine: text.clearCurrentLine()
            case let .link(url, fromEnd, length):
                // Пока искали файл, пользователь мог очистить вывод.
                guard fromEnd <= text.length else { return }
                let range = NSRange(location: text.length - fromEnd, length: length)
                text.addAttribute(.link, value: url, range: range)
            case let .trimHead(n): text.deleteCharacters(in: NSRange(location: 0, length: min(n, text.length)))
            }
        }
    }

    /// Растёт при каждом изменении.
    @Published private(set) var version = 0
    /// Весь показываемый вывод (с ограничением длины).
    let transcript = NSMutableAttributedString()
    fileprivate var onClear: (() -> Void)?

    private var ops: [Op] = []
    /// Абсолютный номер `ops[0]`: старые изменения выбрасываются, окно тогда берёт `transcript` целиком.
    private(set) var opsBase = 0
    var opsEnd: Int { opsBase + ops.count }

    /// Около 2 млн символов (десятки тысяч строк): дальше старое начало обрезается.
    static let maxLength = 2_000_000

    var plainText: String { transcript.string }

    /// Ошибки и предупреждения в выводе и выбранная из них (переход ⌘' / ⇧⌘').
    /// Не @Published: меняется только вместе с `version` или `revealCount`, а копия при каждом изменении
    /// длинного списка обходилась бы дорого.
    private(set) var diagnostics = DiagnosticIndex()
    /// Растёт при каждом переходе к ошибке: окно вывода прокручивает к ней, даже если она та же.
    @Published private(set) var revealCount = 0

    /// Переходит к следующей или предыдущей ошибке (`only` — только ошибки или только предупреждения).
    /// false — подходящих строк нет.
    @discardableResult
    func selectDiagnostic(forward: Bool, only severity: Diagnostic.Severity? = nil) -> Bool {
        guard diagnostics.select(forward: forward, only: severity) else { return false }
        revealCount += 1
        return true
    }

    /// Ссылка на открытие файла в редакторе: `makerunner-open:?path=…&line=…`.
    static func link(path: String, line: Int) -> URL? {
        var c = URLComponents()
        c.scheme = "makerunner-open"
        c.queryItems = [URLQueryItem(name: "path", value: path), URLQueryItem(name: "line", value: String(line))]
        return c.url
    }

    static func parseLink(_ url: URL) -> (path: String, line: Int)? {
        guard url.scheme == "makerunner-open",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let path = items.first(where: { $0.name == "path" })?.value,
              let line = items.first(where: { $0.name == "line" })?.value.flatMap(Int.init) else { return nil }
        return (path, line)
    }

    /// Изменения начиная с абсолютного номера; nil — они уже выброшены, нужно взять `transcript`.
    func ops(since index: Int) -> ArraySlice<Op>? {
        guard index >= opsBase, index <= opsEnd else { return nil }
        return ops[(index - opsBase)...]
    }

    /// Стирает показанный вывод (сам запуск продолжается). Только на главном потоке.
    func clear() {
        onClear?()
        transcript.setAttributedString(NSAttributedString())
        // Окно отстанет от журнала изменений и возьмёт пустой текст целиком.
        opsBase = opsEnd + 1
        ops = []
        diagnostics.reset()
        version += 1
    }

    /// Применяет разобранный вывод. Только на главном потоке.
    func apply(_ changes: [Op], endOfFile: Bool) {
        guard !changes.isEmpty || endOfFile else { return }
        for change in changes { change.apply(to: transcript) }
        ops.append(contentsOf: changes)
        if transcript.length > Self.maxLength {
            let ns = transcript.string as NSString
            var cut = transcript.length - Self.maxLength * 3 / 4
            let nl = ns.range(of: "\n", options: [], range: NSRange(location: cut, length: ns.length - cut))
            if nl.location != NSNotFound { cut = nl.location + 1 }
            transcript.deleteCharacters(in: NSRange(location: 0, length: cut))
            ops.append(.trimHead(cut))
            diagnostics.trimHead(cut)
        }
        diagnostics.update(with: transcript.mutableString, endOfFile: endOfFile)
        if ops.count > 4000 {
            let drop = ops.count - 1000
            ops.removeFirst(drop)
            opsBase += drop
        }
        version += 1
    }
}

/// Превращает `файл:строка` в выводе в ссылки, если такой файл есть. Работает на очереди разбора вывода,
/// чтобы проверка файлов (на сетевом диске — медленная) не задерживала главный поток.
final class FileLinker {
    /// Папка Makefile: от неё считаются относительные пути в сообщениях об ошибках.
    private let baseDirectory: URL
    /// Проверенные пути. Найденный файл запоминается до конца запуска, ненайденный — на несколько секунд:
    /// файл может появиться во время сборки.
    private var existing: [String: Bool] = [:]
    private var missingCheckedAt: [String: Date] = [:]
    private static let missingTTL: TimeInterval = 3

    init(baseDirectory: URL) {
        self.baseDirectory = baseDirectory
    }

    /// Незаконченная строка нужна только для поиска ссылок. Сам текст, включая приглашения
    /// к вводу без перевода строки, сразу отдаём окну в исходном оформлении.
    private var pending = ""

    func discardPending() { pending = "" }

    private var lastLineStart: String.Index {
        pending.lastIndex(of: "\n").map { pending.index(after: $0) } ?? pending.startIndex
    }

    func operations(for segments: [AnsiParser.Segment], endOfFile: Bool) -> [RunOutput.Op] {
        var result: [RunOutput.Op] = []
        var hasNewline = false
        for segment in segments {
            switch segment {
            case let .text(text):
                result.append(.append(text))
                pending.append(text.string)
                if text.string.contains("\n") { hasNewline = true }
            case let .backspace(count):
                result.append(.deleteBack(count))
                for _ in 0..<count where !pending.isEmpty { pending.removeLast() }
            case .clearLine:
                result.append(.clearLine)
                pending.removeSubrange(lastLineStart...)
            }
        }
        // У потока без переводов строк ограничиваем и буфер поиска, как сам журнал.
        let flush = endOfFile || pending.utf8.count > RunOutput.maxLength
        guard flush || hasNewline else { return result }
        let end = flush ? pending.endIndex : lastLineStart
        let length = pending.utf16.count
        for ref in FileReferenceFinder.references(in: String(pending[..<end])) {
            let url = FileReferenceFinder.resolve(ref.path, relativeTo: baseDirectory)
            if exists(url.path), let link = RunOutput.link(path: url.path, line: ref.line) {
                result.append(.link(link, fromEnd: length - ref.range.location, length: ref.range.length))
            }
        }
        pending = String(pending[end...])
        return result
    }

    private func exists(_ path: String) -> Bool {
        if existing[path] == true { return true }
        if let checked = missingCheckedAt[path], Date().timeIntervalSince(checked) < Self.missingTTL { return false }
        var isDir: ObjCBool = false
        let found = FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && !isDir.boolValue
        if found {
            existing[path] = true
            missingCheckedAt[path] = nil
        } else {
            missingCheckedAt[path] = Date()
        }
        return found
    }
}

/// Один запуск цели: процесс make в псевдотерминале, его вывод и состояние.
///
/// make запускается в собственном псевдотерминале (`PTYProcess`), поэтому команды видят
/// «настоящий терминал» — выводят цвета и могут задавать вопросы (`read`, `y/N`, пароль).
/// make — лидер новой сессии: Ctrl+C из терминала доходит до всех его процессов, «Стоп»
/// останавливает всю группу, а код завершения берётся прямо из waitpid.
///
/// Состояние меняется только на главной очереди. Чтение и разбор вывода идут в фоне.
final class RunSession: ObservableObject, Identifiable, @unchecked Sendable {
    enum State: Equatable {
        case starting
        case running
        case finished(Int32)
        case stopped
        case failed(String)

        var isActive: Bool { self == .starting || self == .running }
    }

    /// Живые запуски (процесс ещё работает). Держим сильные ссылки: даже если проект закрыт,
    /// остановка доводится до конца. Только на главном потоке.
    private(set) static var alive: [UUID: RunSession] = [:]

    /// Вызывается на главном потоке, когда запуск начался или закончился (для числа на иконке в Dock).
    /// Задаётся приложением; работает и для запусков закрытых файлов.
    static var activityChanged: (() -> Void)?


    let id = UUID()
    /// Что запущено: цели, переменные и флаги.
    let request: RunRequest
    /// Главная цель запуска.
    var target: String { request.primaryTarget }
    /// Подпись запуска: все цели (`clean build`); без целей — `make`.
    var title: String {
        if request.isShell { return request.label ?? request.displayCommand }
        return request.targets.isEmpty ? "make" : request.targets.joined(separator: " ")
    }
    let makefile: URL
    let startedAt = Date()
    /// Ширина терминала в символах. Окно вывода меняет её через `resize` и до появления процесса:
    /// раскладка окна может пройти раньше запуска.
    private var columns: Int
    /// Ставить ли фокус в поле ответа при старте (только для явного запуска кнопкой).
    var focusInputOnStart = false

    @Published private(set) var state: State = .starting
    @Published private(set) var endedAt: Date?
    /// make завершился, но в фоне остались запущенные им процессы.
    @Published private(set) var processAlive = false
    /// Команда выключила эхо — ждёт пароль или другой скрытый ввод.
    @Published private(set) var looksLikePasswordPrompt = false

    let output: RunOutput
    var plainText: String { output.plainText }

    private var pty: PTYProcess?
    private let readQueue = DispatchQueue(label: "makerunner.output")
    private let writeQueue = DispatchQueue(label: "makerunner.stdin")
    private var outputClosed = false
    private var exitStatus: Int32?
    private var groupTimer: Timer?
    /// Пока команда идёт, проверяет, не выключила ли она эхо (запрос пароля мог прийти без нового вывода).
    private var passwordTimer: Timer?
    private var stopRequested = false
    /// Когда в терминал последний раз ушёл Ctrl+C (кнопкой или с клавиатуры).
    private var lastInterruptAt: Date?
    private var exitedAt: Date?

    // Данные, которые фоновое чтение передаёт главному потоку (под замком).
    private let lock = NSLock()
    private var incoming: [RunOutput.Op] = []
    private var incomingEOF = false
    private var flushScheduled = false
    // Только для фонового чтения.
    private let ansi = AnsiParser()
    private var undecoded = Data()
    private let linker: FileLinker

    /// Команда в том виде, как её набрал бы человек.
    var commandLine: String { request.displayCommand }
    /// Команда со скрытыми значениями секретов (`API_TOKEN=•••`): для уведомлений, подсказок и журналов.
    var redactedCommandLine: String { request.redactingSecrets.displayCommand }
    var exportTitle: String { request.isShell ? L("Своя команда") : title }
    var exportedLog: String {
        request.redactedOutput("$ \(redactedCommandLine)\n# \(makefile.path)\n\n" + plainText)
    }

    /// Вызывается один раз, когда запуск завершился (для истории).
    var onFinish: ((RunSession) -> Void)?

    init(request: RunRequest, makefile: URL, columns: Int = 120) {
        self.request = request
        self.makefile = makefile
        self.columns = max(40, columns)
        self.output = RunOutput()
        self.linker = FileLinker(baseDirectory: makefile.deletingLastPathComponent())
        self.output.onClear = { [readQueue, linker] in
            readQueue.async { linker.discardPending() }
        }
    }

    // MARK: - Управление

    func start() {
        // Окружение из login-shell может вычисляться несколько секунд: не на главном потоке.
        DispatchQueue.global(qos: .userInitiated).async {
            var env = ShellEnvironment.environment
            env["TERM"] = "xterm-256color"
            env["CLICOLOR"] = "1"
            // Пейджер в окне вывода не работает и выглядит как зависание.
            env["PAGER"] = "cat"
            env["GIT_PAGER"] = "cat"
            env["MAKERUNNER"] = "1"
            DispatchQueue.main.async { self.launch(env: env) }
        }
    }

    /// Строк в терминале (высота окна для программ вроде `less` значения почти не имеет).
    private static let terminalRows = 40

    private func launch(env: [String: String]) {
        guard state == .starting else { return }
        if stopRequested { finish(.stopped); return }

        // Без этой проверки запуск в удалённой папке кончался бы «Ошибка, код 126» без вывода.
        let directory = makefile.deletingLastPathComponent().path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue else {
            finish(.failed(L("Папка %@ не найдена: её удалили или переименовали", directory)))
            return
        }

        let pty: PTYProcess
        do {
            if request.isShell {
                // Своя команда — в оболочке пользователя, как если бы её набрали в Терминале в этой папке.
                let shell = Self.commandShell(env["SHELL"])
                pty = try PTYProcess(
                    executable: shell,
                    arguments: request.shellArguments(executable: shell),
                    environment: env,
                    directory: directory,
                    columns: columns, rows: Self.terminalRows)
            } else {
                // `env` находит make по PATH из окружения пользователя.
                pty = try PTYProcess(
                    executable: "/usr/bin/env",
                    arguments: ["env", "make", "-f", makefile.lastPathComponent] + request.makeArguments,
                    environment: env,
                    directory: directory,
                    columns: columns, rows: Self.terminalRows)
            }
        } catch {
            finish(.failed(request.isShell
                ? L("Не удалось запустить команду: %@", error.localizedDescription)
                : L("Не удалось запустить make: %@", error.localizedDescription)))
            return
        }

        pty.start(queue: readQueue,
                  onOutput: { [weak self] data in self?.received(data) },
                  onOutputEnd: { [weak self] in self?.received(Data()) },
                  onExit: { [weak self] code in DispatchQueue.main.async { self?.processExited(code) } })

        self.pty = pty
        state = .running
        processAlive = true
        Self.alive[id] = self
        passwordTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            self?.updatePasswordHint()
        }
        Self.activityChanged?()
    }

    /// Оболочка для своих команд: оболочка пользователя, если она понимает синтаксис sh
    /// (`2>&1`, `|`, `&&`), иначе /bin/zsh. fish и подобные пропускаем: команду набирали как для Терминала macOS.
    static func commandShell(_ userShell: String?) -> String {
        let known: Set<String> = ["zsh", "bash", "sh", "ksh", "dash"]
        if let userShell, known.contains(URL(fileURLWithPath: userShell).lastPathComponent),
           FileManager.default.isExecutableFile(atPath: userShell) {
            return userShell
        }
        return "/bin/zsh"
    }

    /// Остановить как Ctrl+C; если не помогло — SIGTERM, затем SIGKILL всей группе процессов,
    /// а если и он не дошёл (процессы другого пользователя, например под sudo) — закрыть терминал:
    /// SIGHUP от ядра доходит независимо от владельца процесса.
    /// Работает и для фоновых процессов, оставшихся после make.
    func stop() {
        guard state.isActive || processAlive else { return }
        stopRequested = true
        guard let pty else { return }   // ещё запускается: launch увидит stopRequested
        let wasActive = state.isActive
        if wasActive { writeRaw(Data([0x03])) }
        // pty захвачен сильной ссылкой: эскалация произойдёт, даже если запуск уже закрыт.
        DispatchQueue.main.asyncAfter(deadline: .now() + (wasActive ? 2 : 0)) {
            guard pty.isGroupAlive else { return }
            pty.signalGroup(SIGTERM)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard pty.isGroupAlive else { return }
                pty.signalGroup(SIGKILL)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    if pty.isGroupAlive { pty.closeTerminal() }
                }
            }
        }
    }

    /// Начать завершение при выходе из приложения: SIGHUP и SIGTERM группе процессов.
    func beginTermination() {
        guard let pty else { return }
        pty.signalGroup(SIGHUP)
        pty.signalGroup(SIGTERM)
    }

    /// Остались ли живые процессы запуска.
    var isGroupAlive: Bool { pty?.isGroupAlive ?? false }

    /// Добить оставшиеся процессы: SIGKILL группе и закрытие терминала (SIGHUP от ядра — и чужим, под sudo).
    func killNow() {
        guard let pty else { return }
        pty.signalGroup(SIGKILL)
        pty.closeTerminal()
    }

    /// Немедленно завершить (при выходе из приложения).
    func terminateNow() {
        guard let pty else { return }
        pty.signalGroup(SIGHUP)
        pty.signalGroup(SIGTERM)
        pty.closeTerminal()
    }

    /// Новая ширина окна вывода: программы получают SIGWINCH.
    func resize(columns: Int) {
        guard state.isActive else { return }
        self.columns = max(40, columns)
        pty?.resize(columns: self.columns, rows: Self.terminalRows)
    }

    /// Отправить строку ответа, как если бы её набрали в терминале.
    func sendLine(_ text: String) {
        send(Data((text + "\r").utf8))
    }

    func sendInterrupt() {
        send(Data([0x03]))
    }

    /// Сырые байты с клавиатуры.
    func send(_ data: Data) {
        guard state == .running else { return }
        if data.contains(0x03) { lastInterruptAt = Date() }
        writeRaw(data)
        // После ответа программа обычно включает эхо обратно, даже ничего не напечатав.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.updatePasswordHint() }
    }

    private func writeRaw(_ data: Data) {
        guard let pty else { return }
        // Пишем не на главном потоке: если команда не читает ввод, запись может ждать.
        writeQueue.async { pty.write(data) }
    }

    // MARK: - Вывод (фон)

    /// Вызывается из потока чтения: декодирует, разбирает и копит до ближайшей отрисовки.
    private func received(_ data: Data) {
        var segments: [AnsiParser.Segment] = []
        if data.isEmpty {
            if !undecoded.isEmpty {
                segments = ansi.feed(String(decoding: undecoded, as: UTF8.self))
                undecoded = Data()
            }
        } else {
            undecoded.append(data)
            let (text, tail) = Self.splitUTF8(undecoded)
            undecoded = tail
            segments = ansi.feed(text)
        }
        let changes = linker.operations(for: segments, endOfFile: data.isEmpty)

        lock.lock()
        incoming.append(contentsOf: changes)
        if data.isEmpty { incomingEOF = true }
        let schedule = !flushScheduled
        flushScheduled = true
        lock.unlock()

        // Не чаще ~25 раз в секунду: шумный вывод не заваливает главный поток.
        if schedule {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { self.flushIncoming() }
        }
    }

    /// Делит данные на корректный UTF-8 и незаконченный многобайтовый символ в конце.
    /// Ошибочные байты в середине заменяются на «�», остальной текст не страдает.
    static func splitUTF8(_ data: Data) -> (String, Data) {
        let bytes = [UInt8](data)
        var tail = 0
        var i = bytes.count - 1
        var continuation = 0
        while i >= 0 && continuation < 4 {
            let b = bytes[i]
            if b & 0xC0 == 0x80 { continuation += 1; i -= 1; continue }
            let need = b >= 0xF0 ? 4 : b >= 0xE0 ? 3 : b >= 0xC0 ? 2 : 1
            let have = bytes.count - i
            if have < need { tail = have }
            break
        }
        let body = bytes[0..<(bytes.count - tail)]
        return (String(decoding: body, as: UTF8.self), Data(bytes[(bytes.count - tail)...]))
    }

    // MARK: - Вывод (главный поток)

    private func flushIncoming() {
        lock.lock()
        let changes = incoming
        incoming = []
        let eof = incomingEOF
        flushScheduled = false
        lock.unlock()

        output.apply(changes, endOfFile: eof)
        if !changes.isEmpty { updatePasswordHint() }
        if eof { outputClosed = true }
        completeIfDone()
    }

    /// Проверить скрытый ввод сейчас (например, когда поле ответа получает фокус).
    func refreshPasswordHint() {
        updatePasswordHint()
    }

    /// Скрытый ввод видно по выключенному эхо терминала: так делают `read -s`, sudo, ssh, git.
    private func updatePasswordHint() {
        let looks = state == .running && (pty?.isEchoDisabled ?? false)
        if looks != looksLikePasswordPrompt { looksLikePasswordPrompt = looks }
    }

    private func processExited(_ code: Int32) {
        exitStatus = code
        exitedAt = Date()
        // Если терминал держит фоновый процесс, не ждём конца вывода дольше секунды.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.state.isActive else { return }
            self.flushIncoming()
            self.outputClosed = true
            self.completeIfDone()
        }
        completeIfDone()
        watchBackgroundProcesses()
    }

    /// После выхода make в группе могут остаться фоновые процессы (сервер с nohup и т.п.).
    /// Пока они живы, запуск считается «живым»: панель предлагает их завершить.
    private func watchBackgroundProcesses() {
        guard let pty else { return }
        if !pty.isGroupAlive {
            backgroundEnded()
            return
        }
        groupTimer?.invalidate()
        groupTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            guard let self, let pty = self.pty else { timer.invalidate(); return }
            if !pty.isGroupAlive {
                timer.invalidate()
                self.backgroundEnded()
            }
        }
    }

    private func backgroundEnded() {
        groupTimer?.invalidate()
        groupTimer = nil
        processAlive = false
        Self.alive[id] = nil
    }

    private func completeIfDone() {
        guard state.isActive, outputClosed, let code = exitStatus else { return }
        // «Стоп» или недавний Ctrl+C: make завершается с ошибкой (обычно 2 или 130) — это остановка, а не сбой.
        let stopped = RunStopDecision.isStopped(exitCode: code, stopRequested: stopRequested,
                                                lastInterrupt: lastInterruptAt, exitedAt: exitedAt ?? Date())
        finish(stopped ? .stopped : .finished(code))
    }

    private func finish(_ final: State) {
        state = final
        endedAt = Date()
        looksLikePasswordPrompt = false
        passwordTimer?.invalidate()
        passwordTimer = nil
        let callback = onFinish
        onFinish = nil
        callback?(self)
        Self.activityChanged?()
    }
}
