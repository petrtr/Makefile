import Foundation
import XCTest
import MakeRunnerCore
@testable import MakeRunner

final class CommandTests: XCTestCase {
    private func fixture(_ text: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mr ' \(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Makefile")
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @MainActor
    func testExactQuickRunTargetPrecedesMatchingCommand() async throws {
        let url = try fixture("deploy:\ndeploy-prod:\n")
        let store = AppStore(restoreSession: false)
        let project = MakefileProject(url: url, store: store)
        defer { project.close() }
        await project.reload()
        let command = project.addCustomCommand(name: "Prod", command: "make deploy-prod")
        let matches = QuickRunView.items(for: "deploy", in: project)
        XCTAssertEqual(matches.first?.request, RunRequest(target: "deploy"))
        XCTAssertEqual(matches.filter { $0.title == "deploy" }.count, 1)
        XCTAssertTrue(matches.contains { $0.commandID == command.id })
        XCTAssertEqual(QuickRunView.items(for: "", in: project).first?.commandID, command.id)
    }

    @MainActor
    func testExamplePipelinesPreserveMakeExitCode() async throws {
        let url = try fixture("test check:\n\t@false\n")
        let examples = CustomCommandView.examples.filter { $0.contains("|") }
        XCTAssertFalse(examples.isEmpty)
        for expected: Int32 in [2, 0] {
            if expected == 0 { try "test check:\n\t@echo success\n".write(to: url, atomically: true, encoding: .utf8) }
            for example in examples {
                for shell in ["/bin/zsh", "/bin/bash"] {
                    let r = try await ProcessRunner.run(executable: shell, arguments: ["-c", example],
                                                        directory: url.deletingLastPathComponent(),
                                                        environment: ["PATH": "/usr/bin:/bin"], timeout: 5)
                    XCTAssertEqual(r.status, expected, "\(shell) \(example) \(r.stderr)")
                }
            }
        }
    }

    @MainActor
    func testDerivedCommandDoesNotEmbedSecrets() async throws {
        let url = try fixture("check:\n")
        let store = AppStore(restoreSession: false)
        let project = MakefileProject(url: url, store: store)
        defer { project.close() }
        await project.reload()
        var r = RunRequest(target: "check")
        r.setValue("canary", for: "TOKEN")
        project.setParameters(r, for: "check")
        let command = project.addCustomCommand(basedOn: "check")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(command), as: UTF8.self).contains("canary"))
    }

    @MainActor
    func testEvaluationUsesOverridesAndInvalidatesCache() async throws {
        let url = try fixture("MODE ?= debug\nIMAGE := app-$(MODE)\nshow: ; @echo $(IMAGE)\n")
        let store = AppStore(restoreSession: false)
        store.trust(url)
        let project = MakefileProject(url: url, store: store)
        defer { project.close() }
        await project.reload()
        var r = RunRequest(target: "show")
        r.setValue("release", for: "MODE")
        project.setParameters(r, for: "show")
        await project.evaluate("IMAGE", for: "show")
        XCTAssertEqual(project.evaluated["show"]?["IMAGE"], .value("app-release"))
        await project.evaluate("IMAGE", for: "other")
        XCTAssertEqual(project.evaluated["other"]?["IMAGE"], .value("app-debug"))
        project.setParameters(r.withoutOptions, for: "show")
        XCTAssertNil(project.evaluated["show"]?["IMAGE"])
        XCTAssertEqual(project.evaluated["other"]?["IMAGE"], .value("app-debug"))
    }

    @MainActor
    func testCopiedCommandRespectsCompoundScriptAndQuotedPath() async throws {
        let url = try fixture("check:\n")
        let store = AppStore(restoreSession: false)
        let project = MakefileProject(url: url, store: store)
        defer { project.close() }
        let script = "test -f Makefile && echo 'one two'\nfalse || echo three"
        let copied = project.shellCommand(for: RunRequest(shell: script))
        let r = try await ProcessRunner.run(executable: "/bin/sh", arguments: ["-c", copied],
                                            directory: nil, environment: [:], timeout: 3)
        XCTAssertEqual(r.status, 0)
        XCTAssertEqual(r.stdout, "one two\nthree\n")
    }

    @MainActor
    func testCopiedCommandStopsIfProjectFolderIsMissing() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("Makefile")
        let store = AppStore(restoreSession: false)
        let project = MakefileProject(url: url, store: store)
        defer { project.close() }
        for script in ["echo one; echo two", "echo one\necho two", "false || echo two"] {
            let copied = project.shellCommand(for: RunRequest(shell: script))
            let r = try await ProcessRunner.run(executable: "/bin/sh", arguments: ["-c", copied],
                                                directory: nil, environment: [:], timeout: 3)
            XCTAssertNotEqual(r.status, 0)
            XCTAssertEqual(r.stdout, "")
        }
    }

    func testShellHistoryAndNotificationOmitCommandText() throws {
        let command = CustomCommand(name: "", command: "make TOKEN=canary deploy")
        let history = RunHistoryEntry(request: command.request, startedAt: Date(), duration: 1, outcome: .succeeded)
        let json = String(decoding: try JSONEncoder().encode(history), as: UTF8.self)
        XCTAssertFalse(json.contains("canary"))
        XCTAssertFalse(command.request.redactingSecrets.displayCommand.contains("canary"))
        var memory = ProjectMemory()
        memory.customCommands = [command]
        XCTAssertFalse(memory.historyTitle(for: history).contains("canary"))
    }

    @MainActor
    func testDerivedCommandPreservesConfirmationAndResolvesCurrentSecretOnRepeat() async throws {
        let url = try fixture("deploy-prod: ; @echo \"$(TOKEN)\"\n")
        let store = AppStore(restoreSession: false)
        let project = MakefileProject(url: url, store: store)
        defer { project.close() }
        await project.reload()
        var r = RunRequest(target: "deploy-prod")
        r.setValue("old-canary", for: "TOKEN")
        project.setParameters(r, for: r.primaryTarget)
        var command = project.addCustomCommand(basedOn: r.primaryTarget)
        command.name = "Pipeline"
        command.command += " | cat"
        project.updateCustomCommand(command)
        let item = try XCTUnwrap(QuickRunView.items(for: "pipeline", in: project).first)
        XCTAssertTrue(project.memory.needsConfirmation(for: item.request))
        let history = RunHistoryEntry(request: item.request, startedAt: Date(), duration: 1, outcome: .succeeded)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(history), as: UTF8.self).contains("old-canary"))
        r.setValue("current canary", for: "TOKEN")
        project.setParameters(r, for: r.primaryTarget)
        let memory = try JSONDecoder().decode(ProjectMemory.self, from: JSONEncoder().encode(project.memory))
        let repeated = try XCTUnwrap(memory.repeatRequest(for: history))
        XCTAssertTrue(memory.needsConfirmation(for: repeated))
        XCTAssertEqual(repeated.value(for: "TOKEN"), "current canary")
        let copied = project.shellCommand(for: repeated)
        // На свежем Intel-раннере первый запуск make может занять больше пяти секунд.
        let result = try await ProcessRunner.run(executable: "/bin/sh", arguments: ["-c", copied],
                                                 directory: nil, environment: ["PATH": "/bin:/usr/bin"], timeout: 15)
        XCTAssertFalse(result.timedOut, "Истекло время выполнения скопированной команды. \(result.stderr)")
        XCTAssertEqual(result.status, 0, result.stderr)
        XCTAssertEqual(result.stdout, "current canary\n")
        project.setNeedsConfirmation(false, for: r.primaryTarget)
        XCTAssertFalse(project.memory.needsConfirmation(for: repeated))
        command.command = "echo changed"
        project.updateCustomCommand(command)
        XCTAssertNil(project.memory.repeatRequest(for: history))
        let changed = try XCTUnwrap(project.customCommand(id: command.id))
        XCTAssertFalse(project.shellCommand(for: project.memory.request(for: changed)).contains("canary"))
        project.deleteCustomCommand(id: command.id)
        XCTAssertNil(project.memory.repeatRequest(for: history))
    }

    func testExportRedactsKnownValuesInBodyAndFileName() {
        let url = URL(fileURLWithPath: "/tmp/Makefile")
        var request = RunRequest(target: "build")
        request.setValue("sample-canary", for: "PASSWORD")
        request.setValue("sample-canary-2", for: "TOKEN")
        let run = RunSession(request: request, makefile: url)
        run.output.apply([.append(NSAttributedString(string: "sample-canary-2 sample-canary\n"))], endOfFile: true)
        XCTAssertFalse(run.exportedLog.contains("canary"))
        XCTAssertTrue(run.exportedLog.hasSuffix("••• •••\n"))
        let shell = CustomCommand(name: "", command: "make TOKEN=canary build")
        let other = RunSession(request: shell.request, makefile: url)
        other.output.apply([.append(NSAttributedString(string: "canary\n"))], endOfFile: true)
        XCTAssertFalse(other.exportTitle.contains("canary"))
        XCTAssertFalse(other.exportedLog.contains("canary"))
    }

    @MainActor
    func testLateEvaluationDoesNotReplaceNewResult() async throws {
        let url = try fixture("IMAGE = $(if $(filter old,$(MODE)),$(shell sleep 0.3))app-$(MODE)\nshow:\n")
        let store = AppStore(restoreSession: false)
        store.trust(url)
        let project = MakefileProject(url: url, store: store)
        defer { project.close() }
        var request = RunRequest(target: "show")
        request.setValue("old", for: "MODE")
        project.setParameters(request, for: "show")
        let old = Task { await project.evaluate("IMAGE", for: "show") }
        let deadline = Date().addingTimeInterval(5)
        while project.evaluated["show"] == nil && Date() < deadline { await Task.yield() }
        XCTAssertNotNil(project.evaluated["show"])
        request.setValue("new", for: "MODE")
        project.setParameters(request, for: "show")
        await project.evaluate("IMAGE", for: "show")
        await old.value
        XCTAssertEqual(project.evaluated["show"]?["IMAGE"], .value("app-new"))
    }

    @MainActor
    func testTargetDraftUsesCurrentSecretWithoutSavingScriptOrValue() async throws {
        let url = try fixture("check: ; @echo \"$(TOKEN)\"\n")
        let store = AppStore(restoreSession: false)
        let project = MakefileProject(url: url, store: store)
        defer { project.close() }
        await project.reload()
        var target = RunRequest(target: "check")
        target.setValue("old-canary", for: "TOKEN")
        project.setParameters(target, for: "check")
        let original = project.localCommand(for: "check")
        XCTAssertFalse(original.contains("old-canary"))
        project.setDraft(original + " && echo draft-only", for: "check", original: original)
        target.setValue("new-canary", for: "TOKEN")
        project.setParameters(target, for: "check")
        project.runTarget("check")
        let run = try XCTUnwrap(project.activeRun)
        try await waitForExit(run)
        XCTAssertTrue(run.plainText.contains("new-canary"))
        XCTAssertTrue(run.plainText.contains("draft-only"))
        XCTAssertFalse(run.exportedLog.contains("canary"))
        let history = String(decoding: try JSONEncoder().encode(project.memory.history), as: UTF8.self)
        XCTAssertFalse(history.contains("draft-only"))
        XCTAssertFalse(history.contains("canary"))
        XCTAssertEqual(run.request.baseTarget, "check")
        project.setNeedsConfirmation(true, for: "check")
        project.saveDraftAsNew(for: "check", name: "Check with output")
        let saved = try XCTUnwrap(project.customCommands.first)
        let repeatRun = try XCTUnwrap(project.resolveRun(run.request))
        XCTAssertEqual(saved.version, repeatRun.commandVersion)
        XCTAssertTrue(project.memory.needsConfirmation(for: repeatRun))
        XCTAssertEqual(repeatRun.value(for: "TOKEN"), "new-canary")
        XCTAssertFalse(saved.command.contains("canary"))
    }

    @MainActor
    func testCustomCommandDraftRunsWithoutReplacingSavedCommand() async throws {
        let url = try fixture("check:\n")
        let store = AppStore(restoreSession: false)
        let project = MakefileProject(url: url, store: store)
        defer { project.close() }
        let command = project.addCustomCommand(name: "Check", command: "echo saved-original")
        project.setDraft("echo unsaved-edit", for: MakefileProject.commandTag(command.id), original: command.command)
        project.runCustomCommand(id: command.id)
        let run = try XCTUnwrap(project.activeRun)
        try await waitForExit(run)
        XCTAssertTrue(run.plainText.contains("unsaved-edit"))
        XCTAssertFalse(run.plainText.contains("saved-original"))
        XCTAssertEqual(project.customCommand(id: command.id), command)
        let history = String(decoding: try JSONEncoder().encode(project.memory.history), as: UTF8.self)
        XCTAssertFalse(history.contains("unsaved-edit"))
        XCTAssertEqual(project.resolveRun(run.request)?.shell, "echo unsaved-edit")
        let key = MakefileProject.commandTag(command.id)
        project.setDraft("echo new-edit", for: key, original: command.command)
        XCTAssertNil(project.resolveRun(run.request))
        project.saveDraft(ofCommand: command.id)
        XCTAssertEqual(project.customCommand(id: command.id)?.command, "echo new-edit")
        XCTAssertNil(project.resolveRun(command.request))
    }

    @MainActor
    func testRepeatFromConsoleUsesCurrentSecretAndRejectsStaleVersion() async throws {
        let url = try fixture("check: ; @echo \"$(TOKEN)\"\n")
        let store = AppStore(restoreSession: false)
        let project = MakefileProject(url: url, store: store)
        defer { project.close() }
        var target = RunRequest(target: "check")
        target.setValue("canary-one", for: "TOKEN")
        project.setParameters(target, for: "check")
        let command = project.addCustomCommand(basedOn: "check")
        project.runCustomCommand(id: command.id)
        let first = try XCTUnwrap(project.activeRun)
        try await waitForExit(first)
        XCTAssertTrue(first.plainText.contains("canary-one"))
        XCTAssertFalse(first.exportedLog.contains("canary-one"))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(project.memory.history), as: UTF8.self).contains("canary-one"))
        target.setValue("canary-two", for: "TOKEN")
        project.setParameters(target, for: "check")
        project.run(first.request)
        let second = try XCTUnwrap(project.activeRun)
        try await waitForExit(second)
        XCTAssertTrue(second.plainText.contains("canary-two"))
        project.deleteCustomCommand(id: command.id)
        project.run(first.request)
        XCTAssertEqual(project.runs.count, 2)
    }

    @MainActor
    private func waitForExit(_ run: RunSession) async throws {
        let deadline = Date().addingTimeInterval(15)
        while run.state.isActive && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(run.state, .finished(0))
    }
}
