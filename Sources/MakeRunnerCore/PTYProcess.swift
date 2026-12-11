import CPTY
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Процесс в собственном псевдотерминале.
///
/// В отличие от `/usr/bin/script` даёт точный код завершения, размер терминала, который
/// меняется вместе с окном, остановку всей группы процессов и признак скрытого ввода (пароля).
/// Процесс — лидер новой сессии и группы: `signalGroup` достаёт и его фоновые процессы.
public final class PTYProcess: @unchecked Sendable {
    public enum SpawnError: Error, LocalizedError {
        case failed(Int32)

        public var errorDescription: String? {
            switch self {
            case let .failed(code): return String(cString: strerror(code))
            }
        }
    }

    public let pid: pid_t
    private let master: Int32
    private let lock = NSLock()
    private var masterClosed = false
    private var readSource: DispatchSourceRead?
    /// Статус процесса забран (waitpid): с этого момента его pid может достаться другому процессу.
    private var reaped = false
    /// Группа исчезла после сбора статуса: её номер мог достаться другим процессам.
    private var groupGone = false

    /// Запускает `executable` с аргументами (`arguments[0]` — имя программы, как в argv).
    public init(executable: String, arguments: [String], environment: [String: String],
                directory: String?, columns: Int, rows: Int) throws {
        var argv = arguments.map { strdup($0) }
        argv.append(nil)
        var envp = environment.map { strdup("\($0.key)=\($0.value)") }
        envp.append(nil)
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var fd: Int32 = -1
        let cols = UInt16(clamping: max(columns, 20))
        let rowCount = UInt16(clamping: max(rows, 5))
        let spawned: pid_t = argv.withUnsafeBufferPointer { a -> pid_t in
            envp.withUnsafeBufferPointer { e -> pid_t in
                if let directory {
                    return directory.withCString { cwd -> pid_t in
                        cpty_spawn(executable, a.baseAddress, e.baseAddress, cwd, cols, rowCount, &fd)
                    }
                }
                return cpty_spawn(executable, a.baseAddress, e.baseAddress, nil, cols, rowCount, &fd)
            }
        }
        guard spawned > 0 else { throw SpawnError.failed(errno) }
        pid = spawned
        master = fd
        #if canImport(Darwin)
        // Запись в терминал, который уже закрыт, не должна убивать приложение.
        _ = fcntl(master, F_SETNOSIGPIPE, 1)
        #endif
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)
        // Неблокирующий: запись идёт под замком и не должна ждать, пока программа прочитает ввод.
        _ = fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK)
    }

    deinit {
        closeTerminal()
    }

    /// Начинает чтение вывода и ожидание завершения.
    /// `onOutput` вызывается на `queue` с порциями вывода; `onOutputEnd` — когда терминал закрыт всеми
    /// процессами; `onExit` — с кодом завершения (выход или 128 + сигнал) на произвольном потоке.
    public func start(queue: DispatchQueue, onOutput: @escaping (Data) -> Void,
                      onOutputEnd: @escaping () -> Void, onExit: @escaping (Int32) -> Void) {
        lock.lock()
        if masterClosed {
            // Терминал уже закрыт: источник чтения не создаём (неначатый источник нельзя освобождать).
            lock.unlock()
            queue.async(execute: onOutputEnd)
        } else {
            let source = DispatchSource.makeReadSource(fileDescriptor: master, queue: queue)
            let fd = master
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            var ended = false
            source.setEventHandler { [weak self] in
                guard !ended else { return }
                let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                if n > 0 {
                    onOutput(Data(buffer[0..<n]))
                } else if n == 0 || (errno != EINTR && errno != EAGAIN) {
                    // 0 или EIO: все процессы закрыли терминал (или его закрыли мы).
                    ended = true
                    self?.closeTerminal()
                    onOutputEnd()
                }
            }
            // Дескриптор закрывается только после остановки чтения: так read не попадёт в чужой файл.
            source.setCancelHandler { close(fd) }
            readSource = source
            lock.unlock()
            source.resume()
        }

        let pid = self.pid
        let thread = Thread { [weak self] in
            // Сначала только ждём завершения, статус забираем под замком: signalGroup знает,
            // можно ли ещё слать сигнал самому pid.
            _ = cpty_wait_exited(pid)
            let code: Int32
            if let self {
                self.lock.lock()
                code = cpty_reap(pid, 1)
                self.reaped = true
                self.lock.unlock()
            } else {
                code = cpty_reap(pid, 1)
            }
            onExit(code)
        }
        thread.name = "makerunner.wait.\(pid)"
        thread.start()
    }

    /// Пишет байты в терминал (как набранные на клавиатуре). Может ждать, если программа
    /// не читает ввод, поэтому вызывайте не на главном потоке.
    ///
    /// Каждая порция пишется под замком с проверкой, что терминал не закрыт: иначе номер
    /// закрытого дескриптора мог бы достаться другому файлу, и ввод ушёл бы туда.
    public func write(_ data: Data) {
        data.withUnsafeBytes { raw in
            guard var p = raw.baseAddress else { return }
            var left = raw.count
            while left > 0 {
                lock.lock()
                if masterClosed { lock.unlock(); return }
                let n = systemWrite(master, p, left)
                let error = errno
                lock.unlock()
                if n > 0 {
                    left -= n
                    p = p.advanced(by: n)
                } else if n < 0 && error == EAGAIN {
                    // Буфер терминала полон: ждём, пока программа прочитает, без замка.
                    var pfd = pollfd(fd: master, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&pfd, 1, 100)
                } else if !(n < 0 && error == EINTR) {
                    return
                }
            }
        }
    }

    /// Новый размер окна; программы получают SIGWINCH.
    public func resize(columns: Int, rows: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard !masterClosed else { return }
        _ = cpty_set_size(master, UInt16(clamping: max(columns, 20)), UInt16(clamping: max(rows, 5)))
    }

    /// Программа выключила эхо при построчном вводе — ждёт пароль или другой скрытый ввод.
    public var isEchoDisabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !masterClosed && cpty_echo_disabled(master) != 0
    }

    /// Сигнал всей группе процессов (сам процесс и его фоновые задачи).
    public func signalGroup(_ signal: Int32) {
        lock.lock()
        defer { lock.unlock() }
        // Группы ещё нет (процесс только что запущен и не успел стать её лидером) — сигнал самому процессу,
        // но только пока его статус не забран: после этого pid мог достаться чужому процессу.
        guard !groupGone else { return }
        if kill(-pid, signal) != 0 && errno == ESRCH {
            if reaped { groupGone = true } else { kill(pid, signal) }
        }
    }

    /// Живы ли ещё процессы группы (в том числе фоновые, оставшиеся после выхода главного).
    public var isGroupAlive: Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !groupGone else { return false }
        if kill(-pid, 0) == 0 || errno == EPERM { return true }
        // Группа опустела после того, как статус забран: её номер свободен и может достаться
        // чужой группе. Больше её не проверяем и сигналов не шлём.
        if errno == ESRCH && reaped { groupGone = true }
        return false
    }

    /// Закрывает терминал; оставшиеся процессы получают SIGHUP.
    public func closeTerminal() {
        lock.lock()
        defer { lock.unlock() }
        guard !masterClosed else { return }
        masterClosed = true
        if let readSource {
            readSource.cancel()          // закроет дескриптор в обработчике отмены
        } else {
            close(master)
        }
    }
}

private func systemWrite(_ fd: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int {
    #if canImport(Darwin)
    return Darwin.write(fd, buffer, count)
    #else
    return Glibc.write(fd, buffer, count)
    #endif
}
