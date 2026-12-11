import Foundation

public struct ProcessResult {
    public var status: Int32
    public var stdout: String
    public var stderr: String
    public var timedOut = false
}

/// Буфер, в который пишут обработчики чтения из разных потоков.
private final class LockedData: @unchecked Sendable {
    private var data = Data()
    private let lock = NSLock()

    func append(_ chunk: Data) {
        lock.lock(); data.append(chunk); lock.unlock()
    }

    var string: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Окружение для запуска make — такое же, как в Терминале.
///
/// Приложения из Finder получают урезанное окружение, поэтому берём его у оболочки пользователя:
/// сначала из интерактивной login-оболочки (там читаются и .zprofile, и .zshrc: nvm, pyenv,
/// JAVA_HOME…), а если она не ответила за несколько секунд — хотя бы PATH из login-оболочки.
/// Вычисляется один раз, всегда вне главного потока.
public enum ShellEnvironment {
    /// Переменные, которые нельзя передавать в make: они меняют его поведение
    /// (например, MAKEFLAGS=-n от родительского make превращает запуск в пробный прогон).
    private static let dropped: Set<String> = [
        "MAKEFLAGS", "MFLAGS", "MAKELEVEL", "MAKEFILES", "MAKE_TERMOUT", "MAKE_TERMERR",
        "PWD", "OLDPWD", "SHLVL", "_", "TERM_SESSION_ID",
    ]

    public static let environment: [String: String] = {
        var env = ProcessInfo.processInfo.environment
        let shell = env["SHELL"] ?? "/bin/zsh"

        if let full = captureFullEnvironment(shell: shell, base: env) {
            for (key, value) in full { env[key] = value }
        } else if let path = capturePath(shell: shell, base: env) {
            env["PATH"] = path
        } else {
            let extra = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            env["PATH"] = [env["PATH"], extra].compactMap { $0 }.joined(separator: ":")
        }
        for key in dropped { env[key] = nil }

        // Из Finder приложение запускается без LANG (Терминал его задаёт сам). Без UTF-8-локали
        // sh и утилиты портят не-ASCII текст, например «$n» превращается в мусор.
        if env["LC_ALL"] == nil && env["LC_CTYPE"] == nil && env["LANG"] == nil {
            env["LANG"] = utf8Locale()
        }
        return env
    }()

    /// Всё окружение из `$SHELL -l -i`. Метки защищают от баннеров и прочего вывода из rc-файлов.
    private static func captureFullEnvironment(shell: String, base: [String: String]) -> [String: String]? {
        let script = #"printf '\n__MR_ENV__\n'; /usr/bin/env; printf '\n__MR_END__\n'"#
        guard let r = try? ProcessRunner.runSync(
                executable: shell, arguments: ["-l", "-i", "-c", script],
                directory: nil, environment: base, timeout: 6),
              !r.timedOut,
              let body = between(r.stdout, "__MR_ENV__\n", "\n__MR_END__") else { return nil }

        var result: [String: String] = [:]
        var lastKey: String?
        for line in body.components(separatedBy: "\n") {
            if let eq = line.firstIndex(of: "="), eq != line.startIndex,
               line[..<eq].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) {
                let key = String(line[..<eq])
                result[key] = String(line[line.index(after: eq)...])
                lastKey = key
            } else if let key = lastKey {
                // Значение с переводом строки.
                result[key, default: ""] += "\n" + line
            }
        }
        return result["PATH"] == nil ? nil : result
    }

    /// Только PATH из `$SHELL -l` (без .zshrc), если интерактивная оболочка не ответила.
    private static func capturePath(shell: String, base: [String: String]) -> String? {
        let script = #"printf '\n__MR_PATH__%s__MR_END__\n' "$PATH""#
        guard let r = try? ProcessRunner.runSync(
                executable: shell, arguments: ["-l", "-c", script],
                directory: nil, environment: base, timeout: 3),
              let path = between(r.stdout, "__MR_PATH__", "__MR_END__"), !path.isEmpty else { return nil }
        return path
    }

    private static func between(_ s: String, _ open: String, _ close: String) -> String? {
        guard let a = s.range(of: open),
              let b = s.range(of: close, range: a.upperBound..<s.endIndex) else { return nil }
        return String(s[a.upperBound..<b.lowerBound])
    }
}

public extension ShellEnvironment {
    /// Локаль пользователя в UTF-8, если такая есть в системе, иначе en_US.UTF-8.
    static func utf8Locale() -> String {
        let id = Locale.current.identifier.components(separatedBy: "@")[0]
        let candidate = "\(id).UTF-8"
        if FileManager.default.fileExists(atPath: "/usr/share/locale/\(candidate)") { return candidate }
        if let lang = Locale.preferredLanguages.first?.prefix(2) {
            let guess = "\(lang)_\(lang.uppercased()).UTF-8"
            if FileManager.default.fileExists(atPath: "/usr/share/locale/\(guess)") { return guess }
        }
        return "en_US.UTF-8"
    }
}

public enum ProcessRunner {

    /// Запуск с ожиданием результата. Блокирует текущий поток: не вызывать на главном.
    public static func runSync(executable: String, arguments: [String], directory: URL?,
                        environment: [String: String]? = nil, timeout: TimeInterval) throws -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let directory { process.currentDirectoryURL = directory }
        process.environment = environment ?? ShellEnvironment.environment
        process.standardInput = FileHandle.nullDevice

        let outPipe = Pipe(), errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }

        try process.run()

        // Читаем оба потока параллельно, чтобы процесс не завис на заполненном буфере.
        let out = LockedData(), err = LockedData()
        let eof = DispatchGroup()
        for (pipe, buffer) in [(outPipe, out), (errPipe, err)] {
            eof.enter()
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    eof.leave()
                } else {
                    buffer.append(chunk)
                }
            }
        }

        var timedOut = false
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            process.terminate()
            if finished.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = finished.wait(timeout: .now() + 1)
            }
        }

        // Внуки процесса (фоновые задачи) могут держать трубы открытыми: долго не ждём.
        if eof.wait(timeout: .now() + 1) == .timedOut {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
        }

        return ProcessResult(
            status: process.isRunning ? -1 : process.terminationStatus,
            stdout: out.string,
            stderr: err.string,
            timedOut: timedOut)
    }

    /// Асинхронная обёртка: ждёт на отдельной очереди, не занимая пул потоков Swift Concurrency.
    public static func run(executable: String, arguments: [String], directory: URL?,
                    timeout: TimeInterval) async throws -> ProcessResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try runSync(
                        executable: executable, arguments: arguments,
                        directory: directory, timeout: timeout))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// `make -f <file> <args>` в папке Makefile.
    public static func make(_ arguments: [String], makefile: URL, timeout: TimeInterval = 10) async throws -> ProcessResult {
        try await run(
            executable: "/usr/bin/env",
            arguments: ["make", "-f", makefile.lastPathComponent] + arguments,
            directory: makefile.deletingLastPathComponent(),
            timeout: timeout)
    }
}
