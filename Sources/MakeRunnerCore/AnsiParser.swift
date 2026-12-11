import AppKit

/// Превращает вывод терминала с ANSI-кодами в куски текста с атрибутами.
///
/// Понимает цвета (16, 256, truecolor), жирный, курсив, подчёркивание, зачёркивание, инверсию,
/// Backspace и возврат каретки (`\r`, `ESC[K`, `ESC[G`): индикаторы прогресса перерисовывают
/// свою строку, а не склеиваются в одну. Прочие управляющие последовательности отбрасываются.
/// Состояние хранится между кусками вывода, поэтому разрезанные последовательности не ломаются.
/// Используется из одного потока за раз.
public final class AnsiParser {
    /// Что сделать с уже показанным выводом.
    public enum Segment {
        case text(NSAttributedString)
        /// Стереть столько символов с конца (Backspace терминала).
        case backspace(Int)
        /// Стереть текущую (последнюю) строку: курсор вернулся в её начало.
        case clearLine
    }

    public struct Output {
        public var segments: [Segment] = []
    }

    private var foreground: NSColor?
    private var background: NSColor?
    private var bold = false
    private var dim = false
    private var italic = false
    private var underline = false
    private var strike = false
    private var inverse = false
    /// Был `\r` без `\n`: следующий видимый текст перезапишет строку.
    private var pendingCR = false
    private var pending = ""

    public static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    public static let boldFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .bold)
    public static let italicFont = NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(.italic), size: 12) ?? font
    public static let charWidth = max(1, ("M" as NSString).size(withAttributes: [.font: font]).width)

    public init() {}

    /// Табуляция через 8 символов, как в терминале.
    public static let paragraphStyle: NSParagraphStyle = {
        let ps = NSMutableParagraphStyle()
        ps.tabStops = []
        ps.defaultTabInterval = charWidth * 8
        return ps
    }()

    private static let basic: [NSColor] = [
        .systemGray, .systemRed, .systemGreen, .systemOrange,
        .systemBlue, .systemPurple, .systemTeal, .secondaryLabelColor,
    ]
    private static let bright: [NSColor] = [
        .secondaryLabelColor, .systemRed, .systemGreen, .systemYellow,
        .systemBlue, .systemPink, .systemCyan, .labelColor,
    ]

    /// Незавершённая последовательность длиннее этого считается мусором.
    private static let maxPending = 4096

    public func feed(_ text: String) -> Output {
        var result = Output()
        let s = pending + text
        pending = ""
        var buffer = ""

        func flush() {
            guard !buffer.isEmpty else { return }
            result.segments.append(.text(NSAttributedString(string: buffer, attributes: attributes())))
            buffer = ""
        }

        func clearLine() {
            flush()
            result.segments.append(.clearLine)
        }

        func backspace() {
            if !buffer.isEmpty {
                buffer.removeLast()
            } else if case let .backspace(n)? = result.segments.last {
                result.segments[result.segments.count - 1] = .backspace(n + 1)
            } else {
                result.segments.append(.backspace(1))
            }
        }

        func keepPending(from index: String.Index) {
            let rest = String(s[index...])
            // Слишком длинный «хвост» — это не последовательность, а мусор: не копим его.
            if rest.utf8.count <= Self.maxPending { pending = rest }
        }

        var i = s.startIndex
        loop: while i < s.endIndex {
            let c = s[i]
            if c == "\u{1B}" {
                let n = s.index(after: i)
                guard n < s.endIndex else { keepPending(from: i); break loop }
                switch s[n] {
                case "[":
                    // CSI: параметры 0x30–0x3F, промежуточные 0x20–0x2F, завершающий 0x40–0x7E.
                    var j = s.index(after: n)
                    var final: String.Index?
                    while j < s.endIndex {
                        if let a = s[j].asciiValue, (0x40...0x7E).contains(a) { final = j; break }
                        j = s.index(after: j)
                    }
                    guard let f = final else { keepPending(from: i); break loop }
                    let params = String(s[s.index(after: n)..<f])
                    let isPrivate = params.first.map { "<=>?".contains($0) } ?? false
                    switch s[f] {
                    case "m" where !isPrivate:
                        flush()
                        applySGR(params)
                    case "K" where params == "2":
                        clearLine()
                        pendingCR = false
                    case "G" where params.isEmpty || params == "1":
                        pendingCR = true
                    default:
                        break
                    }
                    i = s.index(after: f)
                    continue loop
                case "]":
                    // OSC: до BEL или ESC \ — что встретится раньше.
                    let bodyStart = s.index(after: n)
                    let bel = s[bodyStart...].firstIndex(of: "\u{07}")
                    let st = s[bodyStart...].range(of: "\u{1B}\\")
                    let end: (body: String.Index, next: String.Index)?
                    switch (bel, st) {
                    case let (b?, t?): end = b < t.lowerBound ? (b, s.index(after: b)) : (t.lowerBound, t.upperBound)
                    case let (b?, nil): end = (b, s.index(after: b))
                    case let (nil, t?): end = (t.lowerBound, t.upperBound)
                    default: end = nil
                    }
                    guard let end else {
                        // Длину меряем в тех же единицах, что и keepPending (байты UTF-8): иначе хвост
                        // из не-ASCII текста не сохранился бы и не был бы показан.
                        if s[i...].utf8.count > Self.maxPending {
                            i = bodyStart          // не дождались конца: пропускаем только ESC ]
                            continue loop
                        }
                        keepPending(from: i)
                        break loop
                    }
                    // Заголовок окна, OSC 8, OSC 52 и прочее не показываем.
                    i = end.next
                    continue loop
                default:
                    // ESC + промежуточные 0x20–0x2F + один завершающий символ (ESC ( B, ESC =, ESC 7…).
                    var j = n
                    while j < s.endIndex, let a = s[j].asciiValue, (0x20...0x2F).contains(a) {
                        j = s.index(after: j)
                    }
                    guard j < s.endIndex else { keepPending(from: i); break loop }
                    i = s.index(after: j)
                    continue loop
                }
            } else if c == "\r\n" || c == "\n" {
                buffer.append("\n")
                pendingCR = false
            } else if c == "\r" {
                pendingCR = true
            } else if c == "\u{07}" {
                // звонок пропускаем
            } else if c == "\u{08}" {
                backspace()
            } else {
                if pendingCR {
                    clearLine()
                    pendingCR = false
                }
                buffer.append(c)
            }
            i = s.index(after: i)
        }
        flush()
        return result
    }

    // MARK: - Оформление

    private func attributes() -> [NSAttributedString.Key: Any] {
        var fg: NSColor = foreground ?? .textColor
        var bg: NSColor? = background
        if inverse {
            bg = foreground ?? .textColor
            fg = background ?? .textBackgroundColor
        }
        var a: [NSAttributedString.Key: Any] = [
            .font: bold ? Self.boldFont : (italic ? Self.italicFont : Self.font),
            .foregroundColor: dim ? Self.withAlpha(fg, 0.6) : fg,
            .paragraphStyle: Self.paragraphStyle,
        ]
        if let bg { a[.backgroundColor] = inverse ? bg : Self.withAlpha(bg, 0.35) }
        if underline { a[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if strike { a[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        return a
    }

    /// Прозрачность для системного цвета так, чтобы он продолжал следовать светлой/тёмной теме.
    private static func withAlpha(_ color: NSColor, _ alpha: CGFloat) -> NSColor {
        NSColor(name: nil) { appearance in
            var resolved = color
            appearance.performAsCurrentDrawingAppearance {
                resolved = color.usingColorSpace(.sRGB) ?? color
            }
            return resolved.withAlphaComponent(alpha)
        }
    }

    private func reset() {
        foreground = nil; background = nil
        bold = false; dim = false; italic = false; underline = false; strike = false; inverse = false
    }

    private func applySGR(_ params: String) {
        let parts = params.isEmpty ? [""] : params.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        var k = 0
        while k < parts.count {
            let part = parts[k]
            k += 1

            // Форма с двоеточиями: 38:5:n, 38:2::r:g:b, 4:3.
            if part.contains(":") {
                let sub = part.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) }
                guard let head = sub.first ?? nil else { continue }
                if head == 58 { continue }   // цвет подчёркивания: не поддерживаем, но и не сбрасываем
                if head == 38 || head == 48 {
                    var color: NSColor?
                    if sub.count >= 3, sub[1] == 5, let n = sub[2] {
                        color = Self.color256(n)
                    } else if sub.count >= 5, sub[1] == 2 {
                        let rgb = sub.suffix(3).map { $0 ?? 0 }
                        color = Self.rgb(rgb[rgb.startIndex], rgb[rgb.startIndex + 1], rgb[rgb.startIndex + 2])
                    }
                    if head == 38 { foreground = color } else { background = color }
                } else if head == 4 {
                    underline = (sub.count > 1 ? (sub[1] ?? 1) : 1) != 0
                }
                continue
            }

            let code: Int
            if part.isEmpty {
                code = 0
            } else if let value = Int(part) {
                code = value
            } else {
                continue            // непонятный параметр пропускаем, а не сбрасываем всё
            }

            switch code {
            case 0: reset()
            case 1: bold = true
            case 2: dim = true
            case 3: italic = true
            case 4: underline = true
            case 7: inverse = true
            case 9: strike = true
            case 22: bold = false; dim = false
            case 23: italic = false
            case 24: underline = false
            case 27: inverse = false
            case 29: strike = false
            case 30...37: foreground = Self.basic[code - 30]
            case 39: foreground = nil
            case 40...47: background = Self.basic[code - 40]
            case 49: background = nil
            case 90...97: foreground = Self.bright[code - 90]
            case 100...107: background = Self.bright[code - 100]
            case 58:
                // Цвет подчёркивания: параметры пропускаем, как у 38 и 48, иначе они читались бы как коды.
                if k + 1 < parts.count, parts[k] == "5" {
                    k += 2
                } else if k + 3 < parts.count, parts[k] == "2" {
                    k += 4
                }
            case 38, 48:
                var color: NSColor?
                if k + 1 < parts.count, parts[k] == "5", let n = Int(parts[k + 1]) {
                    color = Self.color256(n)
                    k += 2
                } else if k + 3 < parts.count, parts[k] == "2",
                          let r = Int(parts[k + 1]), let g = Int(parts[k + 2]), let b = Int(parts[k + 3]) {
                    color = Self.rgb(r, g, b)
                    k += 4
                }
                if code == 38 { foreground = color } else { background = color }
            default:
                break
            }
        }
    }

    private static func rgb(_ r: Int, _ g: Int, _ b: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(min(max(r, 0), 255)) / 255, green: CGFloat(min(max(g, 0), 255)) / 255,
                blue: CGFloat(min(max(b, 0), 255)) / 255, alpha: 1)
    }

    private static func color256(_ n: Int) -> NSColor {
        switch n {
        case 0..<8: return basic[n]
        case 8..<16: return bright[n - 8]
        case 16..<232:
            let v = n - 16
            let levels = [0, 95, 135, 175, 215, 255]
            return rgb(levels[v / 36], levels[(v / 6) % 6], levels[v % 6])
        default:
            let g = 8 + (min(max(n, 232), 255) - 232) * 10
            return rgb(g, g, g)
        }
    }
}

public extension NSMutableAttributedString {
    /// Удаляет последние `count` видимых символов (с учётом составных символов и эмодзи).
    func deleteLastCharacters(_ count: Int) {
        let ns = string as NSString
        var remaining = count
        var end = length
        while remaining > 0 && end > 0 {
            let r = ns.rangeOfComposedCharacterSequence(at: end - 1)
            end = r.location
            remaining -= 1
        }
        if end < length { deleteCharacters(in: NSRange(location: end, length: length - end)) }
    }

    /// Удаляет текст после последнего перевода строки (перерисовка строки через `\r`).
    func clearCurrentLine() {
        let ns = string as NSString
        let nl = ns.range(of: "\n", options: .backwards)
        let start = nl.location == NSNotFound ? 0 : nl.location + 1
        if start < length { deleteCharacters(in: NSRange(location: start, length: length - start)) }
    }
}
