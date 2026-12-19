import Foundation

/// Разбор текста Makefile: цели, описания, рецепты и переменные.
/// Это эвристика: она понимает обычные Makefile, но не вычисляет make-функции.
/// Цели из include-файлов добавляет `MakeDatabase`.
public enum MakefileParser {

    private static let variableRegex = try! NSRegularExpression(
        pattern: #"^(?:(?:export|override|private)\s+)*([A-Za-z_][A-Za-z0-9_.\-]*)\s*(\?=|:::=|::=|:=|\+=|!=|=)\s*(.*)$"#)

    /// Правая часть правила вида `target: VAR = value`: переменная для цели, а не зависимости.
    /// Общая для разбора текста и базы make.
    static let targetVariableRegex = try! NSRegularExpression(
        pattern: #"^\s*(?:(?:export|override|private)\s+)*[A-Za-z_][A-Za-z0-9_.\-]*\s*(?:\?=|:::=|::=|:=|\+=|!=|=)"#)

    private static let defaultGoalRegex = try! NSRegularExpression(
        pattern: #"^(?:override\s+)?\.DEFAULT_GOAL\s*(?::=|::=|\?=|=)\s*([^\s#]+)"#)

    private static let conditionalWords: Set<String> = ["ifeq", "ifneq", "ifdef", "ifndef", "else", "endif"]
    private static let includeWords: Set<String> = ["include", "-include", "sinclude"]
    private static let otherDirectives: Set<String> = ["vpath", "unexport", "undefine"]

    public static func parse(_ text: String) -> ParsedMakefile {
        var result = ParsedMakefile()
        var order: [String] = []                 // порядок целей в файле
        var targets: [String: MakeTarget] = [:]
        var phony = Set<String>()
        var targetVariables: [String: [String]] = [:]
        var pendingComments: [String] = []       // строки комментариев над текущей строкой, с символами #
        var currentTargets: [String] = []        // цели, которым принадлежат строки рецепта
        var currentSection: String?
        var inDefine = false
        var firstRuleSeen = false
        // true после строки правила: следующие строки с табом — его рецепт, даже если
        // сама цель скрыта (`%.o: %.c`, `$(BIN): ...`). Иначе рецепт читался бы как строки файла.
        var inRule = false
        // Строки условий (ifeq … endif) после правила. Попадают в рецепт как контекст, только если за ними
        // идёт строка рецепта; иначе это условие верхнего уровня и к правилу оно не относится.
        var pendingConditionals: [String] = []
        // Сколько условий, уже показанных в рецепте, ещё не закрыто: их else и endif идут в рецепт сразу.
        var recipeConditionalDepth = 0

        let logicalLines = joinContinuations(text)
        var index = -1
        while index + 1 < logicalLines.count {
            index += 1
            let logical = logicalLines[index]
            let lineNumber = logical.line
            var line = logical.text

            // Строка рецепта (начинается с таба внутри правила).
            if logical.isRecipe {
                if inRule && !inDefine {
                    let cmd = String(line.dropFirst())
                    for name in currentTargets { targets[name]?.recipe += pendingConditionals + [cmd] }
                    for word in pendingConditionals.map(firstWord) {
                        recipeConditionalDepth = max(0, recipeConditionalDepth + conditionalDepthChange(word))
                    }
                    pendingConditionals = []
                    pendingComments = []
                    continue
                }
                // Таб вне правила (например, внутри ifeq) — обычная строка. joinContinuations не знает,
                // правило это или нет, и оставил её продолжения отдельными строками: склеиваем, как make.
                line = String(line.drop(while: { $0 == "\t" }))
                while line.hasSuffix("\\"), index + 1 < logicalLines.count, logicalLines[index + 1].isRecipe {
                    index += 1
                    var head = Substring(line.dropLast())
                    while let last = head.last, last == " " || last == "\t" { head = head.dropLast() }
                    let next = logicalLines[index].text.drop(while: { $0 == " " || $0 == "\t" })
                    line = String(head) + " " + next
                }
            }

            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Блок define ... endef пропускаем целиком.
            if inDefine {
                if trimmed == "endef" || trimmed.hasPrefix("endef ") || trimmed.hasPrefix("endef#") { inDefine = false }
                continue
            }
            if isDefine(trimmed) {
                inDefine = true
                currentTargets = []
                inRule = false
                pendingComments = []
                continue
            }

            if trimmed.isEmpty {
                pendingComments = []
                continue
            }

            if trimmed.hasPrefix("#") {
                if trimmed.hasPrefix("##@") {
                    let title = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    currentSection = title.isEmpty ? nil : title
                    pendingComments = []
                } else {
                    pendingComments.append(trimmed)
                }
                continue
            }

            let firstWord = Self.firstWord(trimmed)

            if conditionalWords.contains(firstWord) {
                // Условия внутри правила показываем в рецепте как контекст.
                if !currentTargets.isEmpty {
                    if recipeConditionalDepth > 0 && pendingConditionals.isEmpty {
                        for name in currentTargets { targets[name]?.recipe.append(trimmed) }
                        recipeConditionalDepth = max(0, recipeConditionalDepth + conditionalDepthChange(firstWord))
                    } else {
                        pendingConditionals.append(trimmed)
                    }
                }
                pendingComments = []
                continue
            }

            // Любая другая строка завершает рецепт: отложенные условия к нему не относятся.
            pendingConditionals = []
            recipeConditionalDepth = 0

            if includeWords.contains(firstWord) {
                let rest = String(trimmed.dropFirst(firstWord.count))
                result.includes.append(contentsOf: splitTopLevelWords(stripComment(rest)))
                pendingComments = []
                currentTargets = []
                inRule = false
                continue
            }

            if otherDirectives.contains(firstWord) {
                pendingComments = []
                continue
            }

            if let m = match(defaultGoalRegex, trimmed) {
                result.defaultGoal = m[1]
                result.defaultGoalIsExplicit = true
                pendingComments = []
                currentTargets = []
                inRule = false
                continue
            }

            // Переменная (проверяем раньше правила: `A := b` тоже содержит двоеточие).
            if let m = match(variableRegex, trimmed) {
                let (value, inlineDoc) = splitInlineDoc(m[3])
                let doc = inlineDoc ?? docFromComments(pendingComments)
                result.variables.append(MakeVariable(
                    name: m[1], op: m[2], value: value, description: doc, line: lineNumber))
                pendingComments = []
                currentTargets = []
                inRule = false
                continue
            }

            // Правило: `a b: deps ## описание`. Двоеточие ищем вне $(...).
            guard let colon = topLevelColon(in: trimmed) else {
                pendingComments = []
                currentTargets = []
                inRule = false
                continue
            }

            // `a b &: deps` — группа целей; знак & к имени не относится.
            let names = trimmed[..<colon].split(whereSeparator: { $0 == " " || $0 == "\t" })
                .map { String($0.hasSuffix("&") ? $0.dropLast() : $0) }
                .filter { !$0.isEmpty }
            var rest = String(trimmed[trimmed.index(after: colon)...])
            if rest.hasPrefix(":") { rest.removeFirst() }   // правило `::`

            // Служебные цели (.PHONY, .SUFFIXES, ...). Комментарий над ними оставляем для следующей цели.
            if !names.isEmpty && names.allSatisfy(isSpecialOrSuffixRule) {
                if names.contains(".PHONY") {
                    let (deps, _) = splitInlineDoc(rest)
                    phony.formUnion(splitWords(deps))
                }
                currentTargets = []
                inRule = true      // у .DEFAULT и суффиксных правил бывает рецепт: пропускаем его
                continue
            }

            // Однострочный рецепт `target: deps ; command`, если `;` стоит раньше `#`.
            var inlineRecipe: String?
            let hashIndex = rest.firstIndex(of: "#")
            if let semi = rest.firstIndex(of: ";"), hashIndex.map({ semi < $0 }) ?? true {
                inlineRecipe = String(rest[rest.index(after: semi)...]).trimmingCharacters(in: .whitespaces)
                rest = String(rest[..<semi])
            }
            let (depsPart, inlineDoc) = splitInlineDoc(rest)
            let visible = names.filter(isUserTarget)

            // Переменная для конкретной цели (`debug: CFLAGS += -g`) цель не создаёт.
            if match(targetVariableRegex, depsPart) != nil {
                for name in visible { targetVariables[name, default: []].append(depsPart) }
                currentTargets = []
                inRule = false
                continue
            }

            // Статическое шаблонное правило `a.o b.o: %.o: %.c` — зависимости после второго двоеточия,
            // `%` в них заменяется основой имени цели: у a.o зависимость a.c.
            var prereqs = depsPart
            var targetPattern: String?
            if let second = topLevelColon(in: prereqs) {
                targetPattern = prereqs[..<second].trimmingCharacters(in: .whitespaces)
                prereqs = String(prereqs[prereqs.index(after: second)...])
            }
            // Зависимости только для порядка (`a: b | dir`) не показываем.
            if let bar = prereqs.firstIndex(of: "|") { prereqs = String(prereqs[..<bar]) }
            let deps = splitWords(prereqs)
            let doc = inlineDoc ?? docFromComments(pendingComments)

            for name in visible {
                let rule = ParsedMakefile.Rule(line: lineNumber, description: doc, section: currentSection)
                result.rules[normalizedTargetName(name), default: []].append(rule)
                if targets[name] == nil {
                    targets[name] = MakeTarget(name: name, line: lineNumber, section: currentSection)
                    order.append(name)
                }
                let stem = targetPattern.flatMap { patternStem($0, name) }
                for raw in deps {
                    let dep = stem.map { substituteStem(raw, $0) } ?? raw
                    if !(targets[name]?.dependencies.contains(dep) ?? true) { targets[name]?.dependencies.append(dep) }
                }
                if targets[name]?.description == nil { targets[name]?.description = doc }
                if let cmd = inlineRecipe, !cmd.isEmpty { targets[name]?.recipe.append(cmd) }
            }

            // Цель по умолчанию — первая цель первого обычного правила (шаблонные не считаются).
            // make не берёт целью по умолчанию шаблонные цели и цели с точкой в начале (без «/»).
            if !firstRuleSeen, let first = names.first, !first.contains("%"),
               !(first.hasPrefix(".") && !first.contains("/")) {
                firstRuleSeen = true
                if !result.defaultGoalIsExplicit, visible.first == first { result.defaultGoal = first }
            }

            currentTargets = visible
            inRule = true
            pendingComments = []
        }

        result.targets = order.compactMap { name in
            guard var t = targets[name] else { return nil }
            t.isPhony = phony.contains(name)
            t.targetVariables = targetVariables[name] ?? []
            return t
        }
        return result
    }

    // MARK: - Помощники

    public struct LogicalLine {
        public let line: Int
        public let text: String
        public let isRecipe: Bool
    }

    /// Склеивает строки с `\` в конце. Строки рецепта (начинаются с таба) не склеиваются:
    /// каждая физическая строка рецепта, включая продолжения, остаётся отдельной.
    public static func joinContinuations(_ text: String) -> [LogicalLine] {
        var out: [LogicalLine] = []
        var buffer = ""
        var start = 0
        var inRecipeContinuation = false
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")

        for (i, line) in lines.enumerated() {
            if inRecipeContinuation {
                // Продолжение команды, с любым отступом.
                out.append(LogicalLine(line: i + 1, text: "\t" + line, isRecipe: true))
                inRecipeContinuation = line.hasSuffix("\\")
                continue
            }
            if buffer.isEmpty {
                start = i + 1
                if line.hasPrefix("\t") {
                    out.append(LogicalLine(line: start, text: line, isRecipe: true))
                    inRecipeContinuation = line.hasSuffix("\\")
                    continue
                }
            }
            let piece = buffer.isEmpty ? line : String(line.drop(while: { $0 == " " || $0 == "\t" }))
            if line.hasSuffix("\\") {
                // Как в make: `\` с переводом строки и пробелы вокруг превращаются в один пробел.
                var head = Substring(piece.dropLast())
                while let last = head.last, last == " " || last == "\t" { head = head.dropLast() }
                buffer += String(head) + " "
            } else {
                out.append(LogicalLine(line: start, text: buffer + piece, isRecipe: false))
                buffer = ""
            }
        }
        if !buffer.isEmpty { out.append(LogicalLine(line: start, text: buffer, isRecipe: false)) }
        return out
    }

    private static func firstWord(_ s: String) -> String {
        s.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
    }

    /// +1 для ifeq/ifneq/ifdef/ifndef, −1 для endif, 0 для else.
    private static func conditionalDepthChange(_ word: String) -> Int {
        switch word {
        case "endif": return -1
        case "else": return 0
        default: return 1
        }
    }

    private static func isDefine(_ trimmed: String) -> Bool {
        var words = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })[...]
        while let w = words.first, w == "export" || w == "override" || w == "private" { words = words.dropFirst() }
        return words.first == "define"
    }

    /// Первое двоеточие вне `$(...)`/`${...}`, не являющееся частью `:=`/`::=`, и не в комментарии.
    public static func topLevelColon(in s: String) -> String.Index? {
        var depth = 0
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            switch c {
            case "(", "{": depth += 1
            case ")", "}": depth = max(0, depth - 1)
            case "#" where depth == 0: return nil
            // `=` раньше двоеточия — присваивание, в том числе с вычисляемым именем:
            // `$(PKG)_SITE = http://…`, `X += a:b`.
            case "=" where depth == 0: return nil
            case ":" where depth == 0:
                // `:=`, `::=`, `:::=` — присваивание; `::` без `=` — правило с двойным двоеточием.
                var next = s.index(after: i)
                var colons = 1
                while next < s.endIndex && s[next] == ":" && colons < 3 {
                    colons += 1
                    next = s.index(after: next)
                }
                if next < s.endIndex && s[next] == "=" { return nil }
                return i
            default: break
            }
            i = s.index(after: i)
        }
        return nil
    }

    /// Делит `deps ## описание` на две части. Обычный комментарий `# ...` отбрасывается.
    /// `\#` — не комментарий, а знак `#` (как в make).
    private static func splitInlineDoc(_ s: String) -> (String, String?) {
        guard let hash = firstUnescapedHash(s) else { return (unescapeHashes(s), nil) }
        let before = unescapeHashes(String(s[..<hash]))
        let next = s.index(after: hash)
        guard next < s.endIndex, s[next] == "#" else { return (before, nil) }
        let doc = String(s[s.index(after: next)...]).trimmingCharacters(in: .whitespaces)
        return (before, doc.isEmpty ? nil : doc)
    }

    private static func stripComment(_ s: String) -> String {
        splitInlineDoc(s).0
    }

    private static func firstUnescapedHash(_ s: String) -> String.Index? {
        var escaped = false
        for i in s.indices {
            let c = s[i]
            if c == "#" && !escaped { return i }
            escaped = c == "\\" && !escaped
        }
        return nil
    }

    private static func unescapeHashes(_ s: String) -> String {
        s.replacingOccurrences(of: "\\#", with: "#").trimmingCharacters(in: .whitespaces)
    }

    /// Основа имени цели по шаблону: для шаблона `%.o` и цели `a.o` — `a`. nil — цель не подходит.
    private static func patternStem(_ pattern: String, _ name: String) -> String? {
        guard let percent = pattern.firstIndex(of: "%") else { return nil }
        let prefix = pattern[..<percent], suffix = pattern[pattern.index(after: percent)...]
        guard name.count >= prefix.count + suffix.count, name.hasPrefix(prefix), name.hasSuffix(suffix) else { return nil }
        return String(name.dropFirst(prefix.count).dropLast(suffix.count))
    }

    /// Подставляет основу вместо первого `%` (остальные make не трогает).
    private static func substituteStem(_ prerequisite: String, _ stem: String) -> String {
        guard let percent = prerequisite.firstIndex(of: "%") else { return prerequisite }
        return prerequisite.replacingCharacters(in: percent...percent, with: stem)
    }

    private static func splitWords(_ s: String) -> [String] {
        s.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
    }

    /// Делит по пробелам вне скобок: `$(wildcard *.mk) other.mk` → 2 слова.
    private static func splitTopLevelWords(_ s: String) -> [String] {
        var words: [String] = []
        var current = ""
        var depth = 0
        for c in s {
            switch c {
            case "(", "{": depth += 1; current.append(c)
            case ")", "}": depth = max(0, depth - 1); current.append(c)
            case " " where depth == 0, "\t" where depth == 0:
                if !current.isEmpty { words.append(current); current = "" }
            default: current.append(c)
            }
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    /// Описание из блока комментариев. Если в блоке есть строки `##`, берём только их.
    private static func docFromComments(_ comments: [String]) -> String? {
        let doc = comments.filter { $0.hasPrefix("##") }
        let lines = (doc.isEmpty ? comments : doc).map(stripCommentMarks).filter { !$0.isEmpty }
        let text = lines.joined(separator: " ")
        return text.isEmpty ? nil : text
    }

    private static func stripCommentMarks(_ line: String) -> String {
        String(line.drop(while: { $0 == "#" })).trimmingCharacters(in: .whitespaces)
    }

    /// В базе make убирает `./` в начале имени цели.
    static func normalizedTargetName(_ name: String) -> String {
        var n = Substring(name)
        while n.hasPrefix("./") && n.count > 2 { n = n.dropFirst(2) }
        return String(n)
    }

    /// Скрываем служебные (`.PHONY`), суффиксные (`.c.o`), шаблонные (`%.o`), вычисляемые (`$(X)`)
    /// и мусорные имена. Обычные цели с точкой (`.venv`) показываем.
    public static func isUserTarget(_ name: String) -> Bool {
        !name.isEmpty && !isSpecialOrSuffixRule(name) && !name.hasPrefix("-") && name != "&"
            && !name.contains("%") && !name.contains("$") && !name.contains("(") && !name.contains(")")
            && !name.contains("=")      // `make a=b` — это переменная, а не цель
    }

    private static let specialTargets: Set<String> = [
        ".PHONY", ".SUFFIXES", ".DEFAULT", ".PRECIOUS", ".INTERMEDIATE", ".NOTINTERMEDIATE",
        ".SECONDARY", ".SECONDEXPANSION", ".DELETE_ON_ERROR", ".IGNORE", ".LOW_RESOLUTION_TIME",
        ".SILENT", ".EXPORT_ALL_VARIABLES", ".NOTPARALLEL", ".ONESHELL", ".POSIX", ".WAIT",
    ]

    /// Суффиксы из встроенного списка .SUFFIXES GNU make.
    private static let defaultSuffixes: Set<String> = [
        ".out", ".a", ".ln", ".o", ".c", ".cc", ".C", ".cpp", ".p", ".f", ".F", ".m", ".r", ".y",
        ".l", ".ym", ".yl", ".s", ".S", ".mod", ".sym", ".def", ".h", ".info", ".dvi", ".tex",
        ".texinfo", ".texi", ".txinfo", ".w", ".ch", ".web", ".sh", ".elc", ".el",
    ]

    /// Служебная цель make (`.PHONY`, `.SILENT`…) или суффиксное правило (`.c.o`, `.c`).
    public static func isSpecialOrSuffixRule(_ name: String) -> Bool {
        if specialTargets.contains(name) { return true }
        guard name.hasPrefix("."), !name.contains("/") else { return false }
        let rest = name.dropFirst()
        if !rest.isEmpty && rest.allSatisfy({ $0.isUppercase || $0 == "_" }) { return true }
        let parts = name.split(separator: ".").map { "." + $0 }
        return (1...2).contains(parts.count) && parts.allSatisfy { defaultSuffixes.contains($0) }
    }

    /// Группы первого совпадения (несовпавшая группа — пустая строка) или nil.
    static func match(_ regex: NSRegularExpression, _ s: String) -> [String]? {
        let ns = s as NSString
        guard let m = regex.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (0..<m.numberOfRanges).map { i in
            let r = m.range(at: i)
            return r.location == NSNotFound ? "" : ns.substring(with: r)
        }
    }

    private static let referenceRegex = try! NSRegularExpression(pattern: #"\$[({]([A-Za-z_][A-Za-z0-9_.\-]*)[)}]"#)

    /// Имена переменных, упомянутых в тексте как `$(NAME)` или `${NAME}`.
    public static func referencedVariables(in lines: [String]) -> [String] {
        var seen: [String] = []
        for line in lines {
            let ns = line as NSString
            for m in referenceRegex.matches(in: line, range: NSRange(location: 0, length: ns.length)) {
                let name = ns.substring(with: m.range(at: 1))
                if !seen.contains(name) { seen.append(name) }
            }
        }
        return seen
    }
}
