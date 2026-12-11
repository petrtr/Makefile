import Foundation
import MakeRunnerCore
import XCTest

final class PTYProcessTests: XCTestCase {
    /// Запуск `sh -c script` в терминале; копит вывод и код завершения.
    private final class Run: @unchecked Sendable {
        let pty: PTYProcess
        private let lock = NSLock()
        private var data = Data()
        private(set) var exitCode: Int32?
        let exited = XCTestExpectation(description: "exit")
        let outputEnded = XCTestExpectation(description: "eof")

        init(_ script: String, columns: Int = 80, rows: Int = 24, directory: String? = nil) throws {
            var env = ProcessInfo.processInfo.environment
            env["LANG"] = "en_US.UTF-8"
            pty = try PTYProcess(executable: "/bin/sh", arguments: ["sh", "-c", script], environment: env,
                                 directory: directory, columns: columns, rows: rows)
            pty.start(queue: DispatchQueue(label: "test.read"),
                      onOutput: { [weak self] chunk in self?.append(chunk) },
                      onOutputEnd: { [weak self] in self?.outputEnded.fulfill() },
                      onExit: { [weak self] code in
                          self?.lock.lock(); self?.exitCode = code; self?.lock.unlock()
                          self?.exited.fulfill()
                      })
        }

        private func append(_ chunk: Data) {
            lock.lock(); data.append(chunk); lock.unlock()
        }

        var text: String {
            lock.lock(); defer { lock.unlock() }
            return String(decoding: data, as: UTF8.self)
        }

        /// Ждёт, пока в выводе появится строка.
        func waitFor(_ needle: String, timeout: TimeInterval = 5) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if text.contains(needle) { return true }
                Thread.sleep(forTimeInterval: 0.02)
            }
            return false
        }
    }

    func testOutputAndExactExitCode() throws {
        let run = try Run("printf 'hello\\n'; exit 3")
        wait(for: [run.exited, run.outputEnded], timeout: 5)
        XCTAssertTrue(run.text.contains("hello"))
        XCTAssertEqual(run.exitCode, 3)
    }

    /// Ввод больше буфера терминала доходит целиком: запись ждёт, пока программа читает.
    func testLargeInputIsDeliveredCompletely() throws {
        let run = try Run("stty -echo; wc -l | tr -d ' '")
        let line = String(repeating: "x", count: 99) + "\n"
        let input = Data(String(repeating: line, count: 2000).utf8)
        DispatchQueue.global().async {
            run.pty.write(input)
            run.pty.write(Data([0x04]))   // Ctrl+D: конец ввода
        }
        wait(for: [run.exited], timeout: 15)
        XCTAssertTrue(run.waitFor("2000"), run.text)
        XCTAssertEqual(run.exitCode, 0)
    }

    func testWriteAfterCloseIsIgnored() throws {
        // Если терминал закрыт раньше, чем sleep сделал его управляющим, SIGHUP до sleep не дойдёт:
        // поэтому sleep короткий, а ожидание с запасом.
        let run = try Run("sleep 1")
        run.pty.closeTerminal()
        run.pty.write(Data("ignored\n".utf8))
        wait(for: [run.exited], timeout: 10)
    }

    /// start() после closeTerminal() не должен падать: источник чтения не создаётся, конец вывода приходит сразу.
    func testStartAfterCloseEndsOutput() throws {
        let pty = try PTYProcess(executable: "/bin/sh", arguments: ["sh", "-c", "sleep 5"],
                                 environment: ProcessInfo.processInfo.environment, directory: nil,
                                 columns: 80, rows: 24)
        pty.closeTerminal()
        let ended = XCTestExpectation(description: "eof")
        let exited = XCTestExpectation(description: "exit")
        let queue = DispatchQueue(label: "test.read")
        pty.start(queue: queue, onOutput: { _ in },
                  onOutputEnd: {
                      dispatchPrecondition(condition: .onQueue(queue))
                      ended.fulfill()
                  },
                  onExit: { _ in exited.fulfill() })
        // Закрытый терминал даёт SIGHUP; на всякий случай — и SIGKILL.
        pty.signalGroup(SIGKILL)
        wait(for: [ended, exited], timeout: 5)
    }

    /// После завершения процесса сигнал не уходит ни ему, ни (через повторно выданный pid) чужому процессу.
    func testSignalGroupAfterExitIsHarmless() throws {
        let run = try Run("exit 0")
        wait(for: [run.exited], timeout: 5)
        run.pty.signalGroup(SIGTERM)
        XCTAssertFalse(run.pty.isGroupAlive)
    }

    func testWorkingDirectory() throws {
        let run = try Run("pwd -P", directory: "/usr/bin")
        wait(for: [run.exited, run.outputEnded], timeout: 5)
        XCTAssertTrue(run.text.contains("/usr/bin"))
    }

    func testTerminalSizeAndResize() throws {
        let run = try Run("stty size; read x; stty size", columns: 100, rows: 30)
        XCTAssertTrue(run.waitFor("30 100"))
        run.pty.resize(columns: 132, rows: 40)
        run.pty.write(Data("\n".utf8))
        XCTAssertTrue(run.waitFor("40 132"))
        wait(for: [run.exited], timeout: 5)
    }

    func testUTF8InputModeIsOn() throws {
        let run = try Run("stty -a")
        wait(for: [run.exited, run.outputEnded], timeout: 5)
        XCTAssertTrue(run.text.contains("iutf8"))
        XCTAssertFalse(run.text.contains("-iutf8"))
    }

    func testInputReachesProgram() throws {
        let run = try Run("read name; echo \"hi:$name\"")
        run.pty.write(Data("Пётр\n".utf8))
        XCTAssertTrue(run.waitFor("hi:Пётр"))
        wait(for: [run.exited], timeout: 5)
        XCTAssertEqual(run.exitCode, 0)
    }

    func testCtrlCInterruptsForegroundGroup() throws {
        let run = try Run("trap 'exit 42' INT; echo ready; while :; do sleep 0.1; done")
        XCTAssertTrue(run.waitFor("ready"))
        run.pty.write(Data([0x03]))
        wait(for: [run.exited], timeout: 5)
        XCTAssertEqual(run.exitCode, 42)
    }

    func testEchoDisabledWhileReadingPassword() throws {
        let run = try Run("echo before; stty -echo; echo hidden; read secret; stty echo; echo after")
        XCTAssertTrue(run.waitFor("hidden"))
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertTrue(run.pty.isEchoDisabled)
        run.pty.write(Data("s3cret\n".utf8))
        XCTAssertTrue(run.waitFor("after"))
        XCTAssertFalse(run.text.contains("s3cret"))
        wait(for: [run.exited], timeout: 5)
    }

    func testSignalGroupStopsBackgroundChildren() throws {
        let run = try Run("sleep 30 & echo started; wait")
        XCTAssertTrue(run.waitFor("started"))
        XCTAssertTrue(run.pty.isGroupAlive)
        run.pty.signalGroup(SIGTERM)
        wait(for: [run.exited], timeout: 5)
        XCTAssertEqual(run.exitCode, 128 + SIGTERM)
        // Фоновый sleep тоже получил сигнал.
        let deadline = Date().addingTimeInterval(3)
        while run.pty.isGroupAlive && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertFalse(run.pty.isGroupAlive)
    }

    func testBackgroundProcessKeepsGroupAliveAfterExit() throws {
        // Когда лидер сессии выходит, группа получает SIGHUP: «выживает» только тот, кто его игнорирует (nohup).
        // SIGHUP игнорируется ещё до запуска фонового процесса, иначе он может не успеть.
        let run = try Run("trap '' HUP; sleep 30 >/dev/null 2>&1 </dev/null & echo started")
        wait(for: [run.exited], timeout: 5)
        XCTAssertEqual(run.exitCode, 0)
        XCTAssertTrue(run.pty.isGroupAlive)
        run.pty.signalGroup(SIGKILL)
        let deadline = Date().addingTimeInterval(3)
        while run.pty.isGroupAlive && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertFalse(run.pty.isGroupAlive)
    }

    func testSpawnFailureForMissingDirectory() throws {
        let run = try Run("echo never", directory: "/nonexistent-makerunner-dir")
        wait(for: [run.exited], timeout: 5)
        XCTAssertEqual(run.exitCode, 126)
    }
}
