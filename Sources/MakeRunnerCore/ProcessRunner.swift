import CPTY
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

private extension POSIXError {
    static var current: POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

/// Окружение для запуска make — такое же, как в Терминале.
///
/// Приложения из Finder получают урезанное окружение, поэтому берём его у оболочки пользователя:
/// сначала из интерактивной login-оболочки (там читаются и .zprofile, и .zshrc: nvm, pyenv,
/// JAVA_HOME…), а если она не ответила за несколько секунд — хотя бы PATH из login-оболочки.
/// Вычисляется при первом обращении (всегда вне главного потока) и заново по `reload()`.
public enum ShellEnvironment {
    /// Откуда взято окружение.
    public enum Source: Equatable, Sendable {
        /// Интерактивная login-оболочка: всё окружение, как в Терминале.
        case interactiveShell(String)
        /// Интерактивная оболочка не ответила: только PATH из login-оболочки (без .zshrc).
        case loginShellPath(String)
        /// Оболочка не ответила совсем: PATH приложения и стандартные папки Homebrew.
        case fallback
    }

    private static let lock = NSLock()
    private static var cached: (environment: [String: String], source: Source)?

    /// Окружение для make. Первое обращение может занять несколько секунд: не на главном потоке.
    public static var environment: [String: String] { current.environment }

    /// Откуда взято окружение (для настроек).
    public static var source: Source { current.source }

    /// Перечитать окружение у оболочки (например, после правки .zshrc). Не на главном потоке.
    public static func reload() {
        lock.lock()
        cached = nil
        lock.unlock()
        _ = current
    }

    private static var current: (environment: [String: String], source: Source) {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let value = capture()
        cached = value
        return value
    }

    /// Переменные, которые нельзя передавать в make: они меняют его поведение
    /// (например, MAKEFLAGS=-n от родительского make превращает запуск в пробный прогон).
    private static let dropped: Set<String> = [
        "MAKEFLAGS", "MFLAGS", "MAKELEVEL", "MAKEFILES", "MAKE_TERMOUT", "MAKE_TERMERR",
        "PWD", "OLDPWD", "SHLVL", "_", "TERM_SESSION_ID",
    ]

    private static func capture() -> (environment: [String: String], source: Source) {
        var env = ProcessInfo.processInfo.environment
        let shell = env["SHELL"] ?? "/bin/zsh"
        let source: Source

        if let full = captureFullEnvironment(shell: shell, base: env) {
            for (key, value) in full { env[key] = value }
            source = .interactiveShell(shell)
        } else if let path = capturePath(shell: shell, base: env) {
            env["PATH"] = path
            source = .loginShellPath(shell)
        } else {
            let extra = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            env["PATH"] = [env["PATH"], extra].compactMap { $0 }.joined(separator: ":")
            source = .fallback
        }
        for key in dropped { env[key] = nil }

        // Из Finder приложение запускается без LANG (Терминал его задаёт сам). Без UTF-8-локали
        // sh и утилиты портят не-ASCII текст, например «$n» превращается в мусор.
        if env["LC_ALL"] == nil && env["LC_CTYPE"] == nil && env["LANG"] == nil {
            env["LANG"] = utf8Locale()
        }
        return (env, source)
    }

    /// Всё окружение из `$SHELL -l -i`. Метки защищают от баннеров и прочего вывода из rc-файлов.
    private static func captureFullEnvironment(shell: String, base: [String: String]) -> [String: String]? {
        // `env -0` разделяет переменные нулевым байтом: значения с переводом строки и функции bash
        // (`BASH_FUNC_x%%=() {…}`) не путаются. Если `-0` не поддерживается — обычный вывод по строкам.
        let script = #"printf '\n__MR_ENV__\n'; /usr/bin/env -0 2>/dev/null || /usr/bin/env; printf '\n__MR_END__\n'"#
        guard let r = try? ProcessRunner.runSync(
                executable: shell, arguments: ["-l", "-i", "-c", script],
                directory: nil, environment: base, timeout: 6),
              !r.timedOut,
              let body = between(r.stdout, "__MR_ENV__\n", "\n__MR_END__") else { return nil }

        let result = parseEnvOutput(body)
        return result["PATH"] == nil ? nil : result
    }

    /// Разбор вывода `env -0` (переменные через нулевой байт) или `env` (по строкам).
    /// По строкам: новая переменная — строка с непустым именем без пробелов до `=`, остальные строки —
    /// продолжение значения предыдущей.
    public static func parseEnvOutput(_ body: String) -> [String: String] {
        var result: [String: String] = [:]
        if body.contains("\0") {
            for item in body.split(separator: "\0", omittingEmptySubsequences: true) {
                guard let eq = item.firstIndex(of: "="), eq != item.startIndex else { continue }
                result[String(item[..<eq])] = String(item[item.index(after: eq)...])
            }
            return result
        }
        var lastKey: String?
        // `env` заканчивает вывод переводом строки: он не часть значения последней переменной.
        let text = body.hasSuffix("\n") ? String(body.dropLast()) : body
        for line in text.components(separatedBy: "\n") {
            if let eq = line.firstIndex(of: "="), eq != line.startIndex,
               !line[..<eq].contains(where: { $0.isWhitespace }) {
                let key = String(line[..<eq])
                result[key] = String(line[line.index(after: eq)...])
                lastKey = key
            } else if let key = lastKey {
                result[key, default: ""] += "\n" + line
            }
        }
        return result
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
    ///
    /// Процесс запускается в собственной группе: по таймауту SIGTERM, а затем SIGKILL получает вся группа,
    /// в том числе команды из `$(shell ...)`, которые иначе продолжали бы работать после make.
    public static func runSync(executable: String, arguments: [String], directory: URL?,
                        environment: [String: String]? = nil, timeout: TimeInterval) throws -> ProcessResult {
        var outFds: [Int32] = [-1, -1], errFds: [Int32] = [-1, -1]
        guard pipe(&outFds) == 0 else { throw POSIXError.current }
        guard pipe(&errFds) == 0 else {
            outFds.forEach { close($0) }
            throw POSIXError.current
        }
        // Концы труб не должны достаться другим запускаемым процессам (в дочернем stdout и stderr
        // получают копии без этого флага).
        for fd in outFds + errFds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }

        let spawned = spawnGroup(executable: executable, arguments: arguments,
                                 environment: environment ?? ShellEnvironment.environment,
                                 directory: directory?.path, stdout: outFds[1], stderr: errFds[1])
        close(outFds[1])
        close(errFds[1])
        let outHandle = FileHandle(fileDescriptor: outFds[0], closeOnDealloc: true)
        let errHandle = FileHandle(fileDescriptor: errFds[0], closeOnDealloc: true)
        let pid: pid_t
        switch spawned {
        case let .success(p): pid = p
        case let .failure(error): throw error
        }

        // Поток только замечает завершение; статус забирается ниже, после всех сигналов группе.
        let finished = DispatchSemaphore(value: 0)
        let waiter = Thread {
            _ = cpty_wait_exited(pid)
            finished.signal()
        }
        waiter.name = "makerunner.wait.\(pid)"
        waiter.start()

        // Читаем оба потока параллельно, чтобы процесс не завис на заполненном буфере.
        let out = LockedData(), err = LockedData()
        let eof = DispatchGroup()
        for (handle, buffer) in [(outHandle, out), (errHandle, err)] {
            eof.enter()
            handle.readabilityHandler = { handle in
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
        var exited = true
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            // Статус ещё не забран, поэтому номер группы не мог достаться другим процессам.
            kill(-pid, SIGTERM)
            if finished.wait(timeout: .now() + 2) == .timedOut {
                kill(-pid, SIGKILL)
                exited = finished.wait(timeout: .now() + 1) == .success
            } else {
                // make завершился, а его потомки могли пережить SIGTERM.
                kill(-pid, SIGKILL)
            }
        }
        var status: Int32 = -1
        if exited {
            status = cpty_reap(pid, 1)
        } else {
            // Не завершился даже после SIGKILL: заберём статус потом, чтобы не оставить зомби.
            Thread.detachNewThread { _ = cpty_reap(pid, 1) }
        }

        // Внуки процесса (фоновые задачи) могут держать трубы открытыми: долго не ждём.
        if eof.wait(timeout: .now() + 1) == .timedOut {
            outHandle.readabilityHandler = nil
            errHandle.readabilityHandler = nil
        }

        return ProcessResult(
            status: status,
            stdout: out.string,
            stderr: err.string,
            timedOut: timedOut)
    }

    private static func spawnGroup(executable: String, arguments: [String], environment: [String: String],
                                   directory: String?, stdout: Int32, stderr: Int32) -> Result<pid_t, POSIXError> {
        var argv = ([executable] + arguments).map { strdup($0) }
        argv.append(nil)
        var envp = environment.map { strdup("\($0.key)=\($0.value)") }
        envp.append(nil)
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        return argv.withUnsafeBufferPointer { a in
            envp.withUnsafeBufferPointer { e in
                let pid: pid_t
                if let directory {
                    pid = directory.withCString { cpty_spawn_group(executable, a.baseAddress, e.baseAddress, $0, stdout, stderr) }
                } else {
                    pid = cpty_spawn_group(executable, a.baseAddress, e.baseAddress, nil, stdout, stderr)
                }
                return pid > 0 ? .success(pid) : .failure(POSIXError.current)
            }
        }
    }

    /// Асинхронная обёртка: ждёт на отдельной очереди, не занимая пул потоков Swift Concurrency.
    public static func run(executable: String, arguments: [String], directory: URL?,
                    environment: [String: String]? = nil, timeout: TimeInterval) async throws -> ProcessResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try runSync(
                        executable: executable, arguments: arguments,
                        directory: directory, environment: environment, timeout: timeout))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// `make -f <file> <args>` в папке Makefile.
    /// `environment` — nil: окружение оболочки пользователя.
    public static func make(_ arguments: [String], makefile: URL, timeout: TimeInterval = 10,
                            environment: [String: String]? = nil) async throws -> ProcessResult {
        try await run(
            executable: "/usr/bin/env",
            arguments: ["make", "-f", makefile.lastPathComponent] + arguments,
            directory: makefile.deletingLastPathComponent(),
            environment: environment,
            timeout: timeout)
    }

    /// Окружение, в котором сообщения программ — по-английски (`LC_MESSAGES=C`), а кодировка — прежняя.
    /// Нужно там, где вывод разбирается: make, собранный с переводами, печатает `# Files` по-русски.
    public static func englishMessages(_ environment: [String: String]) -> [String: String] {
        var env = environment
        // LC_ALL перекрывает LC_MESSAGES: переносим его в LC_CTYPE, чтобы не потерять UTF-8.
        if let all = env.removeValue(forKey: "LC_ALL"), env["LC_CTYPE"] == nil { env["LC_CTYPE"] = all }
        env["LANGUAGE"] = nil
        env["LC_MESSAGES"] = "C"
        return env
    }
}
