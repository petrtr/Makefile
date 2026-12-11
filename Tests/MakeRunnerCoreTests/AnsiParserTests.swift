import AppKit
import MakeRunnerCore
import XCTest

final class AnsiParserTests: XCTestCase {
    /// Применяет вывод так же, как окно вывода: текст, Backspace, очистка строки.
    private func render(_ chunks: String..., parser: AnsiParser = AnsiParser()) -> NSMutableAttributedString {
        let out = NSMutableAttributedString()
        for chunk in chunks {
            for segment in parser.feed(chunk).segments {
                switch segment {
                case let .text(text): out.append(text)
                case let .backspace(n): out.deleteLastCharacters(n)
                case .clearLine: out.clearCurrentLine()
                }
            }
        }
        return out
    }

    private func text(_ chunks: String...) -> String {
        let parser = AnsiParser()
        let out = NSMutableAttributedString()
        for chunk in chunks {
            for segment in parser.feed(chunk).segments {
                switch segment {
                case let .text(t): out.append(t)
                case let .backspace(n): out.deleteLastCharacters(n)
                case .clearLine: out.clearCurrentLine()
                }
            }
        }
        return out.string
    }

    private func color(_ s: NSAttributedString, at index: Int) -> NSColor? {
        s.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor
    }

    func testPlainTextAndColors() {
        let out = render("\u{1B}[31mred\u{1B}[0m ok\n")
        XCTAssertEqual(out.string, "red ok\n")
        XCTAssertEqual(color(out, at: 0), NSColor.systemRed)
        XCTAssertEqual(color(out, at: 4), NSColor.textColor)
    }

    /// A3: индикатор прогресса перерисовывает строку, а не склеивается.
    func testCarriageReturnRedrawsLine() {
        XCTAssertEqual(text("скачано 10%\rскачано 20%\rскачано 100%\nготово\n"), "скачано 100%\nготово\n")
        XCTAssertEqual(text("a\r\nb"), "a\nb")
        XCTAssertEqual(text("progress 1\r", "progress 2\r", "\u{1B}[Kdone\n"), "done\n")
    }

    /// A3: `tput sgr0` печатает `ESC ( B ESC [ m` — буквы B быть не должно.
    func testCharsetSequenceIsSkipped() {
        XCTAssertEqual(text("\u{1B}[1mbold\u{1B}(B\u{1B}[m plain"), "bold plain")
    }

    func testSequenceSplitBetweenChunks() {
        let out = render("\u{1B}[3", "1mX\u{1B}", "[0mY")
        XCTAssertEqual(out.string, "XY")
        XCTAssertEqual(color(out, at: 0), NSColor.systemRed)
        XCTAssertEqual(color(out, at: 1), NSColor.textColor)
    }

    func testOSCIsHiddenFromOutput() {
        XCTAssertEqual(render("done\n\u{1B}]7770;2\u{07}").string, "done\n")
    }

    /// R14: цвет подчёркивания (SGR 58) не сбрасывает остальное оформление.
    func testUnderlineColorDoesNotResetStyle() {
        let out = render("\u{1B}[31m\u{1B}[58;2;0;255;0mX\u{1B}[58;5;10mY\u{1B}[59mZ")
        XCTAssertEqual(out.string, "XYZ")
        for i in 0..<3 { XCTAssertEqual(color(out, at: i), NSColor.systemRed) }
    }

    /// R14: незакрытая ESC ] перед длинным не-ASCII текстом не теряет этот текст.
    func testUnterminatedOSCBeforeNonASCIIText() {
        // 3000 символов — меньше предела в символах, но больше в байтах UTF-8.
        let tail = String(repeating: "я", count: 3000)
        XCTAssertTrue(text("\u{1B}]0;title" + tail).hasSuffix("яяяяя"))
    }

    /// A13: незакрытая последовательность `ESC ]` не проглатывает весь дальнейший вывод.
    func testUnterminatedOSCDoesNotSwallowOutput() {
        let tail = String(repeating: "a", count: 5000)
        XCTAssertTrue(text("\u{1B}]0;title" + tail).hasSuffix("aaaaaaaaaa"))
    }

    func testOSCTitleIsHidden() {
        XCTAssertEqual(text("\u{1B}]0;window title\u{07}visible"), "visible")
        XCTAssertEqual(text("\u{1B}]8;;https://x.y\u{1B}\\link\u{1B}]8;;\u{1B}\\"), "link")
    }

    func testBackspace() {
        XCTAssertEqual(text("abc\u{08}\u{08}X"), "aX")
        XCTAssertEqual(text("Пя", "\u{08}р"), "Пр")
        XCTAssertEqual(text("ok 👍", "\u{08}!"), "ok !")
    }

    /// A14: непонятный параметр не сбрасывает оформление.
    func testUnknownSGRParameterKeepsStyle() {
        let out = render("\u{1B}[31m\u{1B}[4:3mX")
        XCTAssertEqual(color(out, at: 0), NSColor.systemRed)
        XCTAssertNotNil(out.attribute(.underlineStyle, at: 0, effectiveRange: nil))
    }

    func testPrivateModesIgnored() {
        XCTAssertEqual(text("\u{1B}[?25lhidden cursor\u{1B}[?25h"), "hidden cursor")
    }

    /// A16: табуляция через 8 символов.
    func testTabStopsAreEightCharacters() {
        let out = render("a\tb")
        let style = out.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertEqual(style?.defaultTabInterval ?? 0, AnsiParser.charWidth * 8, accuracy: 0.01)
    }

    func testTrueColorAnd256() {
        let out = render("\u{1B}[38;2;255;0;0mR\u{1B}[38;5;46mG")
        let r = color(out, at: 0)?.usingColorSpace(.sRGB)
        XCTAssertEqual(r?.redComponent ?? 0, 1, accuracy: 0.01)
        XCTAssertEqual(r?.greenComponent ?? 1, 0, accuracy: 0.01)
        let g = color(out, at: 1)?.usingColorSpace(.sRGB)
        XCTAssertEqual(g?.greenComponent ?? 0, 1, accuracy: 0.01)
    }
}
