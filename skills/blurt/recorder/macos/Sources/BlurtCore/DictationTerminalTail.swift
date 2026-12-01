// Terminal screen-tail extraction (docs/design/dictation.md §Field context):
// Ghostty reports AXSelectedTextRange = (0, 0) with no selection (so cursor slicing read the top of the scrollback,
// "Last login…"), a viewport-relative location when text is selected, and an AXVisibleCharacterRange measured in Swift
// Characters rather than UTF-16 (truncating tails containing emoji). Stage 4a records the cleaned screen tail without
// sending it to ASR or polish.
import Foundation

public enum DictationTerminalTail {
    /// True for a terminal when `AXSelectedTextRange` is not a usable cursor offset in `AXValue`: `(0, 0)` (Ghostty
    /// with no selection) or `selection.length > 0` (Ghostty viewport-relative selection offset). Terminal.app's real
    /// cursor (`location > 0 && length == 0`) stays on normal before/after slicing.
    public static func usesTail(isTerminal: Bool, selection: NSRange) -> Bool {
        guard isTerminal else { return false }
        return (selection.location == 0 && selection.length == 0) || selection.length > 0
    }

    /// Last `raw` UTF-16 code units (aligned to composed character sequence boundaries; never reads
    /// `AXVisibleCharacterRange`), sanitized via `DictationContextSanitizer.clean`, then the last `chars` Characters.
    public static func tail(_ text: String, raw: Int = 6000, chars: Int = 500) -> String {
        guard !text.isEmpty, raw > 0, chars > 0 else { return "" }
        let ns = text as NSString
        let len = ns.length
        let slice: String
        if len <= raw {
            slice = text
        } else {
            let start = ns.rangeOfComposedCharacterSequence(at: len - raw).location
            slice = ns.substring(from: start)
        }
        let cleaned = DictationContextSanitizer.clean(slice)
        guard !cleaned.isEmpty else { return "" }
        return cleaned.count <= chars ? cleaned : String(cleaned.suffix(chars))
    }

    private static let latinWord = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9])[A-Za-z][A-Za-z0-9_.+-]{2,}"#)

    /// Latin tokens of length >= 3 (`[A-Za-z][A-Za-z0-9_.+-]{2,}`) from cleaned terminal text:
    /// discards tokens of length >= 20 containing both ASCII letters and ASCII digits (likely hashes/tokens),
    /// deduplicates in last-occurrence order (newest at end), and joins with spaces keeping total length <= `limit`.
    public static func words(_ cleaned: String, limit: Int = 300) -> String {
        guard !cleaned.isEmpty, limit > 0 else { return "" }
        let ns = cleaned as NSString
        let matches = latinWord.matches(in: cleaned, range: NSRange(location: 0, length: ns.length))
        var seen = Set<String>()
        var keptReversed: [String] = []
        var total = 0
        for m in matches.reversed() {
            let w = ns.substring(with: m.range)
            if w.count >= 20, hasASCIILetterAndDigit(w) { continue }
            if !seen.insert(w).inserted { continue }
            let added = keptReversed.isEmpty ? w.count : w.count + 1
            if total + added > limit {
                if keptReversed.isEmpty { continue }
                break
            }
            keptReversed.append(w)
            total += added
        }
        return keptReversed.reversed().joined(separator: " ")
    }

    private static func hasASCIILetterAndDigit(_ s: String) -> Bool {
        var letter = false
        var digit = false
        for b in s.utf8 {
            if (b >= 65 && b <= 90) || (b >= 97 && b <= 122) { letter = true }
            else if b >= 48 && b <= 57 { digit = true }
            if letter && digit { return true }
        }
        return false
    }
}
