import MakeRunnerCore
import XCTest

final class MakeDatabaseTests: XCTestCase {
    /// Кусок вывода `make -prq :` (GNU make 3.81 в macOS печатает так же).
    private let sample = """
    # GNU Make 3.81
    # Make data base, printed on Thu Dec 11 12:00:00 2026

    # Variables

    .DEFAULT_GOAL := build

    # Files

    # Not a target:
    Makefile:
    #  Implicit rule search has not been done.

    docs:
    #  Phony target (prerequisite of .PHONY).
    #  commands to execute (from `common.mk', line 3):
    \techo "see docs" \\
    https://example.com/path

    build: lib.a | outdir
    #  commands to execute (from `Makefile', line 5):
    \tcc -o app lib.a

    debug: ENV = dev

    %.o: %.c
    \t$(CC) -c $<

    # Finished Make data base on Thu Dec 11 12:00:00 2026
    """

    func testParsesTargetsSourcesAndPhony() {
        let r = MakeDatabase.parse(sample)
        XCTAssertNil(r.error)
        XCTAssertEqual(r.defaultGoal, "build")
        XCTAssertEqual(r.entries.map(\.name), ["docs", "build"])

        let docs = r.entries[0]
        XCTAssertTrue(docs.isPhony)
        XCTAssertEqual(docs.sourceFile, "common.mk")
        XCTAssertEqual(docs.line, 3)
        XCTAssertEqual(docs.recipe.count, 2)

        let build = r.entries[1]
        XCTAssertFalse(build.isPhony)
        XCTAssertEqual(build.dependencies, ["lib.a"])
        XCTAssertEqual(build.sourceFile, "Makefile")
        XCTAssertEqual(build.recipe, ["cc -o app lib.a"])
    }

    /// A23: продолжение рецепта без таба (`https://...`) не становится целью `https`.
    func testRecipeContinuationIsNotATarget() {
        let names = MakeDatabase.parse(sample).entries.map(\.name)
        XCTAssertFalse(names.contains("https"))
    }

    /// make, пересобрав include-файл, печатает базу заново: берётся последняя.
    func testReprintedDatabaseWins() {
        let text = """
        # Make data base, printed on Thu Dec 11 12:00:00 2026
        # Files

        old:
        \ttrue

        # Finished Make data base on Thu Dec 11 12:00:00 2026
        # Make data base, printed on Thu Dec 11 12:00:01 2026
        # Files

        new:
        \ttrue

        # Finished Make data base on Thu Dec 11 12:00:01 2026
        """
        XCTAssertEqual(MakeDatabase.parse(text).entries.map(\.name), ["new"])
    }

    func testDoubleColonEntriesMerge() {
        let text = """
        # Files

        clean::
        \trm a

        clean:: extra
        \trm b

        # Finished Make data base
        """
        let r = MakeDatabase.parse(text)
        XCTAssertEqual(r.entries.map(\.name), ["clean"])
        XCTAssertEqual(r.entries[0].recipe, ["rm a", "rm b"])
        XCTAssertEqual(r.entries[0].dependencies, ["extra"])
    }
}
