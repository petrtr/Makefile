import Foundation

/// Ссылка на место в файле в выводе команды: `src/main.c:12:5: error…`, `Makefile:7: *** …`.
public struct FileReference: Equatable {
    /// Диапазон `путь:строка[:колонка]` в тексте (UTF-16, как у NSString).
    public var range: NSRange
    public var path: String
    public var line: Int
    public var column: Int?
}

public enum FileReferenceFinder {
    // Путь из «словесных» символов, точек, дефисов и слешей, затем :строка и необязательно :колонка.
    // Перед путём не должно быть букв, цифр и «:», чтобы не ловить хвосты URL (`http://x:80`), и символов
    // самого пути: иначе поиск начинался бы заново после каждого `+` и на длинных словах был бы квадратичным.
    private static let regex = try! NSRegularExpression(
        pattern: #"(?<![\w:/.~+-])((?:~|\.{1,2})?/?(?:[\w.+-]+/)*[\w.+-]+):(\d+)(?::(\d+))?"#)

    /// Все кандидаты в тексте. Существует ли файл, проверяет вызывающий.
    public static func references(in text: String) -> [FileReference] {
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            let path = ns.substring(with: m.range(at: 1))
            guard let line = Int(ns.substring(with: m.range(at: 2))), line > 0,
                  path.rangeOfCharacter(from: .letters) != nil else { return nil }
            let column = m.range(at: 3).location == NSNotFound ? nil : Int(ns.substring(with: m.range(at: 3)))
            return FileReference(range: m.range, path: path, line: line, column: column)
        }
    }

    /// Абсолютный путь: относительные считаются от папки Makefile, `~` — от домашней.
    public static func resolve(_ path: String, relativeTo directory: URL) -> URL {
        if path.hasPrefix("~") { return URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL }
        if path.hasPrefix("/") { return URL(fileURLWithPath: path).standardizedFileURL }
        return directory.appendingPathComponent(path).standardizedFileURL
    }
}

/// Нечёткий поиск цели по буквам: «dpl» находит `deploy`, «tst» — `test`.
public enum FuzzyMatcher {
    /// Оценка совпадения (больше — лучше) или nil, если буквы запроса не идут в имени по порядку.
    public static func score(_ query: String, _ candidate: String) -> Int? {
        let q = Array(query.lowercased().filter { !$0.isWhitespace })
        let c = Array(candidate.lowercased())
        guard !q.isEmpty else { return 0 }
        if c.starts(with: q) { return 1000 - c.count }          // начало имени — лучше всего
        var score = 0
        var qi = 0
        var previous = -2
        for (ci, ch) in c.enumerated() where qi < q.count && ch == q[qi] {
            // Подряд идущие буквы и буквы в начале слова (после -, _, ., /) ценнее.
            if ci == previous + 1 { score += 15 }
            if ci == 0 || "-_./ ".contains(c[ci - 1]) { score += 10 }
            score += 1
            previous = ci
            qi += 1
        }
        guard qi == q.count else { return nil }
        return score - c.count / 4
    }

    /// Имена, подходящие под запрос, лучшие первыми; при равенстве — в исходном порядке.
    public static func filter(_ query: String, _ names: [String]) -> [String] {
        names.enumerated()
            .compactMap { item in score(query, item.element).map { (item.offset, item.element, $0) } }
            .sorted { $0.2 != $1.2 ? $0.2 > $1.2 : $0.0 < $1.0 }
            .map(\.1)
    }
}

/// Вычисление значения переменной самим make: подставляются `$(…)`, include, переменные окружения.
/// make при этом читает Makefile целиком (выполняет `$(shell …)`), поэтому — только для доверенных файлов.
public enum MakeVariableEvaluator {
    private static let begin = "__MAKERUNNER_VALUE_BEGIN__"
    private static let end = "__MAKERUNNER_VALUE_END__"
    private static let target = ".makerunner-print-variable"

    /// Служебный Makefile, который читается после основного (`-f основной -f служебный`). Его цель печатает
    /// значение при раскрытии рецепта, то есть уже после чтения всех Makefile. Так работает и make 3.81
    /// из macOS, в котором нет `--eval`.
    public static func printerMakefile(for name: String) -> String? {
        guard RunRequest.isValidVariableName(name) else { return nil }
        return "\(target):\n\t$(info \(begin)$(\(name))\(end))@:\n"
    }

    /// Аргументы make после `-f основной`. `-n`: рецепты не выполняются (если Makefile навешивает
    /// зависимости на `$(MAKECMDGOALS)`, они не соберутся), а `$(info …)` при раскрытии рецепта печатается.
    public static func arguments(printer: URL, variables: [VariableOverride] = []) -> [String] {
        // Только переопределения, без запуска исходной цели и её зависимостей.
        let overrides = RunRequest(targets: [], variables: variables).makeArguments
        return ["-n", "-s", "--no-print-directory", "-f", printer.path] + overrides + [target]
    }

    /// Значение из вывода make или nil, если служебной строки нет.
    public static func value(from output: String) -> String? {
        guard let a = output.range(of: begin), let b = output.range(of: end, range: a.upperBound..<output.endIndex)
        else { return nil }
        return String(output[a.upperBound..<b.lowerBound])
    }

    /// Вычисляет значение (до 10 секунд).
    public static func evaluate(_ name: String, makefile: URL,
                                variables: [VariableOverride] = []) async -> Result<String, Error> {
        guard let printer = printerMakefile(for: name) else {
            return .failure(NSError(domain: "MakeRunner", code: 1,
                                    userInfo: [NSLocalizedDescriptionKey: L("Неверное имя переменной")]))
        }
        let printerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("makerunner-print-\(UUID().uuidString).mk")
        defer { try? FileManager.default.removeItem(at: printerURL) }
        do {
            try printer.write(to: printerURL, atomically: true, encoding: .utf8)
            let args = arguments(printer: printerURL, variables: variables)
            let r = try await ProcessRunner.make(args, makefile: makefile, timeout: 10)
            if r.timedOut {
                return .failure(NSError(domain: "MakeRunner", code: 2,
                                        userInfo: [NSLocalizedDescriptionKey: L("make не ответил за 10 секунд")]))
            }
            if let v = value(from: r.stdout) { return .success(v) }
            let message = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(NSError(domain: "MakeRunner", code: 3, userInfo: [
                NSLocalizedDescriptionKey: message.isEmpty ? L("make не вернул значение") : String(message.prefix(400)),
            ]))
        } catch {
            return .failure(error)
        }
    }
}
