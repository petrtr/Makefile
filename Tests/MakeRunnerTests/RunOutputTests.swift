import AppKit
import MakeRunnerCore
import XCTest
@testable import MakeRunner

final class RunOutputTests: XCTestCase {
    /// Используем существующий файл как адрес ссылки, команды выполняются в его папке.
    private let file = URL(fileURLWithPath: #filePath)

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(15)
        while !condition() && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(condition())
    }

    @MainActor
    func testFinalDiagnosticWithoutNewline() async throws {
        let session = RunSession(request: RunRequest(shell: "printf 'warning: first\\nerror: last'; exit 1"),
                                 makefile: file)
        session.start()
        defer { session.stop() }
        try await waitUntil { !session.state.isActive }
        XCTAssertEqual(session.state, .finished(1))
        let text = session.plainText as NSString
        let items = session.output.diagnostics.items
        XCTAssertEqual(items.map(\.severity), [.warning, .error])
        XCTAssertEqual(items.map { text.substring(with: $0.range) }, ["warning: first", "error: last"])
        XCTAssertFalse(session.plainText.hasSuffix("\n"))
    }

    @MainActor
    func testLinkAcrossTerminalReadsWhilePromptRemainsVisible() async throws {
        // Между двумя порциями вывода команда ждёт ответа.
        let script = "stty -echo; printf 'RunOutputTests.swift:1'; read answer; printf '2:4: error: boom\\n'"
        let session = RunSession(request: RunRequest(shell: script), makefile: file)
        session.start()
        defer { session.stop() }
        try await waitUntil { session.plainText.hasSuffix("RunOutputTests.swift:1") }
        session.sendLine("ok")
        try await waitUntil { !session.state.isActive }
        XCTAssertEqual(session.state, .finished(0))
        try checkLink(in: session.output.transcript, reference: "RunOutputTests.swift:12:4", line: 12)
    }

    @MainActor
    func testLinkAcrossColorsAtEOF() async throws {
        let script = "printf 'info\\n+ \\033[31mRunOutput\\033[32mTests.swift:\\033[0m7'"
        let session = RunSession(request: RunRequest(shell: script), makefile: file)
        session.start()
        defer { session.stop() }
        try await waitUntil { !session.state.isActive }
        let text = session.output.transcript
        let offset = try checkLink(in: text, reference: "RunOutputTests.swift:7", line: 7)
        XCTAssertEqual(text.attribute(.foregroundColor, at: offset, effectiveRange: nil) as? NSColor, .systemRed)
        XCTAssertEqual(text.attribute(.foregroundColor, at: offset + 9, effectiveRange: nil) as? NSColor, .systemGreen)
    }

    @MainActor
    func testClearingOutputDropsPreviousPartialLine() async throws {
        let script = "stty -echo; printf 'discard'; read answer; printf 'RunOutputTests.swift:9\\n'"
        let session = RunSession(request: RunRequest(shell: script), makefile: file)
        session.start()
        defer { session.stop() }
        try await waitUntil { session.plainText.hasSuffix("discard") }
        session.output.clear()
        session.sendLine("ok")
        try await waitUntil { !session.state.isActive }
        XCTAssertEqual(session.plainText, "RunOutputTests.swift:9\n")
        try checkLink(in: session.output.transcript, reference: "RunOutputTests.swift:9", line: 9)
    }

    @MainActor
    func testLinkAfterRedrawAndBackspace() throws {
        let linker = FileLinker(baseDirectory: file.deletingLastPathComponent())
        let output = RunOutput()
        let parser = AnsiParser()
        for chunk in ["🙂\nold.swift:14\r", "RunOutputX", "\u{08}Tests.swift:32:1\n🙂"] {
            output.apply(linker.operations(for: parser.feed(chunk), endOfFile: false), endOfFile: false)
        }
        XCTAssertEqual(output.plainText, "🙂\nRunOutputTests.swift:32:1\n🙂")
        try checkLink(in: output.transcript, reference: "RunOutputTests.swift:32:1", line: 32)
        let replay = NSMutableAttributedString()
        for op in try XCTUnwrap(output.ops(since: 0)) { op.apply(to: replay) }
        XCTAssertEqual(replay, output.transcript)
    }

    @discardableResult
    private func checkLink(in text: NSAttributedString, reference: String, line: Int) throws -> Int {
        let range = NSRange(try XCTUnwrap(text.string.range(of: reference)), in: text.string)
        var linkedRange = NSRange()
        let url = try XCTUnwrap(text.attribute(.link, at: range.location, longestEffectiveRange: &linkedRange,
                                              in: NSRange(location: 0, length: text.length)) as? URL)
        let link = try XCTUnwrap(RunOutput.parseLink(url))
        XCTAssertEqual(link.path, file.standardizedFileURL.path)
        XCTAssertEqual(link.line, line)
        XCTAssertEqual(linkedRange, range)
        return range.location
    }
}
