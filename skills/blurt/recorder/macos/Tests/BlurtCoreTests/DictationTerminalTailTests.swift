// BlurtCore/DictationTerminalTail.swift: terminal screen-tail extraction (Stage 4a, record-only).
import Foundation
import XCTest
@testable import BlurtCore

final class DictationTerminalTailTests: XCTestCase {
    func testUsesTailForTerminalZeroZeroAndSelectionOnly() {
        // Ghostty with no selection reports (0, 0) -> use tail
        XCTAssertTrue(DictationTerminalTail.usesTail(isTerminal: true, selection: NSRange(location: 0, length: 0)))
        // Ghostty with selection reports viewport-relative offset (length > 0) -> use tail
        XCTAssertTrue(DictationTerminalTail.usesTail(isTerminal: true, selection: NSRange(location: 42, length: 8)))
        XCTAssertTrue(DictationTerminalTail.usesTail(isTerminal: true, selection: NSRange(location: 0, length: 5)))
        // Terminal.app exposes real cursor offset (location > 0, length == 0) -> keep cursor slicing
        XCTAssertFalse(DictationTerminalTail.usesTail(isTerminal: true, selection: NSRange(location: 120, length: 0)))
        // Non-terminal apps never use terminal tail
        XCTAssertFalse(DictationTerminalTail.usesTail(isTerminal: false, selection: NSRange(location: 0, length: 0)))
        XCTAssertFalse(DictationTerminalTail.usesTail(isTerminal: false, selection: NSRange(location: 10, length: 5)))
        XCTAssertFalse(DictationTerminalTail.usesTail(isTerminal: false, selection: NSRange(location: 120, length: 0)))
        // Bundle classification matches Ghostty / Terminal.app / Notes
        XCTAssertTrue(DictationAppCategory.isTerminal(bundle: "com.mitchellh.ghostty"))
        XCTAssertTrue(DictationAppCategory.isTerminal(bundle: "com.apple.Terminal"))
        XCTAssertFalse(DictationAppCategory.isTerminal(bundle: "com.apple.Notes"))
    }

    func testTailTakesBottomDropsTopScrollbackAndHandlesBlankLinesAndChrome() {
        let top = "Last login: Mon Dec 1 09:00:00 on ttys001\n" + String(repeating: "old scrollback line\n", count: 400)
        let chrome = "╭────────────────────╮\n│ \u{001B}[32m⠋ running\u{001B}[0m Squirrel.app ██ │\n╰────────────────────╯"
        let trailingBlanks = String(repeating: "\n   \t  \n", count: 80)
        let out = DictationTerminalTail.tail(top + chrome + "\nfinal prompt ready" + trailingBlanks)
        XCTAssertFalse(out.contains("Last login"))
        XCTAssertTrue(out.contains("Squirrel.app"))
        XCTAssertTrue(out.contains("final prompt ready"))
        XCTAssertFalse(out.contains("╭"))
        XCTAssertFalse(out.contains("⠋"))
        XCTAssertFalse(out.contains("██"))
        XCTAssertFalse(out.contains("\u{001B}"))
        XCTAssertLessThanOrEqual(out.count, 500)
        // Pure TUI chrome / blank lines clean to empty
        XCTAssertEqual(DictationTerminalTail.tail("──────────────\n   \n⠋⠙⠹\n███"), "")
    }

    func testTailAlignsUTF16ComposedEmojiBoundaries() {
        // Surrogate pair (2 UTF-16 units) and ZWJ family emoji (11 UTF-16 units) straddling len - raw
        let prefix = "Last login top " + String(repeating: "a", count: 20)
        let surrogate = "🚀"       // 2 UTF-16 code units
        let zwj = "👨‍👩‍👧‍👦"        // 11 UTF-16 code units
        let body = "middle " + zwj + " end_marker"
        let text = prefix + surrogate + body
        let ns = text as NSString
        // Pick raw so len - raw lands inside the surrogate pair and inside the ZWJ sequence
        let surLoc = ns.range(of: surrogate).location
        let zwjLoc = ns.range(of: zwj).location
        let rawInsideSurrogate = ns.length - (surLoc + 1)
        let rawInsideZWJ = ns.length - (zwjLoc + 4)
        let out1 = DictationTerminalTail.tail(text, raw: rawInsideSurrogate, chars: 500)
        let out2 = DictationTerminalTail.tail(text, raw: rawInsideZWJ, chars: 500)
        XCTAssertTrue(out1.contains("🚀") && out1.contains("end_marker"))
        // DictationContextSanitizer strips U+200D (ZWJ), so the aligned composed sequence keeps its leading member "👨"
        // (unaligned slicing at zwjLoc + 4 would drop "👨" and split a UTF-16 surrogate pair).
        XCTAssertTrue(out2.contains("👨") && out2.contains("👦") && out2.contains("end_marker"))
        XCTAssertFalse(out1.contains("\u{FFFD}"))
        XCTAssertFalse(out2.contains("\u{FFFD}"))
        // Respects chars cap at tail
        let longBody = String(repeating: "xyz ", count: 200) + "TAIL_END"
        let capped = DictationTerminalTail.tail(longBody, raw: 6000, chars: 40)
        XCTAssertLessThanOrEqual(capped.count, 40)
        XCTAssertTrue(capped.hasSuffix("TAIL_END"))
    }

    func testWordsExtractsDedupsNewestLastFiltersTokensAndRespectsLimit() {
        let sample = [
            "cd ls a to 12345",
            "alpha beta gamma alpha",
            "Squirrel.app C++ foo_bar dictation-quality",
            "sk-1234567890abcdef1234567890",           // >= 20 chars with letters + digits -> dropped
            "a1b2c3d4e5f6a7b8c9d0e1f2",                // >= 20 chars hex starting with letter -> dropped
            "01234567890123456789abcdef",              // hex starting with digits -> dropped
            "DictationContextSanitizer",               // >= 20 chars letters only (no digits) -> kept
            "中文前缀widget中文后缀",
        ].joined(separator: " ")
        let out = DictationTerminalTail.words(sample, limit: 300)
        XCTAssertEqual(out, "beta gamma alpha Squirrel.app C++ foo_bar dictation-quality DictationContextSanitizer widget")
        // Limit keeps newest words from the end and never exceeds limit
        let limited = DictationTerminalTail.words("first second third fourth fifth", limit: 18)
        XCTAssertLessThanOrEqual(limited.count, 18)
        XCTAssertEqual(limited, "third fourth fifth")
        let tighter = DictationTerminalTail.words("first second third fourth fifth", limit: 12)
        XCTAssertLessThanOrEqual(tighter.count, 12)
        XCTAssertEqual(tighter, "fourth fifth")
    }
}
