import Foundation

/// Что знает сам make (`make -prq :`): цели из include-файлов, phony-флаги, `.DEFAULT_GOAL`.
/// Внимание: make при этом читает Makefile и выполняет `$(shell ...)` в нём,
/// поэтому вызываем это только для файлов, которым пользователь доверился.
public enum MakeDatabase {

    public struct Entry {
        public let name: String
        public var dependencies: [String]
        public var recipe: [String]
        public var isPhony: Bool
        /// Файл и строка, где задан рецепт (если make это сообщил).
        public var sourceFile: String?
        public var line: Int?

        public init(name: String, dependencies: [String] = [], recipe: [String] = [], isPhony: Bool = false,
                    sourceFile: String? = nil, line: Int? = nil) {
            self.name = name
            self.dependencies = dependencies
            self.recipe = recipe
            self.isPhony = isPhony
            self.sourceFile = sourceFile
            self.line = line
        }
    }

    public struct Result {
        public var entries: [Entry] = []
        public var defaultGoal: String?
        /// Почему не удалось получить базу (таймаут, ошибка make).
        public var error: String?

        public init(entries: [Entry] = [], defaultGoal: String? = nil, error: String? = nil) {
            self.entries = entries
            self.defaultGoal = defaultGoal
            self.error = error
        }
    }

    private static let sourceRegex = try! NSRegularExpression(
        pattern: #"(?:commands|recipe) to execute \(from [`'‘](.+?)['’], line (\d+)\)"#)
    private static let defaultGoalRegex = try! NSRegularExpression(
        pattern: #"^\.DEFAULT_GOAL :?= (\S+)"#)
    // У обязательного include такое же сообщение, но с именем файла вместо `:`.
    // В разных версиях GNU make кавычки различаются, при -k в конце нет Stop.
    private static let probeErrorRegex = try! NSRegularExpression(
        pattern: #"\*\*\* No rule to make target [`'‘]:['’]\.(?:\s+Stop\.)?\s*$"#)

    public static func load(makefile: URL) async -> Result {
        // `-q` ничего не собирает, `-p` печатает базу правил, `-r` убирает встроенные правила
        // (встроенные переменные оставляем: от них могут зависеть условия в Makefile).
        // `:` как цель — пустой «вопрос», чтобы make не проверял цель по умолчанию.
        let r: ProcessResult
        do {
            // Сообщения make — по-английски: по ним разбирается вывод.
            r = try await ProcessRunner.make(["-prq", ":"], makefile: makefile, timeout: 8,
                                             environment: ProcessRunner.englishMessages(ShellEnvironment.environment))
        } catch {
            return Result(error: L("Не удалось запустить make: %@", error.localizedDescription))
        }
        if r.timedOut { return Result(error: L("make -p не ответил за 8 секунд")) }
        var result = parse(r.stdout)
        if !r.stdout.contains("# Files") {
            let message = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            result.error = message.isEmpty ? L("make не вернул список целей") : String(message.prefix(600))
        } else if let message = readError(stderr: r.stderr) {
            // При ошибке чтения ($(error …), синтаксис) make всё равно печатает базу — ту часть, что успел
            // прочитать. Без ошибки цели после неё выглядели бы «неактивными».
            result.error = String(message.prefix(600))
        }
        return result
    }

    /// Ошибка чтения Makefile из stderr `make -prq :` или nil. Ожидаемая ошибка
    /// `No rule to make target ':'` ошибкой не считается.
    public static func readError(stderr: String) -> String? {
        let errors = stderr.components(separatedBy: "\n").filter { line in
            line.contains("*** ") && MakefileParser.match(probeErrorRegex, line) == nil
        }
        guard !errors.isEmpty else { return nil }
        return errors.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func parse(_ output: String) -> Result {
        var result = Result()
        var byName: [String: Int] = [:]          // имя -> индекс в entries (правила `::` повторяются)
        var inFiles = false
        var notATarget = false
        var current: Entry?
        var recipeContinues = false              // прошлая строка рецепта кончалась на `\`

        func flush() {
            guard var c = current else { return }
            // GNU make 3.81 при печати рецепта дописывает в конце строку из одного таба.
            if c.recipe.last == "" { c.recipe.removeLast() }
            if let i = byName[c.name] {
                result.entries[i].recipe += c.recipe
                result.entries[i].isPhony = result.entries[i].isPhony || c.isPhony
                result.entries[i].dependencies += c.dependencies.filter { !result.entries[i].dependencies.contains($0) }
                if result.entries[i].sourceFile == nil {
                    result.entries[i].sourceFile = c.sourceFile
                    result.entries[i].line = c.line
                }
            } else {
                byName[c.name] = result.entries.count
                result.entries.append(c)
            }
            current = nil
        }

        for line in output.components(separatedBy: "\n") {
            // Если make перечитал Makefile (пересобрав include), база печатается заново: берём последнюю.
            if line.hasPrefix("# Make data base, printed on") {
                result = Result()
                byName = [:]
                current = nil
                inFiles = false
                continue
            }
            if !inFiles {
                if line.hasPrefix("# Files") { inFiles = true }
                else if let m = MakefileParser.match(defaultGoalRegex, line) { result.defaultGoal = m[1] }
                continue
            }
            if line.hasPrefix("# Finished Make data base") || line.hasPrefix("# VPATH Search Paths") {
                flush(); inFiles = false; continue
            }

            // Продолжение строки рецепта печатается без таба.
            if recipeContinues {
                current?.recipe.append(line)
                recipeContinues = line.hasSuffix("\\")
                continue
            }
            if line.hasPrefix("# Not a target") { notATarget = true; continue }
            if line.hasPrefix("\t") {
                current?.recipe.append(String(line.dropFirst()))
                recipeContinues = line.hasSuffix("\\")
                continue
            }
            if line.isEmpty { flush(); continue }
            if line.hasPrefix("#") {
                if line.contains("Phony target") { current?.isPhony = true }
                if let m = MakefileParser.match(sourceRegex, line) {
                    current?.sourceFile = m[1]
                    current?.line = Int(m[2])
                }
                continue
            }

            // Строка вида `name: deps` (но не `name := value`).
            guard let colon = line.firstIndex(of: ":") else { continue }
            let after = line.index(after: colon)
            if after < line.endIndex, line[after] == "=" { continue }

            flush()
            let name = String(line[..<colon])
            if notATarget { notATarget = false; continue }
            guard MakefileParser.isUserTarget(name), !name.contains(" ") else { continue }

            var depsPart = String(line[after...])
            if depsPart.hasPrefix(":") { depsPart.removeFirst() }
            if MakefileParser.match(MakefileParser.targetVariableRegex, depsPart) != nil { continue }
            if let bar = depsPart.firstIndex(of: "|") { depsPart = String(depsPart[..<bar]) }
            let deps = depsPart.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            current = Entry(name: name, dependencies: deps, recipe: [], isPhony: false)
        }
        flush()
        return result
    }
}
