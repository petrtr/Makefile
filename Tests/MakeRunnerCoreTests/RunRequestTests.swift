import MakeRunnerCore
import XCTest

final class RunRequestTests: XCTestCase {
    func testPlainTarget() {
        let r = RunRequest(target: "build")
        XCTAssertEqual(r.makeArguments, ["build"])
        XCTAssertEqual(r.displayCommand, "make build")
        XCTAssertFalse(r.hasOptions)
        XCTAssertEqual(r.primaryTarget, "build")
    }

    func testFlagsVariablesAndTargetsOrder() {
        let r = RunRequest(
            targets: ["clean", "build"],
            variables: [VariableOverride(name: "PORT", value: "9000"), VariableOverride(name: "ENV", value: "stage")],
            alwaysMake: true, keepGoing: true, jobs: 4)
        XCTAssertEqual(r.makeArguments, ["-B", "-k", "-j4", "PORT=9000", "ENV=stage", "clean", "build"])
        XCTAssertTrue(r.hasOptions)
    }

    func testSingleJobAddsNoFlag() {
        XCTAssertEqual(RunRequest(targets: ["a"], jobs: 1).makeArguments, ["a"])
        XCTAssertFalse(RunRequest(targets: ["a"], jobs: 1).hasOptions)
    }

    func testInvalidVariableNamesSkippedAndLastValueWins() {
        let r = RunRequest(targets: ["t"], variables: [
            VariableOverride(name: "", value: "x"),
            VariableOverride(name: "A B", value: "x"),
            VariableOverride(name: "-o", value: "x"),
            VariableOverride(name: "A+", value: "x"),
            VariableOverride(name: "A", value: "1"),
            VariableOverride(name: "A", value: "2"),
        ])
        XCTAssertEqual(r.makeArguments, ["A=2", "t"])
    }

    /// make принимает в командной строке `image-tag=v2 app.name=x` — такие переменные не теряются.
    func testVariablesWithDashAndDotArePassed() {
        let r = RunRequest(targets: ["push"], variables: [
            VariableOverride(name: "image-tag", value: "v2"),
            VariableOverride(name: "app.name", value: "x"),
        ])
        XCTAssertEqual(r.makeArguments, ["image-tag=v2", "app.name=x", "push"])
        XCTAssertEqual(r.displayCommand, "make image-tag=v2 app.name=x push")
        XCTAssertTrue(r.hasOptions)
    }

    func testDryRunUsesSameParameters() {
        let r = RunRequest(targets: ["serve"], variables: [VariableOverride(name: "PORT", value: "9000")],
                           alwaysMake: true, jobs: 2)
        XCTAssertEqual(r.dryRunArguments, ["-n", "-B", "-j2", "PORT=9000", "serve"])
        XCTAssertEqual(r.dryRunDisplayCommand, "make -n -B -j2 PORT=9000 serve")
        XCTAssertEqual(RunRequest(target: "build").dryRunArguments, ["-n", "build"])
    }

    func testValuesWithSpacesStayOneArgument() {
        let r = RunRequest(targets: ["greet"], variables: [VariableOverride(name: "NAME", value: "Пётр Т")])
        XCTAssertEqual(r.makeArguments, ["NAME=Пётр Т", "greet"])
        XCTAssertEqual(r.displayCommand, "make 'NAME=Пётр Т' greet")
    }

    func testQuoting() {
        XCTAssertEqual(ShellQuote.quote("simple-1.0/x"), "simple-1.0/x")
        XCTAssertEqual(ShellQuote.quote(""), "''")
        XCTAssertEqual(ShellQuote.quote("it's"), #"'it'\''s'"#)
        XCTAssertEqual(ShellQuote.quote("$HOME"), "'$HOME'")
    }

    func testSetValue() {
        var r = RunRequest(target: "serve")
        r.setValue("9000", for: "PORT")
        XCTAssertEqual(r.value(for: "PORT"), "9000")
        r.setValue("9001", for: "PORT")
        XCTAssertEqual(r.variables.count, 1)
        XCTAssertEqual(r.value(for: "PORT"), "9001")
        r.setValue(nil, for: "PORT")
        XCTAssertNil(r.value(for: "PORT"))
        XCTAssertFalse(r.hasOptions)
    }

    func testVariableNameValidation() {
        for good in ["CFLAGS", "_x9", "9x", "image-tag", "app.name", "ПОРТ", "a/b", "x%"] {
            XCTAssertTrue(RunRequest.isValidVariableName(good), good)
        }
        for bad in ["", "-o", "--jobs", "A B", "A\tB", "A=B", "a:b", "a#b", "$(X)", "a$b", "f(x)", "{x}", "a\\b",
                    "A+", "A?", "A!", "A\n"] {
            XCTAssertFalse(RunRequest.isValidVariableName(bad), bad)
        }
    }

    func testMemoryFavoritesAndRequests() {
        var m = ProjectMemory()
        m.toggleFavorite("deploy")
        XCTAssertTrue(m.isFavorite("deploy"))
        m.toggleFavorite("deploy")
        XCTAssertFalse(m.isFavorite("deploy"))

        var r = m.request(for: "serve")
        XCTAssertEqual(r, RunRequest(target: "serve"))
        r.setValue("9000", for: "PORT")
        m.setRequest(r, for: "serve")
        XCTAssertEqual(m.request(for: "serve").value(for: "PORT"), "9000")
        m.setRequest(r.withoutOptions, for: "serve")
        XCTAssertNil(m.lastRequests["serve"])
    }

    func testHistoryIsLimitedAndNewestFirst() {
        var m = ProjectMemory()
        for i in 0..<(ProjectMemory.historyLimit + 5) {
            m.record(RunHistoryEntry(request: RunRequest(target: "t\(i)"), startedAt: Date(),
                                     duration: 1, outcome: .succeeded))
        }
        XCTAssertEqual(m.history.count, ProjectMemory.historyLimit)
        XCTAssertEqual(m.history.first?.request.primaryTarget, "t\(ProjectMemory.historyLimit + 4)")
    }

    func testMemoryRoundTripsThroughJSON() throws {
        var m = ProjectMemory()
        m.toggleFavorite("all")
        m.setRequest(RunRequest(targets: ["serve"], variables: [VariableOverride(name: "PORT", value: "1")], jobs: 2),
                     for: "serve")
        m.record(RunHistoryEntry(request: RunRequest(target: "x"), startedAt: Date(timeIntervalSince1970: 0),
                                 duration: 2.5, outcome: .failed(2)))
        m.record(RunHistoryEntry(request: RunRequest(target: "y"), startedAt: Date(timeIntervalSince1970: 1),
                                 duration: 0, outcome: .error("нет make")))
        let data = try JSONEncoder().encode(m)
        XCTAssertEqual(try JSONDecoder().decode(ProjectMemory.self, from: data), m)
    }

    func testConfirmationMatchesWordsNotSubstrings() {
        for name in ["deploy", "release-prod", "db:drop", "deployProd", "publish_docs", "k8s/rollback", "PROD"] {
            XCTAssertTrue(ProjectMemory.defaultConfirmation(for: name), name)
        }
        for name in ["product-build", "reproduce", "dropdown", "build", "prodigy", "unreleased"] {
            XCTAssertFalse(ProjectMemory.defaultConfirmation(for: name), name)
        }
    }

    func testConfirmationDefaultsAndOverrides() {
        var m = ProjectMemory()
        XCTAssertTrue(m.needsConfirmation("deploy"))
        XCTAssertTrue(m.needsConfirmation("release-prod"))
        XCTAssertFalse(m.needsConfirmation("build"))
        m.setNeedsConfirmation(false, for: "deploy")
        XCTAssertFalse(m.needsConfirmation("deploy"))
        m.setNeedsConfirmation(true, for: "clean")
        XCTAssertTrue(m.needsConfirmation("clean"))
        m.setNeedsConfirmation(true, for: "deploy")
        XCTAssertNil(m.confirmation["deploy"])
    }

    func testSecretVariableNames() {
        for name in ["TOKEN", "GITHUB_TOKEN", "db-password", "AWS_SECRET_ACCESS_KEY", "api.key", "NPM_AUTH", "Passwd",
                     "authToken", "apiToken", "dbPassword", "clientSecret", "accessKey", "apiKey", "DBPASSWORD",
                     "AUTHTOKEN", "MyApiKey"] {
            XCTAssertTrue(RunRequest.isSecretVariable(name), name)
        }
        for name in ["PORT", "TOKENIZER", "KEYBOARD", "MONKEY", "PWD", "CC", "BYPASS", "keyboardLayout"] {
            XCTAssertFalse(RunRequest.isSecretVariable(name), name)
        }
    }

    /// Для уведомлений и журналов значения секретов заменяются на «•••».
    func testRedactingSecrets() {
        let request = RunRequest(targets: ["deploy"], variables: [
            VariableOverride(name: "ENV", value: "prod"),
            VariableOverride(name: "authToken", value: "s3cr3t"),
            VariableOverride(name: "API_KEY", value: ""),
        ])
        XCTAssertEqual(request.redactingSecrets.displayCommand, "make ENV=prod 'authToken=•••' API_KEY= deploy")
    }

    /// Записи старых версий с открытыми значениями вычищаются при чтении; нечитаемая запись
    /// не обнуляет историю; у параметров без новых полей берутся значения по умолчанию.
    func testOldMemoryIsScrubbedAndReadLeniently() throws {
        let json = #"""
        {"favorites": ["build"],
         "lastRequests": {"serve": {"targets": ["serve"]}},
         "history": [
           {"id": "6F9619FF-8B86-D011-B42D-00C04FC964FF", "startedAt": 0, "duration": 1,
            "outcome": {"succeeded": {}},
            "request": {"targets": ["deploy"], "variables": [{"name": "dbPassword", "value": "p4ss"}],
                        "alwaysMake": false, "keepGoing": false}},
           {"broken": true}
         ]}
        """#
        let memory = try JSONDecoder().decode(ProjectMemory.self, from: Data(json.utf8))
        XCTAssertEqual(memory.favorites, ["build"])
        XCTAssertEqual(memory.lastRequests["serve"], RunRequest(target: "serve"))
        XCTAssertEqual(memory.history.count, 1)
        XCTAssertEqual(memory.history[0].request.value(for: "dbPassword"), "")
        XCTAssertEqual(memory.history[0].redactedVariables, ["dbPassword"])
        let saved = String(decoding: try JSONEncoder().encode(memory), as: UTF8.self)
        XCTAssertFalse(saved.contains("p4ss"))
    }

    /// Значения секретов не попадают в историю; повтор берёт их из текущих параметров.
    func testHistoryRedactsSecrets() throws {
        let request = RunRequest(targets: ["deploy"], variables: [
            VariableOverride(name: "ENV", value: "prod"),
            VariableOverride(name: "API_TOKEN", value: "s3cr3t"),
            VariableOverride(name: "DB_PASSWORD", value: "p4ss"),
        ])
        let entry = RunHistoryEntry(request: request, startedAt: Date(), duration: 1, outcome: .succeeded)
        let json = String(decoding: try JSONEncoder().encode(entry), as: UTF8.self)
        XCTAssertFalse(json.contains("s3cr3t"))
        XCTAssertFalse(json.contains("p4ss"))
        XCTAssertEqual(entry.redactedVariables, ["API_TOKEN", "DB_PASSWORD"])
        XCTAssertEqual(entry.displayCommand, "make ENV=prod 'API_TOKEN=•••' 'DB_PASSWORD=•••' deploy")

        var current = RunRequest(target: "deploy")
        current.setValue("new-token", for: "API_TOKEN")
        XCTAssertEqual(entry.repeatRequest(current: current).makeArguments, ["ENV=prod", "API_TOKEN=new-token", "deploy"])
    }

    func testHistoryWithoutSecretsIsUnchanged() {
        let request = RunRequest(targets: ["serve"], variables: [VariableOverride(name: "PORT", value: "1")])
        let entry = RunHistoryEntry(request: request, startedAt: Date(), duration: 1, outcome: .succeeded)
        XCTAssertNil(entry.redactedVariables)
        XCTAssertEqual(entry.request, request)
        XCTAssertEqual(entry.repeatRequest(current: RunRequest(target: "serve")), request)
        XCTAssertEqual(entry.displayCommand, request.displayCommand)
    }

    func testOldMemoryWithoutNewFieldsDecodes() throws {
        let json = #"{"favorites":["all"],"lastRequests":{},"history":[]}"#
        let m = try JSONDecoder().decode(ProjectMemory.self, from: Data(json.utf8))
        XCTAssertEqual(m.favorites, ["all"])
        XCTAssertTrue(m.confirmation.isEmpty)
        XCTAssertEqual(try JSONDecoder().decode(ProjectMemory.self, from: Data("{}".utf8)), ProjectMemory())
    }

    // MARK: - Свои команды

    func testShellRequestShowsCommandAsIs() {
        let r = RunRequest(shell: "make check 2>&1 | tail -30", label: "check")
        XCTAssertTrue(r.isShell)
        XCTAssertEqual(r.displayCommand, "make check 2>&1 | tail -30")
        XCTAssertFalse(r.hasOptions)
        XCTAssertEqual(r.primaryTarget, "")
    }

    /// Идущий `make` без целей и своя команда — разные запуски; разные команды — тоже.
    func testSameRunDistinguishesShellFromMake() {
        let shell = RunRequest(shell: "ls")
        XCTAssertFalse(shell.sameRun(as: RunRequest(targets: [])))
        XCTAssertFalse(RunRequest(targets: []).sameRun(as: shell))
        XCTAssertFalse(shell.sameRun(as: RunRequest(shell: "pwd")))
        XCTAssertTrue(shell.sameRun(as: RunRequest(shell: "ls", label: "list")))
        XCTAssertTrue(RunRequest(target: "build").sameRun(as: RunRequest(targets: ["build"], jobs: 4)))
    }

    func testShellRequestRoundTrips() throws {
        let r = RunRequest(shell: "make test | grep FAIL", label: "test", baseTarget: "test")
        let decoded = try JSONDecoder().decode(RunRequest.self, from: JSONEncoder().encode(r))
        XCTAssertEqual(decoded, r)
    }

    func testCustomCommandsSavedAndOldMemoryReads() throws {
        var memory = ProjectMemory()
        memory.customCommands = [CustomCommand(name: "", command: "  make check  ")]
        let decoded = try JSONDecoder().decode(ProjectMemory.self, from: JSONEncoder().encode(memory))
        XCTAssertEqual(decoded.customCommands, memory.customCommands)
        XCTAssertEqual(decoded.customCommands[0].title, "make check")
        XCTAssertTrue(decoded.customCommands[0].isRunnable)
        XCTAssertFalse(CustomCommand(name: "x", command: " ").isRunnable)

        let old = try JSONDecoder().decode(ProjectMemory.self, from: Data(#"{"favorites":["build"]}"#.utf8))
        XCTAssertEqual(old.customCommands, [])
    }

    func testLegacyShellHistoryKeepsOnlyReferenceToMatchingVersion() throws {
        let json = #"""
        {"customCommands":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"deploy","command":"make TOKEN=canary deploy"}],
         "history":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC96400","startedAt":0,"duration":1,"outcome":{"succeeded":{}},
                     "request":{"shell":"make TOKEN=canary deploy","label":"deploy"}},
                    {"id":"6F9619FF-8B86-D011-B42D-00C04FC96401","startedAt":0,"duration":1,"outcome":{"succeeded":{}},
                     "request":{"shell":"make TOKEN=canary old","label":"deploy"}}]}
        """#
        let memory = try JSONDecoder().decode(ProjectMemory.self, from: Data(json.utf8))
        let saved = try JSONEncoder().encode(memory.history)
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("canary"))
        let matching = try XCTUnwrap(memory.repeatRequest(for: memory.history[0]))
        XCTAssertTrue(memory.needsConfirmation(for: matching))
        XCTAssertNil(memory.repeatRequest(for: memory.history[1]))
    }

    func testSecretSlotsDoNotShiftWhenFirstBindingIsRemoved() {
        var target = RunRequest(target: "build")
        target.setValue("one", for: "TOKEN")
        target.setValue("two ' spaces", for: "API_KEY")
        var memory = ProjectMemory()
        memory.setRequest(target, for: "build")
        var command = CustomCommand(basedOn: target, makefile: "Custom rules.mk")
        command.command = command.command.replacingOccurrences(of: #"TOKEN="${1}""#, with: "")
        let r = memory.request(for: command)
        XCTAssertEqual(r.shellArguments(executable: "/bin/sh").suffix(2), ["", "two ' spaces"])
        XCTAssertEqual(r.redactedOutput("one two ' spaces"), "one •••")
    }

    func testExportHidesQuotedShellAssignments() {
        let request = RunRequest(shell: #"make 'API_TOKEN=one two' PASSWORD="three four" PORT=42 test"#)
        XCTAssertEqual(request.redactedOutput("one two / three four / 42"), "••• / ••• / 42")
    }
}
