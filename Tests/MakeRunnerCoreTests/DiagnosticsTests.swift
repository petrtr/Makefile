import Foundation
import MakeRunnerCore
import XCTest

final class DiagnosticsTests: XCTestCase {
    private func severity(_ line: String) -> Diagnostic.Severity? {
        DiagnosticDetector.severity(of: line)
    }

    func testErrors() {
        XCTAssertEqual(severity("src/main.c:12:5: error: expected ';' after expression"), .error)
        XCTAssertEqual(severity("main.c:1:10: fatal error: 'foo.h' file not found"), .error)
        XCTAssertEqual(severity("/x/App.swift:3:9: error: cannot find 'x' in scope"), .error)
        XCTAssertEqual(severity("error[E0425]: cannot find value `x` in this scope"), .error)
        XCTAssertEqual(severity("clang: error: linker command failed with exit code 1"), .error)
        XCTAssertEqual(severity("Error: Cannot find module 'express'"), .error)
        XCTAssertEqual(severity("make: *** [build] Error 1"), .error)
        XCTAssertEqual(severity("make[2]: *** No rule to make target 'x'.  Stop."), .error)
        XCTAssertEqual(severity("Makefile:7: *** missing separator.  Stop."), .error)
        XCTAssertEqual(severity("ValueError: invalid literal for int()"), .error)
        XCTAssertEqual(severity("java.lang.IllegalStateException: boom"), .error)
        XCTAssertEqual(severity("--- FAIL: TestParse (0.00s)"), .error)
        XCTAssertEqual(severity("FAIL\texample.com/pkg\t0.01s"), .error)
        XCTAssertEqual(severity("FAILED tests/test_a.py::test_b - assert 1 == 2"), .error)
        XCTAssertEqual(severity("npm ERR! code ELIFECYCLE"), .error)
        XCTAssertEqual(severity("[ERROR] Failed to execute goal"), .error)
    }

    func testWarnings() {
        XCTAssertEqual(severity("src/a.c:3:5: warning: unused variable 'x' [-Wunused-variable]"), .warning)
        XCTAssertEqual(severity("Makefile:12: warning: overriding recipe for target 'all'"), .warning)
        XCTAssertEqual(severity("warning[unused_imports]: unused import"), .warning)
        XCTAssertEqual(severity("[WARNING] Using platform encoding"), .warning)
    }

    func testOrdinaryLines() {
        XCTAssertNil(severity("cc -Wall -Werror -c main.c"))
        XCTAssertNil(severity("Build succeeded: 0 errors, 0 warnings"))
        XCTAssertNil(severity("2 warnings generated."))
        XCTAssertNil(severity("on_error: retry"))
        XCTAssertNil(severity("make: Nothing to be done for `all'."))
        XCTAssertNil(severity("PASS"))
        XCTAssertNil(severity("ok  \texample.com/pkg\t0.01s"))
    }

    func testDiagnosticsCoverWholeLines() {
        let text = "cc main.c\r\nmain.c:1:1: error: boom\r\nok\nmain.c:2:1: warning: hm\n" as NSString
        let found = DiagnosticDetector.diagnostics(in: text, range: NSRange(location: 0, length: text.length))
        XCTAssertEqual(found.map { text.substring(with: $0.range) }, ["main.c:1:1: error: boom", "main.c:2:1: warning: hm"])
        XCTAssertEqual(found.map(\.severity), [.error, .warning])
    }

    func testIndexScansOnlyFinishedLines() {
        var index = DiagnosticIndex()
        let text = NSMutableString(string: "a.c:1: error: one\nb.c:2: err")
        XCTAssertTrue(index.update(with: text))
        XCTAssertEqual(index.items.count, 1)
        // Строка дописана: теперь она законченная.
        text.append("or: two\nplain\n")
        XCTAssertTrue(index.update(with: text))
        XCTAssertEqual(index.items.map { text.substring(with: $0.range) }, ["a.c:1: error: one", "b.c:2: error: two"])
        // Новых ошибок нет — список не меняется, старые строки не проверяются повторно.
        text.append("more\n")
        XCTAssertFalse(index.update(with: text))
        XCTAssertEqual(index.items.count, 2)
        XCTAssertEqual(index.errorCount, 2)
        XCTAssertEqual(index.warningCount, 0)
    }

    func testIndexFinalizesUnterminatedLineOnlyOnce() {
        var index = DiagnosticIndex()
        let text = "warning: earlier\nerror: final" as NSString
        XCTAssertTrue(index.update(with: text))
        XCTAssertEqual(index.errorCount, 0)
        XCTAssertTrue(index.update(with: text, endOfFile: true))
        XCTAssertEqual(index.scannedEnd, text.length)
        XCTAssertFalse(index.update(with: text, endOfFile: true))
        XCTAssertEqual(index.items.map { text.substring(with: $0.range) }, ["warning: earlier", "error: final"])
    }

    func testIndexTrimHeadShiftsRangesAndSelection() {
        var index = DiagnosticIndex()
        let text = NSMutableString(string: "x: error: one\ny: warning: two\nz: error: three\n")
        index.update(with: text)
        index.select(forward: true)
        index.select(forward: true)
        XCTAssertEqual(index.current, 1)
        let cut = ("x: error: one\n" as NSString).length
        text.deleteCharacters(in: NSRange(location: 0, length: cut))
        index.trimHead(cut)
        XCTAssertEqual(index.items.map { text.substring(with: $0.range) }, ["y: warning: two", "z: error: three"])
        XCTAssertEqual(index.current, 0)
        XCTAssertEqual(index.currentItem?.severity, .warning)
    }

    func testIndexRescansWhenTextShrinks() {
        var index = DiagnosticIndex()
        index.update(with: "a: error: one\nb: error: two\n" as NSString)
        XCTAssertEqual(index.items.count, 2)
        XCTAssertTrue(index.update(with: "a: error: one\n" as NSString))
        XCTAssertEqual(index.items.count, 1)
    }

    func testSelectionWrapsAround() {
        var index = DiagnosticIndex()
        XCTAssertFalse(index.select(forward: true))
        XCTAssertNil(index.current)
        index.update(with: "a: error: 1\nb: error: 2\nc: error: 3\n" as NSString)
        index.select(forward: false)
        XCTAssertEqual(index.current, 2)
        index.select(forward: true)
        XCTAssertEqual(index.current, 0)
        index.select(forward: false)
        XCTAssertEqual(index.current, 2)
        index.reset()
        XCTAssertNil(index.current)
        XCTAssertTrue(index.items.isEmpty)
    }

    func testSelectOnlyErrorsOrWarnings() {
        var index = DiagnosticIndex()
        index.update(with: "a: warning: 1\nb: error: 2\nc: warning: 3\nd: warning: 4\ne: error: 5\n" as NSString)
        XCTAssertTrue(index.select(forward: true, only: .error))
        XCTAssertEqual(index.current, 1)
        XCTAssertEqual(index.position?.index, 1)
        XCTAssertEqual(index.position?.total, 2)
        index.select(forward: true, only: .error)
        XCTAssertEqual(index.current, 4)
        index.select(forward: true, only: .error)
        XCTAssertEqual(index.current, 1)
        // С текущей ошибки — к ближайшему предупреждению после неё.
        index.select(forward: true, only: .warning)
        XCTAssertEqual(index.current, 2)
        XCTAssertEqual(index.filter, .warning)
        XCTAssertEqual(index.position?.index, 2)
        XCTAssertEqual(index.position?.total, 3)
        index.select(forward: false, only: .warning)
        XCTAssertEqual(index.current, 0)
        index.select(forward: false, only: .warning)
        XCTAssertEqual(index.current, 3)
        // Все подряд.
        index.select(forward: true)
        XCTAssertEqual(index.current, 4)
        XCTAssertNil(index.filter)
        XCTAssertEqual(index.position?.index, 5)
        XCTAssertEqual(index.position?.total, 5)
    }

    func testSelectOnlyMissingSeverity() {
        var index = DiagnosticIndex()
        index.update(with: "a: warning: 1\n" as NSString)
        XCTAssertFalse(index.select(forward: true, only: .error))
        XCTAssertNil(index.current)
        XCTAssertTrue(index.select(forward: false, only: .warning))
        XCTAssertEqual(index.current, 0)
    }
}
