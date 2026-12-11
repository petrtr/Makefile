import MakeRunnerCore
import XCTest

final class MakefileParserTests: XCTestCase {
    private func parse(_ lines: String...) -> ParsedMakefile {
        MakefileParser.parse(lines.joined(separator: "\n"))
    }

    private func names(_ parsed: ParsedMakefile) -> [String] {
        parsed.targets.map(\.name)
    }

    // MARK: Описания, разделы, цель по умолчанию

    func testDescriptionsAndSections() {
        let p = parse(
            "##@ Проверки",
            "",
            "## Запустить тесты",
            "test:",
            "\tgo test ./...",
            "",
            "lint: ## Проверить стиль",
            "\tshellcheck *.sh",
            "",
            "##@ Сборка",
            "# Обычный комментарий тоже описание",
            "build:",
            "\tgo build"
        )
        XCTAssertEqual(names(p), ["test", "lint", "build"])
        XCTAssertEqual(p.targets[0].description, "Запустить тесты")
        XCTAssertEqual(p.targets[0].section, "Проверки")
        XCTAssertEqual(p.targets[1].description, "Проверить стиль")
        XCTAssertEqual(p.targets[2].description, "Обычный комментарий тоже описание")
        XCTAssertEqual(p.targets[2].section, "Сборка")
        XCTAssertEqual(p.targets[0].recipe, ["go test ./..."])
        XCTAssertEqual(p.targets[0].line, 4)
        XCTAssertEqual(p.defaultGoal, "test")
        XCTAssertFalse(p.defaultGoalIsExplicit)
    }

    func testExplicitDefaultGoal() {
        let p = parse(
            ".DEFAULT_GOAL := help",
            "build:",
            "\ttrue",
            "help:",
            "\techo help"
        )
        XCTAssertEqual(p.defaultGoal, "help")
        XCTAssertTrue(p.defaultGoalIsExplicit)
    }

    func testPhonyAndSpecialTargetsHidden() {
        let p = parse(
            ".PHONY: all clean",
            ".SUFFIXES: .c .o",
            ".c.o:",
            "\t$(CC) -c $<",
            "all: app",
            "clean:",
            "\trm -f app"
        )
        XCTAssertEqual(names(p), ["all", "clean"])
        XCTAssertTrue(p.targets.allSatisfy(\.isPhony))
        XCTAssertEqual(p.targets[0].dependencies, ["app"])
        XCTAssertEqual(p.defaultGoal, "all")
    }

    // MARK: A2 — рецепты скрытых правил не становятся целями

    func testRecipeOfPatternRuleIsNotParsedAsTargets() {
        let p = parse(
            "all: app ## Собрать",
            "",
            "%.o: %.c",
            "\t@echo \"CC: $<\"",
            "\t$(CC) -c $<",
            "",
            "$(BIN): $(OBJS)",
            "\t@echo link: $@",
            "",
            "clean: ## Очистить",
            "\trm -f *.o"
        )
        XCTAssertEqual(names(p), ["all", "clean"])
        XCTAssertEqual(p.targets[1].recipe, ["rm -f *.o"])
        XCTAssertEqual(p.defaultGoal, "all")
    }

    func testDefaultGoalSkipsPatternRuleAtTop() {
        let p = parse(
            "%.o: %.c",
            "\t@echo \"CC: $<\"",
            "build:",
            "\ttrue"
        )
        XCTAssertEqual(names(p), ["build"])
        XCTAssertEqual(p.defaultGoal, "build")
    }

    // MARK: A22 — зависимости и имена

    func testStaticPatternRuleDependencies() {
        let p = parse("a.o b.o: %.o: %.c common.h", "out/x.bin: out/%.bin: src/%.s")
        XCTAssertEqual(names(p), ["a.o", "b.o", "out/x.bin"])
        XCTAssertEqual(p.targets[0].dependencies, ["a.c", "common.h"])
        XCTAssertEqual(p.targets[1].dependencies, ["b.c", "common.h"])
        XCTAssertEqual(p.targets[2].dependencies, ["src/x.s"])
    }

    func testEscapedHashInValue() {
        let p = parse("HASH = a\\#b # комментарий", "TAG := v1 ## Версия")
        XCTAssertEqual(p.variables[0].value, "a#b")
        XCTAssertNil(p.variables[0].description)
        XCTAssertEqual(p.variables[1].value, "v1")
        XCTAssertEqual(p.variables[1].description, "Версия")
    }

    /// Присваивание с табом внутри ifeq склеивается с продолжением, как в make.
    func testTabIndentedContinuationOutsideRule() {
        let p = parse(
            "ifeq ($(OS),Darwin)",
            "\tLDFLAGS += -framework AppKit \\",
            "\t\t-framework Foundation",
            "endif",
            "all:",
            "\techo $(LDFLAGS)"
        )
        XCTAssertEqual(p.variables.first?.name, "LDFLAGS")
        XCTAssertEqual(p.variables.first?.value, "-framework AppKit -framework Foundation")
        XCTAssertEqual(names(p), ["all"])
    }

    func testOrderOnlyPrerequisitesDropped() {
        let p = parse("out: in.txt | build-dir")
        XCTAssertEqual(p.targets.first?.dependencies, ["in.txt"])
    }

    func testDotTargetShownButNotDefault() {
        let p = parse(
            ".venv:",
            "\tpython3 -m venv .venv",
            "setup: .venv ## Окружение",
            "\t.venv/bin/pip install -r requirements.txt"
        )
        XCTAssertEqual(names(p), [".venv", "setup"])
        XCTAssertEqual(p.defaultGoal, "setup")
    }

    func testGroupedTargets() {
        let p = parse("a.h b.h &: schema.json")
        XCTAssertEqual(names(p), ["a.h", "b.h"])
        XCTAssertEqual(p.targets[0].dependencies, ["schema.json"])
    }

    func testDoubleColonRulesMerge() {
        let p = parse(
            "clean::",
            "\trm -f a",
            "clean:: extra",
            "\trm -f b"
        )
        XCTAssertEqual(names(p), ["clean"])
        XCTAssertEqual(p.targets[0].recipe, ["rm -f a", "rm -f b"])
        XCTAssertEqual(p.targets[0].dependencies, ["extra"])
    }

    // MARK: Рецепты и переменные

    func testInlineRecipe() {
        let p = parse("hello: ; echo hi ## не описание: после ;")
        XCTAssertEqual(p.targets.first?.recipe.first?.hasPrefix("echo hi"), true)
    }

    func testTargetSpecificVariableDoesNotCreateTarget() {
        let p = parse(
            "debug: ENV = dev",
            "debug: deploy",
            "deploy:",
            "\t./deploy.sh $(ENV)"
        )
        XCTAssertEqual(names(p), ["debug", "deploy"])
        XCTAssertEqual(p.targets[0].targetVariables, ["ENV = dev"])
    }

    func testVariablesWithDocsAndContinuation() {
        let p = parse(
            "## Порт сервера",
            "PORT ?= 8080",
            "SRCS = main.c \\",
            "       util.c",
            "CFLAGS := -O2 ## Флаги компилятора"
        )
        XCTAssertEqual(p.variables.map(\.name), ["PORT", "SRCS", "CFLAGS"])
        XCTAssertEqual(p.variables[0].description, "Порт сервера")
        XCTAssertTrue(p.variables[0].isOverridable)
        XCTAssertEqual(p.variables[1].value, "main.c util.c")
        XCTAssertEqual(p.variables[2].op, ":=")
        XCTAssertEqual(p.variables[2].value, "-O2")
        XCTAssertEqual(p.variables[2].description, "Флаги компилятора")
        XCTAssertTrue(p.targets.isEmpty)
    }

    func testRecipeContinuationLinesStayInRecipe() {
        let p = parse(
            "deploy:",
            "\tcurl -X POST \\",
            "  https://example.com/hook",
            "after:"
        )
        XCTAssertEqual(names(p), ["deploy", "after"])
        XCTAssertEqual(p.targets[0].recipe.count, 2)
    }

    func testDefineBlockSkipped() {
        let p = parse(
            "define SCRIPT",
            "fake: target",
            "\techo inside",
            "endef",
            "real:",
            "\techo ok"
        )
        XCTAssertEqual(names(p), ["real"])
    }

    func testIncludes() {
        let p = parse("include common.mk $(wildcard *.mk)", "-include $(DEPS)")
        XCTAssertEqual(p.includes, ["common.mk", "$(wildcard *.mk)", "$(DEPS)"])
    }

    func testConditionalInsideRecipeIsContext() {
        let p = parse(
            "run:",
            "ifeq ($(OS),Darwin)",
            "\topen app",
            "endif"
        )
        XCTAssertEqual(p.targets.first?.recipe, ["ifeq ($(OS),Darwin)", "open app", "endif"])
    }

    func testConditionalWithElseInsideRecipe() {
        let p = parse(
            "run:",
            "ifeq ($(OS),Darwin)",
            "\topen app",
            "else",
            "\txdg-open app",
            "endif",
            "",
            "CC = cc"
        )
        XCTAssertEqual(p.targets.first?.recipe, ["ifeq ($(OS),Darwin)", "open app", "else", "xdg-open app", "endif"])
    }

    /// Блок условий после правила, без строк рецепта внутри, к рецепту не относится.
    func testTopLevelConditionalAfterRuleIsNotRecipe() {
        let p = parse(
            "build:",
            "\tcc main.c",
            "",
            "ifeq ($(OS),Darwin)",
            "LDFLAGS += -framework AppKit",
            "else",
            "LDFLAGS += -lm",
            "endif",
            "",
            "test: build",
            "\t./a.out"
        )
        XCTAssertEqual(p.targets.map(\.name), ["build", "test"])
        XCTAssertEqual(p.targets[0].recipe, ["cc main.c"])
        XCTAssertEqual(p.targets[1].recipe, ["./a.out"])
    }

    /// Цель внутри `ifdef CI`: закрывающий endif не попадает в её рецепт.
    func testRuleInsideConditionalDoesNotGetEndif() {
        let p = parse(
            "ifdef CI",
            "ci:",
            "\techo ci",
            "endif",
            "",
            "local:",
            "\techo local"
        )
        XCTAssertEqual(p.targets.first(where: { $0.name == "ci" })?.recipe, ["echo ci"])
        XCTAssertEqual(p.targets.first(where: { $0.name == "local" })?.recipe, ["echo local"])
    }

    func testConditionalAtEndOfFileAfterRule() {
        let p = parse(
            "build:",
            "\tcc main.c",
            "ifdef DEBUG",
            "endif"
        )
        XCTAssertEqual(p.targets.first?.recipe, ["cc main.c"])
    }

    func testReferencedVariablesWithDashAndDot() {
        XCTAssertEqual(MakefileParser.referencedVariables(in: ["docker push $(image-tag) ${app.name}"]),
                       ["image-tag", "app.name"])
    }

    func testWindowsLineEndings() {
        let p = MakefileParser.parse("a: ## Первая\r\n\techo a\r\nb:\r\n")
        XCTAssertEqual(names(p), ["a", "b"])
        XCTAssertEqual(p.targets[0].description, "Первая")
    }

    // MARK: Помощники

    func testIsUserTarget() {
        XCTAssertTrue(MakefileParser.isUserTarget("build"))
        XCTAssertTrue(MakefileParser.isUserTarget(".venv"))
        XCTAssertTrue(MakefileParser.isUserTarget("dist/app.zip"))
        XCTAssertFalse(MakefileParser.isUserTarget(".PHONY"))
        XCTAssertFalse(MakefileParser.isUserTarget(".c.o"))
        XCTAssertFalse(MakefileParser.isUserTarget("%.o"))
        XCTAssertFalse(MakefileParser.isUserTarget("$(BIN)"))
        XCTAssertFalse(MakefileParser.isUserTarget("-include"))
    }

    func testReferencedVariables() {
        let vars = MakefileParser.referencedVariables(in: ["$(CC) -o $@ ${CFLAGS} $(CC)", "echo $$HOME"])
        XCTAssertEqual(vars, ["CC", "CFLAGS"])
    }

    func testTopLevelColonIgnoresAssignmentsAndFunctions() {
        XCTAssertNil(MakefileParser.topLevelColon(in: "A := b"))
        XCTAssertNil(MakefileParser.topLevelColon(in: "A ::= b"))
        let s = "$(patsubst %.c,%.o,$(SRCS:.c=.o)): x"
        let colon = MakefileParser.topLevelColon(in: s)
        XCTAssertEqual(colon.map { String(s[..<$0]) }, "$(patsubst %.c,%.o,$(SRCS:.c=.o))")
    }

    /// Присваивание с вычисляемым именем и двоеточием в значении, `:::=` — не правила.
    func testComputedAssignmentsAreNotRules() {
        let p = MakefileParser.parse("""
        $(PKG)_SITE = http://example.com/downloads
        IMAGE_$(ENV) = registry/app:latest
        LIST += a:b
        FOO :::= bar
        all: ## Цель по умолчанию
        \t@echo all
        a::
        \t@echo a
        """)
        XCTAssertEqual(p.targets.map(\.name), ["all", "a"])
        XCTAssertEqual(p.defaultGoal, "all")
        XCTAssertTrue(p.variables.contains { $0.name == "FOO" && $0.op == ":::=" && $0.value == "bar" })
        XCTAssertNil(MakefileParser.topLevelColon(in: "A :::= b"))
        XCTAssertFalse(MakefileParser.isUserTarget("x/y=z"))
    }
}
