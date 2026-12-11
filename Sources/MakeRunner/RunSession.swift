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
        /// Обрезать столько символов с начала (ограничение истории).
        case trimHead(Int)
    }

    /// Растёт при каждом изменении.
    @Published private(set) var version = 0
    /// Весь показываемый вывод (с ограничением длины).
    let transcript = NSMutableAttributedString()

    private var ops: [Op] = []
    /// Абсолютный номер `ops[0]`: старые изменения выбрасываются, окно тогда берёт `transcript` целиком.
    private(set) var opsBase = 0
    var opsEnd: Int { opsBase + ops.count }

    /// Около 2 млн символов (десятки тысяч строк): дальше старое начало обрезается.
    static let maxLength = 2_000_000

    var plainText: String { transcript.string }

    /// Изменения начиная с абсолютного номера; nil — они уже выброшены, нужно взять `transcript`.
    func ops(since index: Int) -> ArraySlice<Op>? {
        guard index >= opsBase, index <= opsEnd else { return nil }
        return ops[(index - opsBase)...]
    }

    /// Применяет разобранный вывод. Только на главном потоке.
    func apply(_ segments: [AnsiParser.Segment]) {
        guard !segments.isEmpty else { return }
        for segment in segments {
            switch segment {
            case let .text(text):
                transcript.append(text)
                ops.append(.append(text))
            case let .backspace(n):
                transcript.deleteLastCharacters(n)
                ops.append(.deleteBack(n))
            case .clearLine:
                transcript.clearCurrentLine()
                ops.append(.clearLine)
            }
        }
        if transcript.length > Self.maxLength {
            let ns = transcript.string as NSString
            var cut = transcript.length - Self.maxLength * 3 / 4
            let nl = ns.range(of: "\n", options: [], range: NSRange(location: cut, length: ns.length - cut))
            if nl.location != NSNotFound { cut = nl.location + 1 }
            transcript.deleteCharacters(in: NSRange(location: 0, length: cut))
            ops.append(.trimHead(cut))
        }
        if ops.count > 4000 {
            let drop = ops.count - 1000
            ops.removeFirst(drop)
            opsBase += drop
        }
        version += 1
    }

    /// Последняя строка вывода (для подсказки про ввод пароля).
    var lastLine: String {
        let ns = transcript.string as NSString
        let nl = ns.range(of: "\n", options: .backwards)
        let start = nl.location == NSNotFound ? 0 : nl.location + 1
        let length = min(ns.length - start, 300)
        return ns.substring(with: NSRange(location: ns.length - length, length: length))
    }
}

/// Один запуск цели: процесс make в псевдотерминале, его вывод и состояние.
///
/// make запускается через `/usr/bin/script`: он создаёт псевдотерминал, поэтому команды
/// видят «настоящий терминал» — выводят цвета и могут задавать вопросы (`read`, `y/N`).
/// Ctrl+C, отправленный в stdin, доходит до всей группы процессов, как в Терминале.
/// Внутри `/bin/sh` настраивает терминал (UTF-8, ширина) и после make печатает служебную
/// последовательность с кодом завершения: так код точный, даже если в фоне остались процессы.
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

    /// Ширина терминала в символах; обновляется окном вывода.
    static var terminalColumns = 120

    let id = UUID()
    /// Что запущено: цели, переменные и флаги.
    let request: RunRequest
    /// Главная цель запуска.
    var target: String { request.primaryTarget }
    let makefile: URL
    let startedAt = Date()
    /// Ставить ли фокус в поле ответа при старте (только для явного запуска кнопкой).
    var focusInputOnStart = false

    @Published private(set) var state: State = .starting
    @Published private(set) var endedAt: Date?
    /// make завершился, но в фоне остались запущенные им процессы.
    @Published private(set) var processAlive = false
    /// Последняя строка вывода похожа на запрос пароля.
    @Published private(set) var looksLikePasswordPrompt = false

    let output = RunOutput()
    var plainText: String { output.plainText }

    private var process: Process?
    private var stdinHandle: FileHandle?
    private let writeQueue = DispatchQueue(label: "makerunner.stdin")
    private var outputClosed = false
    private var exitStatus: Int32?
    private var markerStatus: Int32?
    private var stopRequested = false
    private var interruptSent = false

    // Данные, которые фоновое чтение передаёт главному потоку (под замком).
    private let lock = NSLock()
    private var incoming: [AnsiParser.Segment] = []
    private var incomingExitCode: Int32?
    private var incomingEOF = false
    private var flushScheduled = false
    // Только для фонового чтения.
    private let ansi = AnsiParser()
    private var undecoded = Data()

    /// Команда в том виде, как её набрал бы человек.
    var commandLine: String { request.displayCommand }

    /// Вызывается один раз, когда запуск завершился (для истории).
    var onFinish: ((RunSession) -> Void)?

    init(request: RunRequest, makefile: URL) {
        self.request = request
        self.makefile = makefile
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

    /// Обёртка: UTF-8 и размер терминала, затем make, затем код завершения служебной последовательностью.
    private static let wrapper = #"stty iutf8 2>/dev/null; stty cols "$1" rows "$2" 2>/dev/null; shift 2; make "$@"; s=$?; printf '\033]7770;%d\007' "$s"; exit "$s""#

    private func launch(env: [String: String]) {
        guard state == .starting else { return }
        if stopRequested { finish(.stopped); return }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        let columns = max(40, Self.terminalColumns)
        p.arguments = ["-q", "/dev/null", "/bin/sh", "-c", Self.wrapper, "sh", String(columns), "40",
                       "-f", makefile.lastPathComponent] + request.makeArguments
        p.currentDirectoryURL = makefile.deletingLastPathComponent()
        p.environment = env

        let output = Pipe(), input = Pipe()
        p.standardOutput = output
        p.standardError = output
        p.standardInput = input
        // Запись в закрытую трубу не должна убивать приложение сигналом SIGPIPE.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        p.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            DispatchQueue.main.async { self?.processExited(status) }
        }

        do {
            try p.run()
        } catch {
            finish(.failed("Не удалось запустить make: \(error.localizedDescription)"))
            return
        }

        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            self?.received(data)
        }

        process = p
        stdinHandle = input.fileHandleForWriting
        state = .running
        processAlive = true
        Self.alive[id] = self
    }

    /// Остановить как Ctrl+C; если не помогло — SIGTERM, затем SIGKILL.
    /// Работает и для фоновых процессов, оставшихся после make.
    func stop() {
        guard state.isActive || processAlive else { return }
        stopRequested = true
        guard let p = process else { return }   // ещё запускается: launch увидит stopRequested
        if state.isActive { writeRaw(Data([0x03])) }
        // Процесс захвачен сильной ссылкой: эскалация произойдёт, даже если запуск уже закрыт.
        DispatchQueue.main.asyncAfter(deadline: .now() + (state.isActive ? 2 : 0)) {
            guard p.isRunning else { return }
            p.terminate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            }
        }
    }

    /// Немедленно завершить (при выходе из приложения): script закрывает терминал,
    /// и процессы внутри получают SIGHUP.
    func terminateNow() {
        if let p = process, p.isRunning { p.terminate() }
    }

    /// Отправить строку ответа, как если бы её набрали в терминале.
    func sendLine(_ text: String) {
        send(Data((text + "\n").utf8))
    }

    func sendInterrupt() {
        send(Data([0x03]))
    }

    /// Сырые байты с клавиатуры.
    func send(_ data: Data) {
        guard state == .running else { return }
        if data.contains(0x03) { interruptSent = true }
        writeRaw(data)
    }

    private func writeRaw(_ data: Data) {
        guard let h = stdinHandle else { return }
        // Пишем не на главном потоке: если команда не читает ввод, запись может ждать.
        writeQueue.async { try? h.write(contentsOf: data) }
    }

    // MARK: - Вывод (фон)

    /// Вызывается из потока чтения: декодирует, разбирает и копит до ближайшей отрисовки.
    private func received(_ data: Data) {
        var segments: [AnsiParser.Segment] = []
        var exitCode: Int32?
        if data.isEmpty {
            if !undecoded.isEmpty {
                let parsed = ansi.feed(String(decoding: undecoded, as: UTF8.self))
                segments = parsed.segments
                exitCode = parsed.exitCode
                undecoded = Data()
            }
        } else {
            undecoded.append(data)
            let (text, tail) = Self.splitUTF8(undecoded)
            undecoded = tail
            let parsed = ansi.feed(text)
            segments = parsed.segments
            exitCode = parsed.exitCode
        }

        lock.lock()
        incoming.append(contentsOf: segments)
        if let exitCode { incomingExitCode = exitCode }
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
        let segments = incoming
        incoming = []
        let exitCode = incomingExitCode
        incomingExitCode = nil
        let eof = incomingEOF
        flushScheduled = false
        lock.unlock()

        output.apply(segments)
        if !segments.isEmpty { updatePasswordHint() }
        if let exitCode { markerStatus = exitCode }
        if eof { outputClosed = true }
        completeIfDone()
    }

    private static let passwordRegex = try! NSRegularExpression(
        pattern: #"(?i)(password|passphrase|passcode|парол|pin)[^\n]{0,40}[:?]\s*$"#)

    private func updatePasswordHint() {
        guard state == .running else { return }
        let line = output.lastLine
        let ns = line as NSString
        let looks = Self.passwordRegex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) != nil
        if looks != looksLikePasswordPrompt { looksLikePasswordPrompt = looks }
    }

    private func processExited(_ status: Int32) {
        exitStatus = status
        processAlive = false
        Self.alive[id] = nil
        let handle = stdinHandle
        stdinHandle = nil
        writeQueue.async { try? handle?.close() }
        process = nil
        // Если трубу держит фоновый процесс, не ждём её закрытия дольше секунды.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.state.isActive else { return }
            self.flushIncoming()
            self.outputClosed = true
            self.completeIfDone()
        }
        completeIfDone()
    }

    private func completeIfDone() {
        guard state.isActive else { return }
        if let code = markerStatus {
            // make завершился сам; процесс script может ещё жить из-за фоновых задач.
            finish(code != 0 && (stopRequested || interruptSent) ? .stopped : .finished(code))
            return
        }
        guard outputClosed, let status = exitStatus else { return }
        // Служебной последовательности нет: make убит сигналом (Ctrl+C, «Стоп»).
        finish(stopRequested || interruptSent ? .stopped : .finished(status))
    }

    private func finish(_ final: State) {
        state = final
        endedAt = Date()
        looksLikePasswordPrompt = false
        let callback = onFinish
        onFinish = nil
        callback?(self)
    }
}
