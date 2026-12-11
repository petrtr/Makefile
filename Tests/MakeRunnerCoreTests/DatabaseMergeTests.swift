import Foundation
import MakeRunnerCore
import XCTest

private extension MakeDatabase.Entry {
    var withoutRecipe: Self {
        var e = self
        e.recipe = []
        return e
    }
}

final class DatabaseMergeTests: XCTestCase {
    private let folder = URL(fileURLWithPath: "/project")
    private var main: URL { folder.appendingPathComponent("Makefile") }

    private func entry(_ name: String, file: String?, line: Int?, phony: Bool = false) -> MakeDatabase.Entry {
        var e = MakeDatabase.Entry(name: name, dependencies: [], recipe: ["echo \(name)"], isPhony: phony)
        e.sourceFile = file
        e.line = line
        return e
    }

    private func merge(_ text: String, _ entries: [MakeDatabase.Entry], error: String? = nil,
                       files: [String: String] = [:]) -> ParsedMakefile {
        var parsed = MakefileParser.parse(text)
        var db = MakeDatabase.Result()
        db.entries = entries
        db.error = error
        DatabaseMerge.merge(db, into: &parsed, folder: folder, mainFile: main) { url in
            files[url.standardizedFileURL.path]
        }
        return parsed
    }

    /// Цель из ложной ветки условия make не знает: она помечена.
    func testTargetsUnknownToMakeAreMarked() {
        let text = "ifdef CI\nci:\n\techo ci\nendif\nbuild:\n\techo build\n"
        let p = merge(text, [entry("build", file: "Makefile", line: 6)])
        XCTAssertEqual(p.targets.map(\.name), ["ci", "build"])
        XCTAssertTrue(p.targets[0].unknownToMake)
        XCTAssertFalse(p.targets[1].unknownToMake)
    }

    /// make 4.3 печатает цель из `.PHONY` даже без правила — но без рецепта.
    func testPhonyOnlyEntryWithoutRuleIsUnknown() {
        let text = ".PHONY: ci empty\nempty:\nifdef CI\nci:\n\techo ci\nendif\n"
        let p = merge(text, [entry("ci", file: nil, line: nil, phony: true).withoutRecipe,
                             entry("empty", file: nil, line: nil, phony: true).withoutRecipe])
        XCTAssertEqual(p.targets.map(\.name), ["empty", "ci"])
        XCTAssertFalse(p.targets[0].unknownToMake)
        XCTAssertTrue(p.targets[1].unknownToMake)
    }

    func testNothingMarkedWhenMakeFailed() {
        let p = merge("ci:\n\techo\n", [], error: "Makefile:1: *** missing separator")
        XCTAssertFalse(p.targets[0].unknownToMake)
    }

    /// Строка цели из include — строка правила, а не первой команды; порядок — по файлу и строке.
    func testIncludeTargetsUseRuleLineAndFileOrder() {
        let common = "## Документация\ndocs:\n\techo docs\n\nlint: ## Проверка\n\techo lint\n"
        let p = merge("include common.mk\nbuild:\n\techo\n", [
            entry("lint", file: "common.mk", line: 6),
            entry("build", file: "Makefile", line: 3),
            entry("docs", file: "common.mk", line: 3),
            entry("zeta", file: "a.mk", line: 9),
        ], files: ["/project/common.mk": common])
        XCTAssertEqual(p.targets.map(\.name), ["build", "zeta", "docs", "lint"])
        let docs = p.targets[2], lint = p.targets[3]
        XCTAssertEqual(docs.line, 2)
        XCTAssertEqual(docs.description, "Документация")
        XCTAssertEqual(docs.sourceFile, "common.mk")
        XCTAssertEqual(lint.line, 5)
        XCTAssertEqual(lint.description, "Проверка")
        // Файл не прочитался — остаётся строка от make.
        XCTAssertEqual(p.targets[1].line, 9)
    }

    func testPhonyFlagFromMakeAndHiddenFiles() {
        let p = merge("LIST = a\n.PHONY: $(LIST)\na:\n\techo\n", [
            entry("a", file: "Makefile", line: 4, phony: true),
            entry("generated.h", file: "Makefile", line: 10),
            entry("computed", file: nil, line: nil, phony: true),
        ])
        XCTAssertEqual(p.targets.map(\.name), ["a", "computed"])
        XCTAssertTrue(p.targets[0].isPhony)
        XCTAssertNil(p.targets[1].sourceFile)
    }

    /// Со всем настоящим make: include, ложная ветка условия, строка правила.
    func testWithRealMake() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mr-merge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let makefile = dir.appendingPathComponent("Makefile")
        try "include common.mk\n.PHONY: build ci\nbuild: ## Сборка\n\t@echo build\nifdef MAKERUNNER_TEST_CI\nci:\n\t@echo ci\nendif\n"
            .write(to: makefile, atomically: true, encoding: .utf8)
        try ".PHONY: docs\n\n## Документация\ndocs:\n\t@echo docs\n"
            .write(to: dir.appendingPathComponent("common.mk"), atomically: true, encoding: .utf8)

        let db = await MakeDatabase.load(makefile: makefile)
        XCTAssertNil(db.error)
        var parsed = MakefileParser.parse(try String(contentsOf: makefile, encoding: .utf8))
        DatabaseMerge.merge(db, into: &parsed, folder: dir, mainFile: makefile) { try? String(contentsOf: $0, encoding: .utf8) }

        XCTAssertEqual(parsed.targets.map(\.name), ["build", "ci", "docs"])
        XCTAssertFalse(parsed.targets[0].unknownToMake)
        XCTAssertTrue(parsed.targets[1].unknownToMake)
        XCTAssertEqual(parsed.targets[2].line, 4)
        XCTAssertEqual(parsed.targets[2].description, "Документация")
    }

    /// Ошибка чтения посреди файла видна как ошибка, а не как «неактивные» цели.
    func testReadErrorWithRealMake() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mr-merge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let makefile = dir.appendingPathComponent("Makefile")
        try "ifndef MAKERUNNER_TEST_ENV\n$(error ENV is required)\nendif\n.PHONY: all\nall:\n\t@echo all\n"
            .write(to: makefile, atomically: true, encoding: .utf8)

        let db = await MakeDatabase.load(makefile: makefile)
        XCTAssertEqual(db.error.map { $0.contains("ENV is required") }, true, db.error ?? "nil")
        var parsed = MakefileParser.parse(try String(contentsOf: makefile, encoding: .utf8))
        DatabaseMerge.merge(db, into: &parsed, folder: dir, mainFile: makefile) { _ in nil }
        XCTAssertEqual(parsed.targets.map(\.name), ["all"])
        XCTAssertFalse(parsed.targets[0].unknownToMake)
    }

    /// Зависимости, раскрывшиеся в пустоту, не делают правило «неактивным».
    func testEmptyExpandedDependenciesWithRealMake() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mr-merge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let makefile = dir.appendingPathComponent("Makefile")
        try "EMPTY :=\n.PHONY: all\nall: $(EMPTY)\ngroup: $(EMPTY)\n"
            .write(to: makefile, atomically: true, encoding: .utf8)

        let db = await MakeDatabase.load(makefile: makefile)
        XCTAssertNil(db.error)
        var parsed = MakefileParser.parse(try String(contentsOf: makefile, encoding: .utf8))
        DatabaseMerge.merge(db, into: &parsed, folder: dir, mainFile: makefile) { _ in nil }
        XCTAssertEqual(parsed.targets.map(\.name), ["all", "group"])
        XCTAssertEqual(parsed.targets.map(\.unknownToMake), [false, false])
    }

    func testReadErrorFromStderr() {
        XCTAssertNil(MakeDatabase.readError(stderr: "make: *** No rule to make target ':'.  Stop.\n"))
        XCTAssertNil(MakeDatabase.readError(stderr: "make: *** No rule to make target `:'.  Stop.\n"))
        XCTAssertNil(MakeDatabase.readError(stderr: "Makefile:3: warning: overriding recipe for target 'a'\n"))
        XCTAssertEqual(MakeDatabase.readError(stderr: "Makefile:2: *** ENV is required.  Stop.\n"),
                       "Makefile:2: *** ENV is required.  Stop.")
    }

    func testEnglishMessagesKeepsEncoding() {
        let env = ProcessRunner.englishMessages(["LC_ALL": "ru_RU.UTF-8", "LANGUAGE": "ru", "PATH": "/bin"])
        XCTAssertEqual(env, ["LC_CTYPE": "ru_RU.UTF-8", "LC_MESSAGES": "C", "PATH": "/bin"])
    }
}
