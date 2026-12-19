import Foundation

/// Строка вывода с ошибкой или предупреждением: `main.c:3:5: error: …`, `make: *** [build] Error 1`,
/// `Makefile:7: warning: overriding recipe …`.
public struct Diagnostic: Equatable {
    public enum Severity: Equatable {
        case error
        case warning
    }

    /// Вся строка без перевода строки (UTF-16, как у NSString).
    public var range: NSRange
    public var severity: Severity

    public init(range: NSRange, severity: Severity) {
        self.range = range
        self.severity = severity
    }
}

/// Распознаёт строки с ошибками и предупреждениями: компиляторы (clang, gcc, swiftc, rustc, go),
/// сам make, исключения Python и Java, провалившиеся тесты.
public enum DiagnosticDetector {
    /// Длиннее этого строку проверяем только по началу: сообщение об ошибке всегда в начале.
    private static let maxCheckedLength = 2000

    private static let errorPatterns: [NSRegularExpression] = [
        // `error:`, `fatal error:`, `error[E0425]:`, `Error:` — в начале строки или после пробела, `:` или `]`.
        try! NSRegularExpression(pattern: #"(?:^|[\s:\]])(?:fatal )?error(?:\[[^\]\s]*\])?:"#,
                                 options: [.caseInsensitive]),
        // make: `make: *** …`, `make[2]: *** …`, `Makefile:7: *** missing separator.`
        try! NSRegularExpression(pattern: #":\s\*\*\*\s"#),
        // Исключения Python и Java в начале строки: `ValueError: …`, `java.lang.IllegalStateException: …`.
        try! NSRegularExpression(pattern: #"^(?:[\w.]+\.)?[A-Z]\w*(?:Error|Exception):"#),
        // Провалившиеся тесты: go test (`--- FAIL:`, `FAIL\tpkg`), pytest (`FAILED tests/…`), `npm ERR!`.
        try! NSRegularExpression(pattern: #"^(?:\s*--- FAIL:|FAIL\s|FAILED\s|npm ERR!)"#),
        // Журналы Maven и подобных: `[ERROR] …`, `[FATAL] …`.
        try! NSRegularExpression(pattern: #"^\[(?:ERROR|FATAL)\]"#),
    ]

    private static let warningPatterns: [NSRegularExpression] = [
        try! NSRegularExpression(pattern: #"(?:^|[\s:\]])warning(?:\[[^\]\s]*\])?:"#,
                                 options: [.caseInsensitive]),
        try! NSRegularExpression(pattern: #"^\[WARN(?:ING)?\]"#),
    ]

    /// Ошибка, предупреждение или nil для обычной строки.
    public static func severity(of line: String) -> Diagnostic.Severity? {
        let ns = line as NSString
        let range = NSRange(location: 0, length: min(ns.length, maxCheckedLength))
        func matches(_ patterns: [NSRegularExpression]) -> Bool {
            patterns.contains { $0.firstMatch(in: line, range: range) != nil }
        }
        if matches(errorPatterns) { return .error }
        if matches(warningPatterns) { return .warning }
        return nil
    }

    /// Ошибки и предупреждения в строках текста внутри `range` (range должен начинаться с начала строки).
    public static func diagnostics(in text: NSString, range: NSRange) -> [Diagnostic] {
        var result: [Diagnostic] = []
        text.enumerateSubstrings(in: range, options: [.byLines, .substringNotRequired]) { _, lineRange, _, _ in
            guard lineRange.length > 0 else { return }
            let checked = NSRange(location: lineRange.location, length: min(lineRange.length, maxCheckedLength))
            if let severity = severity(of: text.substring(with: checked)) {
                result.append(Diagnostic(range: lineRange, severity: severity))
            }
        }
        return result
    }
}

/// Ошибки и предупреждения в растущем выводе. Проверяются только законченные строки и только новые:
/// вывод длинный, и разбирать его целиком при каждом обновлении было бы дорого.
public struct DiagnosticIndex {
    public private(set) var items: [Diagnostic] = []
    /// До этого места (начало ещё не законченной строки) вывод уже проверен.
    public private(set) var scannedEnd = 0
    /// Выбранная ошибка для перехода (⌘'), индекс в `items`.
    public private(set) var current: Int?
    /// Чем шли в последний раз: только ошибками, только предупреждениями или всем подряд (nil).
    public private(set) var filter: Diagnostic.Severity?

    public init() {}

    public var errorCount: Int { items.lazy.filter { $0.severity == .error }.count }
    public var warningCount: Int { items.count - errorCount }

    public var currentItem: Diagnostic? { current.map { items[$0] } }

    public mutating func reset() {
        items = []
        scannedEnd = 0
        current = nil
        filter = nil
    }

    /// Из начала вывода убрали `n` символов (ограничение длины): сдвигаем позиции.
    public mutating func trimHead(_ n: Int) {
        guard n > 0 else { return }
        let dropped = items.prefix { $0.range.location < n }.count
        items.removeFirst(dropped)
        for i in items.indices { items[i].range.location -= n }
        scannedEnd = max(0, scannedEnd - n)
        if let c = current { current = c >= dropped ? c - dropped : nil }
    }

    /// Проверяет новые законченные строки. В конце потока учитывает и строку без завершающего перевода.
    @discardableResult
    public mutating func update(with text: NSString, endOfFile: Bool = false) -> Bool {
        var changed = false
        if scannedEnd > text.length {
            // Вывод стал короче проверенного (стёрли через перевод строки): проверяем заново.
            changed = !items.isEmpty
            reset()
        }
        guard text.length > scannedEnd else { return changed }
        var end = text.length
        if !endOfFile {
            let tail = NSRange(location: scannedEnd, length: text.length - scannedEnd)
            let lastNewline = text.range(of: "\n", options: .backwards, range: tail)
            guard lastNewline.location != NSNotFound else { return changed }
            end = NSMaxRange(lastNewline)
        }
        let found = DiagnosticIndex.trimmed(
            DiagnosticDetector.diagnostics(in: text, range: NSRange(location: scannedEnd, length: end - scannedEnd)), in: text)
        scannedEnd = end
        guard !found.isEmpty else { return changed }
        items += found
        return true
    }

    /// Без `\r` в конце строки (вывод терминала идёт с `\r\n`).
    private static func trimmed(_ items: [Diagnostic], in text: NSString) -> [Diagnostic] {
        items.map { d in
            var d = d
            while d.range.length > 0, text.character(at: NSMaxRange(d.range) - 1) == 0x0D { d.range.length -= 1 }
            return d
        }
    }

    /// Выбирает следующую (forward) или предыдущую строку, по кругу: только ошибки, только предупреждения
    /// или все подряд (`only` = nil). Возвращает false, если подходящих строк нет.
    @discardableResult
    public mutating func select(forward: Bool, only severity: Diagnostic.Severity? = nil) -> Bool {
        func matches(_ d: Diagnostic) -> Bool { severity == nil || d.severity == severity }
        guard items.contains(where: matches) else { return false }
        let n = items.count
        // Без выбранной строки первый шаг вперёд попадает на первую, назад — на последнюю.
        var i = current ?? (forward ? n - 1 : 0)
        repeat { i = forward ? (i + 1) % n : (i - 1 + n) % n } while !matches(items[i])
        current = i
        filter = severity
        return true
    }

    /// Номер выбранной строки среди тех, по которым шли (с 1), и их число: «2 из 5».
    public var position: (index: Int, total: Int)? {
        guard let current else { return nil }
        func matches(_ d: Diagnostic) -> Bool { filter == nil || d.severity == filter }
        return (items[...current].lazy.filter(matches).count, items.lazy.filter(matches).count)
    }
}
