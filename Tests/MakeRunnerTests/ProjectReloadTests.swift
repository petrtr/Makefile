import Foundation
import MakeRunnerCore
import XCTest
@testable import MakeRunner

final class ProjectReloadTests: XCTestCase {
    @MainActor
    func testMissingRequiredIncludeRecoversWhenCreated() async throws {
        let file = try makefile("include missing.mk\nbuild:\n")
        let store = AppStore(restoreSession: false)
        store.trust(file)
        let project = MakefileProject(url: file, store: store)
        defer { project.close() }
        await project.reload()
        XCTAssertTrue(project.databaseError?.contains("missing.mk") == true)
        XCTAssertFalse(project.usedMakeDatabase)
        let include = file.deletingLastPathComponent().appendingPathComponent("missing.mk")
        try "created: ; @echo done\n".write(to: include, atomically: true, encoding: .utf8)
        try await waitUntil { project.target(named: "created") != nil }
        XCTAssertNil(project.databaseError)
        XCTAssertTrue(project.usedMakeDatabase)
    }

    private func makefile(_ text: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("Makefile")
        try text.write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(12)
        while !condition() && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(condition())
    }

    @MainActor
    func testRevokeWhileReadingDatabasePreventsPendingDryRun() async throws {
        try await checkPendingDryRun { $0.revokeTrust() }
    }

    @MainActor
    func testCloseWhileReadingDatabasePreventsPendingDryRun() async throws {
        try await checkPendingDryRun { $0.close() }
    }

    @MainActor
    private func checkPendingDryRun(interrupt: (MakefileProject) -> Void) async throws {
        // Удерживаем первый make до отзыва доверия или закрытия. Считаем реальные
        // вызовы: отбрасывать только результат второго, уже запущенного make, поздно.
        let file = try makefile("""
        LOG := $(shell echo $(MAKECMDGOALS) >> calls; while test ! -f resume; do sleep 0.02; done)
        build: ; @echo test
        """)
        let calls = file.deletingLastPathComponent().appendingPathComponent("calls")
        let resume = file.deletingLastPathComponent().appendingPathComponent("resume")
        let store = AppStore(restoreSession: false)
        let project = MakefileProject(url: file, store: store)
        defer { project.close() }
        let preview = try XCTUnwrap(project.trust(showCommandsFor: "build"))
        try await waitUntil { FileManager.default.fileExists(atPath: calls.path) }
        interrupt(project)
        try Data().write(to: resume)
        await preview.value
        XCTAssertEqual(try String(contentsOf: calls, encoding: .utf8), ":\n")
        XCTAssertTrue(project.dryRuns.isEmpty)
    }

    @MainActor
    func testComputedGoalsWithoutIncludesOfferTrustBeforeRunningMake() async throws {
        let file = try makefile("""
        LOG := $(shell echo read >> calls)
        GOALS := check test
        .PHONY: $(GOALS)
        $(GOALS): ; @echo $@
        """)
        let calls = file.deletingLastPathComponent().appendingPathComponent("calls")
        let store = AppStore(restoreSession: false)
        let project = MakefileProject(url: file, store: store)
        defer { project.close() }
        await project.reload()
        XCTAssertTrue(project.targets.isEmpty)
        XCTAssertTrue(project.databaseNeedsTrust)
        XCTAssertFalse(FileManager.default.fileExists(atPath: calls.path))
        project.trust()
        try await waitUntil { project.usedMakeDatabase }
        XCTAssertEqual(Set(project.targets.map(\.name)), ["check", "test"])
        XCTAssertFalse(project.databaseNeedsTrust)
    }

    @MainActor
    func testRewritingGeneratedIncludeDoesNotLoopOrDisableWatching() async throws {
        let file = try makefile("""
        META := $(shell echo $(MAKECMDGOALS) >> calls; echo 'MODE := debug' > common.mk)
        include common.mk
        build: ; @echo $(MODE)
        """)
        let calls = file.deletingLastPathComponent().appendingPathComponent("calls")
        let include = file.deletingLastPathComponent().appendingPathComponent("common.mk")
        let store = AppStore(restoreSession: false)
        store.trust(file)
        let project = MakefileProject(url: file, store: store)
        defer { project.close() }
        await project.reload()
        let result = try await ProcessRunner.make(["build"], makefile: file)
        XCTAssertEqual(result.status, 0)
        // Пропускаем несколько окон объединения событий (0,3 с каждое).
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertEqual(try String(contentsOf: calls, encoding: .utf8), ":\nbuild\n")
        try "MODE := release\n".write(to: include, atomically: true, encoding: .utf8)
        try await waitUntil {
            (try? String(contentsOf: include, encoding: .utf8)) == "MODE := debug\n"
        }
        try await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertEqual(try String(contentsOf: calls, encoding: .utf8), ":\nbuild\n:\n")
    }

    @MainActor
    func testChangingGeneratedIncludeSettlesAndExternalEditsStillReload() async throws {
        let file = try makefile("""
        META := $(shell echo read >> calls; wc -l < calls | sed 's/^/COUNT := /' > generated.mk)
        include generated.mk
        include targets.mk
        build: ; @echo $(COUNT)
        """)
        let calls = file.deletingLastPathComponent().appendingPathComponent("calls")
        let targets = file.deletingLastPathComponent().appendingPathComponent("targets.mk")
        try "before: ; @echo old\n".write(to: targets, atomically: true, encoding: .utf8)
        let store = AppStore(restoreSession: false)
        store.trust(file)
        let project = MakefileProject(url: file, store: store)
        defer { project.close() }
        await project.reload()
        XCTAssertNotNil(project.target(named: "before"))
        try "after: ; @echo new\n".write(to: targets, atomically: true, encoding: .utf8)
        try await waitUntil { project.target(named: "after") != nil }
        try await Task.sleep(nanoseconds: 900_000_000)
        // Если содержимое меняется в процессе чтения, разрешён один контрольный повтор.
        let reads = try String(contentsOf: calls, encoding: .utf8).split(separator: "\n")
        XCTAssertTrue((2...3).contains(reads.count))
    }

    @MainActor
    func testExternalEditDuringSlowMakeIsNotLost() async throws {
        let file = try makefile("""
        include targets.mk
        WAIT := $(shell if test -f pause; then touch reading; while test ! -f resume; do sleep 0.02; done; fi)
        build: ; @echo test
        """)
        let folder = file.deletingLastPathComponent()
        let targets = folder.appendingPathComponent("targets.mk")
        try "before: ; @echo old\n".write(to: targets, atomically: true, encoding: .utf8)
        let store = AppStore(restoreSession: false)
        store.trust(file)
        let project = MakefileProject(url: file, store: store)
        defer { project.close() }
        await project.reload()
        XCTAssertNotNil(project.target(named: "before"))
        try Data().write(to: folder.appendingPathComponent("pause"))
        let read = Task { await project.reload() }
        try await waitUntil { FileManager.default.fileExists(atPath: folder.appendingPathComponent("reading").path) }
        try "after: ; @echo new\n".write(to: targets, atomically: true, encoding: .utf8)
        try Data().write(to: folder.appendingPathComponent("resume"))
        _ = await read.value
        XCTAssertNotNil(project.target(named: "after"))
    }
}
