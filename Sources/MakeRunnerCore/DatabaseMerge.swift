import Foundation

/// Дополняет разбор текста Makefile тем, что знает сам make (`MakeDatabase`).
/// Читает include-файлы с диска, поэтому вызывайте не на главном потоке.
public enum DatabaseMerge {
    /// - Parameters:
    ///   - folder: папка Makefile, от неё считаются относительные пути make.
    ///   - mainFile: сам Makefile: его цели уже есть в разборе текста.
    ///   - readText: чтение include-файла (для описаний, разделов и номеров строк).
    public static func merge(_ db: MakeDatabase.Result, into parsed: inout ParsedMakefile,
                             folder: URL, mainFile: URL, readText: (URL) -> String?) {
        if let goal = db.defaultGoal { parsed.defaultGoal = goal }
        // Относительные пути make считаются от папки; URL без «/» в конце понимался бы как файл.
        let folder = URL(fileURLWithPath: folder.path, isDirectory: true)

        // Цели из текста, которых make не знает: их правила в ветке условия, которая сейчас не выполняется.
        // Если make вернул ошибку, его список неполный, и судить по нему нельзя.
        if db.error == nil {
            let known = Dictionary(db.entries.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
            for i in parsed.targets.indices {
                let target = parsed.targets[i]
                guard let entry = known[normalized(target.name)] else {
                    parsed.targets[i].unknownToMake = true
                    continue
                }
                // Цель, упомянутая только в `.PHONY`, make тоже печатает, но без рецепта и зависимостей.
                let makeHasRule = !entry.recipe.isEmpty || !entry.dependencies.isEmpty || entry.sourceFile != nil
                // Зависимости с `$` могут раскрыться в пустоту (`all: $(EMPTY)`): тогда make печатает
                // цель без зависимостей, хотя правило активно.
                let textHasRule = !target.recipe.isEmpty || target.dependencies.contains { !$0.contains("$") }
                if textHasRule && !makeHasRule { parsed.targets[i].unknownToMake = true }
            }
        }

        var index: [String: Int] = [:]
        for (i, t) in parsed.targets.enumerated() { index[normalized(t.name)] = i }

        let main = Paths(mainFile)
        var includeCache: [String: ParsedMakefile] = [:]
        var added: [MakeTarget] = []
        for entry in db.entries {
            if let i = index[entry.name] {
                // Цель уже есть: make точнее знает, phony ли она (`.PHONY: $(LIST)`).
                if entry.isPhony { parsed.targets[i].isPhony = true }
                continue
            }
            let isFromInclude = entry.sourceFile.map { !main.matches($0, folder: folder) } ?? false
            // Остальное без явного признака — файлы и промежуточные цели, их не показываем.
            guard isFromInclude || entry.isPhony else { continue }

            var target = MakeTarget(
                name: entry.name, dependencies: entry.dependencies, recipe: entry.recipe,
                isPhony: entry.isPhony, line: entry.line, sourceFile: isFromInclude ? entry.sourceFile : nil)

            // Описание, раздел и строку правила берём из текста include-файла: make сообщает
            // строку первой команды рецепта, а не самого правила.
            if isFromInclude, let file = entry.sourceFile {
                if includeCache[file] == nil {
                    let fileURL = URL(fileURLWithPath: file, relativeTo: folder)
                    includeCache[file] = readText(fileURL).map(MakefileParser.parse) ?? ParsedMakefile()
                }
                if let doc = includeCache[file]?.targets.first(where: { $0.name == entry.name }) {
                    target.description = doc.description
                    target.section = doc.section
                    target.line = doc.line ?? target.line
                }
            }
            index[entry.name] = parsed.targets.count + added.count
            added.append(target)
        }

        // make печатает цели в порядке своей хеш-таблицы: упорядочиваем по файлу и строке.
        added.sort { a, b in
            let fileA = a.sourceFile ?? "", fileB = b.sourceFile ?? ""
            if fileA != fileB { return fileA < fileB }
            let lineA = a.line ?? Int.max, lineB = b.line ?? Int.max
            return lineA != lineB ? lineA < lineB : a.name < b.name
        }
        parsed.targets += added
    }

    /// make убирает `./` в начале имени цели.
    private static func normalized(_ name: String) -> String {
        var n = Substring(name)
        while n.hasPrefix("./") && n.count > 2 { n = n.dropFirst(2) }
        return String(n)
    }

    /// Путь к Makefile в двух видах: как открыт и с раскрытыми ссылками.
    private struct Paths {
        let standardized: String
        let resolved: String

        init(_ url: URL) {
            standardized = url.standardizedFileURL.path
            resolved = url.resolvingSymlinksInPath().path
        }

        func matches(_ path: String, folder: URL) -> Bool {
            let candidate = URL(fileURLWithPath: path, relativeTo: folder).standardizedFileURL
            return candidate.path == standardized || candidate.resolvingSymlinksInPath().path == resolved
        }
    }
}
