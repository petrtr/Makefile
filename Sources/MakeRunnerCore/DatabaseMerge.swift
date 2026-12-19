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
        // При ошибке чтения база неполная. Оставляем разбор текста как есть.
        guard db.error == nil else { return }
        if let goal = db.defaultGoal { parsed.defaultGoal = goal }
        // Относительные пути make считаются от папки; URL без «/» в конце понимался бы как файл.
        let folder = URL(fileURLWithPath: folder.path, isDirectory: true)
        let main = Paths(mainFile)
        let mainRules = parsed.rules
        var includeRules: [String: ParsedMakefile.Rules] = [:]

        func includeFile(_ entry: MakeDatabase.Entry) -> String? {
            guard let file = entry.sourceFile, file != mainFile.lastPathComponent else { return nil }
            if includeRules[file] != nil { return file }
            return main.matches(file, folder: folder) ? nil : file
        }

        func apply(_ entry: MakeDatabase.Entry, file: String?, to target: inout MakeTarget) {
            target.recipe = entry.recipe
            // Повторные зависимости в make допустимы, в карточке каждая нужна один раз.
            var dependencies = Set<String>()
            target.dependencies = entry.dependencies.filter { dependencies.insert($0).inserted }
            target.isPhony = entry.isPhony
            target.sourceFile = file

            // make сообщает строку первой команды. Ищем ближайшее предшествующее
            // объявление этой же цели в файле активного рецепта.
            let rules: [ParsedMakefile.Rule]?
            if let file {
                if includeRules[file] == nil {
                    let url = URL(fileURLWithPath: file, relativeTo: folder)
                    includeRules[file] = readText(url).map { MakefileParser.parse($0).rules } ?? [:]
                }
                rules = includeRules[file]?[entry.name]
            } else {
                rules = mainRules[entry.name]
            }
            let rule = entry.line.flatMap { line in rules?.last { $0.line <= line } } ?? rules?.first
            target.line = rule?.line ?? entry.line ?? (file == nil ? target.line : nil)
            target.description = rule?.description ?? target.description
            target.section = rule?.section ?? target.section
        }

        let known = Dictionary(db.entries.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        for i in parsed.targets.indices {
            let target = parsed.targets[i]
            let name = MakefileParser.normalizedTargetName(target.name)
            seen.insert(name)
            guard let entry = known[name] else {
                parsed.targets[i].unknownToMake = true
                continue
            }
            // Упоминание в `.PHONY` без активного правила не должно стереть текст неактивной цели.
            // С другой стороны, зависимость с `$` может просто раскрыться в пустоту.
            let makeHasRule = !entry.recipe.isEmpty || !entry.dependencies.isEmpty || entry.sourceFile != nil
            let textHasRule = !target.recipe.isEmpty || target.dependencies.contains { !$0.contains("$") }
            if textHasRule && !makeHasRule {
                parsed.targets[i].unknownToMake = true
                continue
            }
            apply(entry, file: includeFile(entry), to: &parsed.targets[i])
        }

        var added: [MakeTarget] = []
        for entry in db.entries where seen.insert(entry.name).inserted {
            let file = includeFile(entry)
            // Остальное без явного признака — файлы и промежуточные цели, их не показываем.
            guard file != nil || entry.isPhony else { continue }
            var target = MakeTarget(name: entry.name)
            apply(entry, file: file, to: &target)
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
