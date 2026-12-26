import Foundation
import XCTest
@testable import MakeRunner

final class ProjectWindowTests: XCTestCase {
    func testRecentFileArrowsStopAtListBoundaries() {
        let files = ["a", "b"].map { URL(fileURLWithPath: "/\($0)/Makefile") }
        var selection = RecentFileSelection()
        selection.move(by: 1, in: [])
        XCTAssertNil(selection.selected(in: []))
        XCTAssertEqual(selection.selected(in: files), files.first)
        selection.move(by: -1, in: files)
        XCTAssertEqual(selection.selected(in: files), files.first)
        selection.move(by: 1, in: files)
        XCTAssertEqual(selection.selected(in: files), files.last)
        selection.move(by: 1, in: files)
        XCTAssertEqual(selection.selected(in: files), files.last)
        selection.move(by: -1, in: files)
        XCTAssertEqual(selection.selected(in: files), files.first)
    }

    func testRecentSelectionFollowsFileAfterReorderAndFallsBackAfterRemoval() {
        let a = URL(fileURLWithPath: "/a/Makefile")
        let b = URL(fileURLWithPath: "/b/Makefile")
        let c = URL(fileURLWithPath: "/c/Makefile")
        var selection = RecentFileSelection()
        selection.move(by: 1, in: [a, b, c])
        XCTAssertEqual(selection.selected(in: [c, a, b]), b)
        XCTAssertEqual(selection.selected(in: [c, a]), c)
        XCTAssertNil(selection.selected(in: []))
    }

    private func makefile() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Makefile").standardizedFileURL
        try "build:\n".write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    private func sessionDefaults() throws -> UserDefaults {
        let suite = "ProjectWindowTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    @MainActor
    func testRestoredWelcomeReceivesCommandsWithoutForgettingLastProject() async throws {
        let defaults = try sessionDefaults()
        let store = AppStore(defaults: defaults)
        defer { store.projects.forEach { $0.close() } }
        let a = try makefile(), b = try makefile()
        store.open(a, in: store.activeWindowID)
        let second = try XCTUnwrap(store.openInNewWindow(b))
        store.activateWindow(second)

        // macOS может восстановить пустое окно, для которого ещё нет пути в настройках.
        let welcome = UUID()
        store.activateWindow(welcome)
        XCTAssertEqual(store.activeWindowID, welcome)
        XCTAssertNil(store.selectedProject)
        XCTAssertEqual(defaults.string(forKey: "selectedMakefile"), b.path)
        store.activateWindow(store.newWindow())
        XCTAssertEqual(defaults.string(forKey: "selectedMakefile"), b.path)

        let restored = AppStore(defaults: defaults)
        defer { restored.projects.forEach { $0.close() } }
        XCTAssertEqual(restored.activeWindowID, second)
        XCTAssertEqual(restored.selectedProject?.url, b)
    }

    @MainActor
    func testUnavailableVolumesRetainWindowGroupingAndSelection() async throws {
        let defaults = try sessionDefaults()
        let a = try makefile()
        let b = "/Volumes/\(UUID().uuidString)/Makefile"
        let c = "/Volumes/\(UUID().uuidString)/Makefile"
        let groups = [b: UUID().uuidString, c: UUID().uuidString]
        defaults.set([a.path, b, c], forKey: "openMakefiles")
        defaults.set(groups, forKey: "makefileWindows")
        defaults.set([a.path, b, c], forKey: "windowSelections")
        let store = AppStore(defaults: defaults)
        defer { store.projects.forEach { $0.close() } }
        store.activateWindow(store.newWindow())

        let saved = try XCTUnwrap(defaults.dictionary(forKey: "makefileWindows") as? [String: String])
        XCTAssertEqual(saved[b], groups[b])
        XCTAssertEqual(saved[c], groups[c])
        XCTAssertEqual(Set(defaults.stringArray(forKey: "windowSelections") ?? []), [a.path, b, c])
    }

    @MainActor
    func testFinderRequestBeforeWindowsAppearWinsOverSavedSelection() async throws {
        let defaults = try sessionDefaults()
        let a = try makefile(), b = try makefile()
        let first = UUID(), second = UUID()
        defaults.set([a.path, b.path], forKey: "openMakefiles")
        defaults.set([a.path: first.uuidString, b.path: second.uuidString], forKey: "makefileWindows")
        defaults.set(a.path, forKey: "selectedMakefile")
        let store = AppStore(defaults: defaults)
        defer { store.projects.forEach { $0.close() } }
        XCTAssertEqual(store.open(b, in: first), second)
        var presented: [UUID] = []
        store.presentWindow = { presented.append($0) }
        store.restoreWindows()
        XCTAssertEqual(presented, [first, second])
    }

    @MainActor
    func testReopeningFromSettingsDoesNotLeaveHiddenProjectWindow() async throws {
        let store = AppStore(restoreSession: false)
        defer { store.projects.forEach { $0.close() } }
        let a = try makefile(), b = try makefile()
        let first = store.activeWindowID
        store.open(a, in: first)
        store.closeWindow(first)

        let second = try XCTUnwrap(store.openInNewWindow(b))
        store.activateWindow(second)
        XCTAssertTrue(store.window(first).projects.isEmpty)
        XCTAssertEqual(store.projects.map(\.url), [b])
    }

    @MainActor
    func testNewWindowStartsEmptyAndOpensRecentFileInPlace() async throws {
        let store = AppStore(restoreSession: false)
        defer { store.projects.forEach { $0.close() } }
        let a = try makefile(), b = try makefile()
        let first = store.activeWindowID
        store.open(a, in: first)
        store.open(b, in: first)
        store.close(try XCTUnwrap(store.selectedProject))
        var presented: [UUID] = []
        store.presentWindow = { [weak store] id in
            presented.append(id)
            store?.activateWindow(id)
        }

        let second = store.newWindow()
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(store.activeWindowID, second)
        XCTAssertTrue(store.activeWindow.projects.isEmpty)
        XCTAssertNil(store.selectedProject)
        XCTAssertEqual(store.recent, [b, a])

        XCTAssertEqual(store.open(b, in: second), second)
        XCTAssertEqual(store.selectedProject?.url, b)
        XCTAssertEqual(store.window(first).selectedProject?.url, a)
        XCTAssertEqual(presented, [second])
    }

    @MainActor
    func testOpeningAndClosingFilesKeepsEachWindowSelectionIndependent() async throws {
        let store = AppStore(restoreSession: false)
        defer { store.projects.forEach { $0.close() } }
        let a = try makefile(), b = try makefile(), c = try makefile()
        let first = store.activeWindowID
        XCTAssertEqual(store.open(a, in: first), first)
        let second = try XCTUnwrap(store.openInNewWindow(b))
        XCTAssertNotEqual(first, second)
        store.activateWindow(second)
        XCTAssertEqual(store.selectedProject?.url, b)

        XCTAssertEqual(store.open(c, in: first), first)
        XCTAssertEqual(store.window(first).projects.map(\.url), [a, c])
        XCTAssertEqual(store.window(second).projects.map(\.url), [b])
        store.activateWindow(first)
        let selected = try XCTUnwrap(store.selectedProject)
        XCTAssertEqual(selected.url, c)
        store.close(selected)
        XCTAssertEqual(store.selectedProject?.url, a)
        store.activateWindow(second)
        XCTAssertEqual(store.selectedProject?.url, b)
    }

    @MainActor
    func testRecentFileReusesProjectAndSelectsItInItsOwnWindow() async throws {
        let store = AppStore(restoreSession: false)
        defer { store.projects.forEach { $0.close() } }
        let a = try makefile(), b = try makefile(), c = try makefile()
        let first = store.activeWindowID
        var presented: [UUID] = []
        store.presentWindow = { presented.append($0) }
        XCTAssertEqual(store.open(a, in: first), first)
        let original = try XCTUnwrap(store.window(first).selectedProject)
        XCTAssertEqual(store.open(b, in: first), first)
        let second = try XCTUnwrap(store.openInNewWindow(c))
        store.activateWindow(second)

        XCTAssertEqual(store.openInNewWindow(a), first)
        XCTAssertTrue(store.window(first).selectedProject === original)
        XCTAssertEqual(store.window(second).selectedProject?.url, c)
        XCTAssertEqual(store.projects.count, 3)
        XCTAssertEqual(store.recent, [a, c, b])
        XCTAssertEqual(presented, [second, first])
    }

    @MainActor
    func testRestoresWindowSelectionsFromLegacySessionAndNormalizesRecents() async throws {
        let defaults = try sessionDefaults()
        let a = try makefile(), b = try makefile(), c = try makefile(), d = try makefile()
        defaults.set([a.path, b.path], forKey: "openMakefiles")
        defaults.set(a.path, forKey: "selectedMakefile")
        defaults.set([a.path, a.deletingLastPathComponent().path + "/./Makefile"], forKey: "recentMakefiles")
        let store = AppStore(defaults: defaults)
        let first = store.activeWindowID
        XCTAssertEqual(store.recent, [a])
        XCTAssertEqual(store.selectedProject?.url, a)
        let second = try XCTUnwrap(store.openInNewWindow(c))
        store.activateWindow(second)
        store.open(d, in: second)
        store.projects.forEach { $0.close() }

        let restored = AppStore(defaults: defaults)
        defer { restored.projects.forEach { $0.close() } }
        var presented: [UUID] = []
        restored.presentWindow = { [weak restored] id in
            presented.append(id)
            restored?.activateWindow(id)
        }
        restored.restoreWindows()
        XCTAssertEqual(presented, [first, second])
        XCTAssertEqual(restored.window(first).projects.map(\.url), [a, b])
        XCTAssertEqual(restored.window(first).selectedProject?.url, a)
        XCTAssertEqual(restored.window(second).projects.map(\.url), [c, d])
        XCTAssertEqual(restored.selectedProject?.url, d)
        XCTAssertEqual(restored.recent, [d, c, a])
    }

    @MainActor
    func testClosingWindowKeepsRunningProjectAccessibleWithoutSwitchingSelection() async throws {
        let store = AppStore(restoreSession: false)
        defer { store.projects.forEach { $0.close() } }
        let a = try makefile(), b = try makefile()
        let first = store.activeWindowID
        store.open(a, in: first)
        let second = try XCTUnwrap(store.openInNewWindow(b))
        store.activateWindow(second)
        let running = try XCTUnwrap(store.selectedProject)
        running.run("build")
        let session = try XCTUnwrap(running.activeRun)

        store.closeWindow(second)
        XCTAssertEqual(store.activeWindowID, first)
        XCTAssertEqual(store.selectedProject?.url, a)
        XCTAssertEqual(store.window(first).projects.map(\.url), [a, b])
        store.select(b, in: first)
        XCTAssertTrue(store.selectedProject?.activeRun === session)
    }

    @MainActor
    func testClosingWindowKeepsOtherProjectAndAllowsReopeningFromRecents() async throws {
        let store = AppStore(restoreSession: false)
        defer { store.projects.forEach { $0.close() } }
        let a = try makefile(), b = try makefile()
        let first = store.activeWindowID
        XCTAssertEqual(store.open(a, in: first), first)
        let second = try XCTUnwrap(store.openInNewWindow(b))
        store.activateWindow(second)
        store.closeWindow(second)

        XCTAssertEqual(store.projects.map(\.url), [a])
        XCTAssertEqual(store.window(first).selectedProject?.url, a)
        XCTAssertEqual(store.recent, [b, a])
        let reopened = try XCTUnwrap(store.openInNewWindow(b))
        XCTAssertNotEqual(reopened, second)
        XCTAssertNotEqual(reopened, first)
        XCTAssertEqual(store.window(reopened).selectedProject?.url, b)
    }
}
