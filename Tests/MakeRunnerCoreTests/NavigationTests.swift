import Foundation
import MakeRunnerCore
import XCTest

final class NavigationTests: XCTestCase {
    private func refs(_ text: String) -> [String] {
        FileReferenceFinder.references(in: text).map { r in
            "\(r.path):\(r.line)" + (r.column.map { ":\($0)" } ?? "")
        }
    }

    func testCompilerAndMakeErrors() {
        XCTAssertEqual(refs("src/main.c:12:5: error: expected ';'"), ["src/main.c:12:5"])
        XCTAssertEqual(refs("Makefile:7: *** missing separator.  Stop."), ["Makefile:7"])
        XCTAssertEqual(refs("/Users/me/app/Foo.swift:120:9: warning: unused"), ["/Users/me/app/Foo.swift:120:9"])
        XCTAssertEqual(refs("  File ./build.sh:3 failed"), ["./build.sh:3"])
        XCTAssertEqual(refs("see ~/notes.md:4 and ../lib/x.go:15"), ["~/notes.md:4", "../lib/x.go:15"])
    }

    func testNotFileReferences() {
        XCTAssertEqual(refs("Serving HTTP on :: port 8000 (http://[::]:8000/)"), [])
        XCTAssertEqual(refs("open http://localhost:8080/index.html"), [])
        XCTAssertEqual(refs("started at 12:30:05"), [])
        XCTAssertEqual(refs("ratio 3:2"), [])
    }

    func testRangeCoversReference() {
        let text = "ошибка в src/a.c:3: тут"
        let r = FileReferenceFinder.references(in: text)[0]
        XCTAssertEqual((text as NSString).substring(with: r.range), "src/a.c:3")
    }

    /// Длинное «слово» со знаками `+` разбирается быстро (раньше — квадратично).
    func testLongWordWithPlusIsFast() {
        let text = String(repeating: "ab+", count: 20_000) + " src/main.c:3"
        let start = Date()
        XCTAssertEqual(FileReferenceFinder.references(in: text).map(\.path), ["src/main.c"])
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    func testResolve() {
        let dir = URL(fileURLWithPath: "/tmp/project")
        XCTAssertEqual(FileReferenceFinder.resolve("src/a.c", relativeTo: dir).path, "/tmp/project/src/a.c")
        XCTAssertEqual(FileReferenceFinder.resolve("../b.c", relativeTo: dir).path, "/tmp/b.c")
        XCTAssertEqual(FileReferenceFinder.resolve("/etc/hosts", relativeTo: dir).path, "/etc/hosts")
        XCTAssertEqual(FileReferenceFinder.resolve("~/x", relativeTo: dir).path, NSHomeDirectory() + "/x")
    }

    func testFuzzyMatching() {
        let names = ["build", "deploy", "docker-push", "test", "lint", "debug"]
        XCTAssertEqual(Array(FuzzyMatcher.filter("de", names).prefix(2)), ["debug", "deploy"])
        XCTAssertEqual(FuzzyMatcher.filter("dpl", names), ["deploy"])
        XCTAssertEqual(FuzzyMatcher.filter("dp", names).first, "docker-push")
        XCTAssertEqual(FuzzyMatcher.filter("", names), names)
        XCTAssertEqual(FuzzyMatcher.filter("xyz", names), [])
        XCTAssertNotNil(FuzzyMatcher.score("TST", "test"))
    }

    func testEvaluatorArgumentsAndParsing() throws {
        XCTAssertNil(MakeVariableEvaluator.printerMakefile(for: "bad name"))
        XCTAssertNil(MakeVariableEvaluator.printerMakefile(for: "$(shell rm x)"))
        let printer = try XCTUnwrap(MakeVariableEvaluator.printerMakefile(for: "CFLAGS"))
        XCTAssertTrue(printer.contains("\n\t$(info "), "рецепт должен начинаться с табуляции")
        XCTAssertTrue(printer.contains("$(CFLAGS)"))
        XCTAssertEqual(MakeVariableEvaluator.value(from: "noise\n__MAKERUNNER_VALUE_BEGIN__a b__MAKERUNNER_VALUE_END__\n"), "a b")
        XCTAssertNil(MakeVariableEvaluator.value(from: "nothing"))
    }

    /// Настоящий make (на macOS — 3.81) вычисляет рекурсивные переменные и подстановки.
    func testEvaluateWithRealMake() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mr-eval-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let makefile = dir.appendingPathComponent("Makefile")
        try """
        NAME = world
        GREETING = hello $(NAME)
        SRCS = a.c b.c
        OBJS = $(SRCS:.c=.o)
        all:
        \t@echo should not run
        """.write(to: makefile, atomically: true, encoding: .utf8)

        let greeting = await MakeVariableEvaluator.evaluate("GREETING", makefile: makefile)
        XCTAssertEqual(try greeting.get(), "hello world")
        let objs = await MakeVariableEvaluator.evaluate("OBJS", makefile: makefile)
        XCTAssertEqual(try objs.get(), "a.o b.o")
        let missing = await MakeVariableEvaluator.evaluate("UNDEFINED_X", makefile: makefile)
        XCTAssertEqual(try missing.get(), "")
    }
}
