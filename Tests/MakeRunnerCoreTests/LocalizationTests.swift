import XCTest
@testable import MakeRunnerCore

final class LocalizationTests: XCTestCase {
    func testFormatSubstitutesInOrder() {
        XCTAssertEqual(Localization.format("Запустить %@ (%@)", ["build", 3]), "Запустить build (3)")
    }

    func testFormatPositional() {
        XCTAssertEqual(Localization.format("%2$@ in %1$@", ["file", "line 4"]), "line 4 in file")
    }

    func testFormatLeavesOtherPercentsAlone() {
        XCTAssertEqual(Localization.format("100% %d %@", ["ok"]), "100% %d ok")
        XCTAssertEqual(Localization.format("50%", []), "50%")
        XCTAssertEqual(Localization.format("%@ и %@", ["один"]), "один и %@")
    }

    func testWithoutTranslationsKeyIsReturned() {
        XCTAssertEqual(L("Ошибка, код %@", 2), "Ошибка, код 2")
    }

    func testRussianPlural() {
        let forms = "цель|цели|целей"
        XCTAssertEqual(Plural.word(1, forms), "цель")
        XCTAssertEqual(Plural.word(21, forms), "цель")
        XCTAssertEqual(Plural.word(3, forms), "цели")
        XCTAssertEqual(Plural.word(5, forms), "целей")
        XCTAssertEqual(Plural.word(11, forms), "целей")
        XCTAssertEqual(Plural.word(14, forms), "целей")
        XCTAssertEqual(Plural.word(0, forms), "целей")
        XCTAssertEqual(Plural.count(2, forms), "2 цели")
    }

    func testEnglishPlural() {
        XCTAssertEqual(Plural.word(1, "target|targets"), "target")
        XCTAssertEqual(Plural.word(0, "target|targets"), "targets")
        XCTAssertEqual(Plural.count(21, "target|targets"), "21 targets")
    }

    // MARK: - Полнота перевода

    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func table(_ language: String) throws -> [String: String] {
        let url = root.appendingPathComponent("Resources/\(language).lproj/Localizable.strings")
        let data = try Data(contentsOf: url)
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        return try XCTUnwrap(plist as? [String: String], "\(url.path) не разбирается как .strings")
    }

    private func sourceLiterals() throws -> [SourceLiteral] {
        let sources = root.appendingPathComponent("Sources")
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" } ?? []
        XCTAssertFalse(files.isEmpty, "Не найдены исходники в \(sources.path)")
        return try files.flatMap { url -> [SourceLiteral] in
            let text = try String(contentsOf: url, encoding: .utf8)
            return SourceLiteralScanner.literals(in: text, file: url.lastPathComponent)
        }
    }

    /// Каждая русская строка в коде идёт через L("…") и есть в английском файле, и наоборот.
    func testEnglishTableCoversEverySourceString() throws {
        let english = try table("en")
        let russian = try sourceLiterals().filter(\.hasCyrillic)
        XCTAssertGreaterThan(russian.count, 100)
        var used = Set<String>()
        for literal in russian {
            let place = "\(literal.file): \"\(literal.key)\""
            XCTAssertFalse(literal.hasInterpolation, "Интерполяция в переводимой строке, нужен L(\"…%@…\", значение): \(place)")
            XCTAssertTrue(literal.wrappedInL, "Русская строка без L(…): \(place)")
            guard let value = english[literal.key] else {
                XCTFail("Нет перевода в en.lproj: \(place)")
                continue
            }
            used.insert(literal.key)
            XCTAssertEqual(placeholders(value), placeholders(literal.key), "Разное число %@: \(place) → \(value)")
            if literal.key.contains("|") {
                XCTAssertEqual(literal.key.split(separator: "|").count, 3, "Русских форм должно быть три: \(place)")
                XCTAssertEqual(value.split(separator: "|").count, 2, "Английских форм должно быть две: \(place)")
            }
        }
        let unused = Set(english.keys).subtracting(used)
        XCTAssertTrue(unused.isEmpty, "Лишние ключи в en.lproj: \(unused.sorted())")
    }

    func testRussianLocalizationExists() throws {
        XCTAssertNoThrow(try table("ru"))
    }

    private func placeholders(_ s: String) -> Int {
        s.components(separatedBy: "%@").count - 1
            + (1...9).reduce(0) { $0 + s.components(separatedBy: "%\($1)$@").count - 1 }
    }
}

struct SourceLiteral {
    var file: String
    var key: String
    var hasInterpolation: Bool
    var wrappedInL: Bool
    var hasCyrillic: Bool
}

/// Находит обычные строковые литералы Swift, пропуская комментарии, «сырые» и многострочные строки.
/// Литералы внутри \( … ) тоже проверяются.
enum SourceLiteralScanner {
    static func literals(in text: String, file: String) -> [SourceLiteral] {
        let s = Array(text)
        var result: [SourceLiteral] = []
        var i = 0
        func starts(_ p: String, at j: Int) -> Bool {
            let p = Array(p)
            return j + p.count <= s.count && Array(s[j..<j + p.count]) == p
        }
        func skip(past end: String, from j: Int) -> Int {
            var k = j
            while k < s.count && !starts(end, at: k) { k += 1 }
            return min(k + end.count, s.count)
        }
        while i < s.count {
            if starts("//", at: i) { i = skip(past: "\n", from: i); continue }
            if starts("/*", at: i) { i = skip(past: "*/", from: i + 2); continue }
            if starts("\"\"\"", at: i) { i = skip(past: "\"\"\"", from: i + 3); continue }
            if starts("#\"", at: i) { i = skip(past: "\"#", from: i + 2); continue }
            if s[i] == "\"" {
                let wrapped = i >= 2 && s[i - 2] == "L" && s[i - 1] == "("
                var parts: [(interp: Bool, text: String)] = []
                i = scanString(s, from: i, parts: &parts)
                let raw = parts.map { $0.interp ? "%@" : $0.text }.joined()
                let key = decode(raw)
                let cyrillic = parts.contains { !$0.interp && $0.text.unicodeScalars.contains { (0x400...0x4FF).contains($0.value) } }
                result.append(SourceLiteral(file: file, key: key, hasInterpolation: parts.contains { $0.interp },
                                            wrappedInL: wrapped, hasCyrillic: cyrillic))
                for part in parts where part.interp {
                    result += literals(in: part.text, file: file)
                }
                continue
            }
            i += 1
        }
        return result
    }

    /// s[start] — открывающая кавычка. Возвращает индекс после закрывающей.
    private static func scanString(_ s: [Character], from start: Int, parts: inout [(interp: Bool, text: String)]) -> Int {
        var i = start + 1
        var buf = ""
        while i < s.count {
            let c = s[i]
            if c == "\\", i + 1 < s.count {
                if s[i + 1] == "(" {
                    if !buf.isEmpty { parts.append((false, buf)); buf = "" }
                    var j = i + 2, depth = 1
                    let exprStart = j
                    while j < s.count && depth > 0 {
                        if s[j] == "\"" {
                            var nested: [(interp: Bool, text: String)] = []
                            j = scanString(s, from: j, parts: &nested)
                            continue
                        }
                        if s[j] == "(" { depth += 1 } else if s[j] == ")" { depth -= 1 }
                        j += 1
                    }
                    parts.append((true, String(s[exprStart..<max(exprStart, j - 1)])))
                    i = j
                    continue
                }
                buf.append(c); buf.append(s[i + 1]); i += 2
                continue
            }
            if c == "\"" || c == "\n" {
                if !buf.isEmpty { parts.append((false, buf)) }
                return i + 1
            }
            buf.append(c); i += 1
        }
        if !buf.isEmpty { parts.append((false, buf)) }
        return i
    }

    /// Те же escape-последовательности, что понимает .strings: \n, \t, \", \\.
    private static func decode(_ raw: String) -> String {
        var out = ""
        var it = raw.makeIterator()
        while let c = it.next() {
            guard c == "\\", let n = it.next() else { out.append(c); continue }
            switch n {
            case "n": out.append("\n")
            case "t": out.append("\t")
            default: out.append(n)
            }
        }
        return out
    }
}
