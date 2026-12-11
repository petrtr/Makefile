import Foundation
import MakeRunnerCore
import XCTest

final class ProcessRunnerTests: XCTestCase {
    private func sh(_ script: String, directory: URL? = nil, timeout: TimeInterval = 10) throws -> ProcessResult {
        try ProcessRunner.runSync(executable: "/bin/sh", arguments: ["-c", script], directory: directory,
                                  environment: ProcessInfo.processInfo.environment, timeout: timeout)
    }

    private func temporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mr-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func isAlive(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    private func waitUntilDead(_ pid: pid_t, timeout: TimeInterval = 3) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while isAlive(pid) && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        return !isAlive(pid)
    }

    func testOutputErrorAndExitCode() throws {
        let r = try sh("echo out; echo err >&2; exit 3")
        XCTAssertEqual(r.stdout, "out\n")
        XCTAssertEqual(r.stderr, "err\n")
        XCTAssertEqual(r.status, 3)
        XCTAssertFalse(r.timedOut)
    }

    func testWorkingDirectoryAndEmptyInput() throws {
        let dir = try temporaryDirectory()
        // stdin — /dev/null: cat сразу получает конец ввода и не ждёт.
        let r = try sh("pwd -P; cat; echo done", directory: dir)
        // В macOS временная папка лежит за ссылкой (/var → /private/var): сравниваем последнюю часть пути.
        let lines = r.stdout.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 3, r.stdout)
        XCTAssertTrue(lines[0].hasSuffix("/" + dir.lastPathComponent), r.stdout)
        XCTAssertEqual(lines.dropFirst().joined(separator: "\n"), "done\n")
    }

    func testMissingDirectoryThrows() {
        XCTAssertThrowsError(try sh("echo never", directory: URL(fileURLWithPath: "/nonexistent-makerunner-dir")))
    }

    func testMissingExecutableThrows() {
        XCTAssertThrowsError(try ProcessRunner.runSync(executable: "/nonexistent-makerunner-tool", arguments: [],
                                                       directory: nil, environment: [:], timeout: 5))
    }

    /// По таймауту завершается вся группа: и сам процесс, и запущенные им команды.
    func testTimeoutStopsWholeGroup() throws {
        let dir = try temporaryDirectory()
        let pidFile = dir.appendingPathComponent("child.pid")
        let started = Date()
        let r = try sh("sleep 47 & echo $! > '\(pidFile.path)'; wait", timeout: 1)
        XCTAssertTrue(r.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 6)
        let text = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let child = try XCTUnwrap(pid_t(text))
        XCTAssertTrue(waitUntilDead(child), "фоновый sleep пережил таймаут")
    }

    /// Команда из $(shell …) медленного Makefile не остаётся работать после таймаута make.
    func testMakeTimeoutStopsShellCommands() async throws {
        let dir = try temporaryDirectory()
        let makefile = dir.appendingPathComponent("Makefile")
        try "SLOW := $(shell echo $$$$ > shell.pid; exec sleep 47)\nall:\n\t@echo $(SLOW)\n"
            .write(to: makefile, atomically: true, encoding: .utf8)
        let r = try await ProcessRunner.make(["-n"], makefile: makefile, timeout: 1)
        XCTAssertTrue(r.timedOut)
        let text = try String(contentsOf: dir.appendingPathComponent("shell.pid"), encoding: .utf8)
        let child = try XCTUnwrap(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertTrue(waitUntilDead(child), "команда из $(shell) пережила таймаут make")
    }

    func testParseEnvOutput() {
        let lines = "PATH=/bin\nBASH_FUNC_mod%%=() {  echo a=b\n}\nMULTI=one\n two=2\nX=\n"
        XCTAssertEqual(ShellEnvironment.parseEnvOutput(lines), [
            "PATH": "/bin", "BASH_FUNC_mod%%": "() {  echo a=b\n}", "MULTI": "one\n two=2", "X": "",
        ])
        let nul = "PATH=/bin\0BASH_FUNC_mod%%=() {  echo\n}\0MULTI=one\ntwo=2\0"
        XCTAssertEqual(ShellEnvironment.parseEnvOutput(nul), [
            "PATH": "/bin", "BASH_FUNC_mod%%": "() {  echo\n}", "MULTI": "one\ntwo=2",
        ])
    }

    func testShellEnvironmentReload() {
        ShellEnvironment.reload()
        XCTAssertNotNil(ShellEnvironment.environment["PATH"])
        XCTAssertNil(ShellEnvironment.environment["MAKEFLAGS"])
    }
}
