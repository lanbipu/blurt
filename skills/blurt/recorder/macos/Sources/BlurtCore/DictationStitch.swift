// Putting a streamed dictation back together (docs/design/dictation.md §Streaming): the pieces DictationSegmenter cut
// were transcribed (and polished) one by one; this joins their texts without doubling or losing words at the seams.
//
//  • join: Chinese / Japanese runs are joined as they are; a space only between two Latin words or numbers (and after
//    Latin punctuation before a letter), the way the speech model writes one whole utterance.
//  • a hard cut (no pause; the pieces overlap by ~0.8 s of audio): the words both pieces heard are dropped from the
//    second — the longest run of ≥ 2 units at the end of the first that the second starts with (allowing 1
//    half-heard unit in front of it, a word cut in half, when ≥ 3 units match). Units as polish.py's guard counts them: each CJK character,
//    each Latin word, each digit; case, spaces and punctuation ignored.
//  • a seam is a pause, not a sentence end: each piece was transcribed (and polished) as if it were a whole utterance,
//    so it ended in 。 and the next began with a capital — a full stop at every breath. `seam` takes the piece's
//    trailing punctuation off after a breath and keeps the speech model's own mark after a long pause (`longPause`,
//    1.2 s) — for the transcript as said (polish off, a fall-back, the speech model's prior). With polish on no pause
//    leaves a mark: a window's input is the carried clause + the piece with nothing between them (`windowInput`).
//    Mechanical only (docs/design/dictation.md §Rules vs model): no stop words, no list of ordinary words, no
//    correction markers — whether a sentence is complete, a capital belongs to a name, or a piece corrects the one
//    before is the polish model's call, made over a window that spans the seam (`commitSplit` keeps the last,
//    unfinished clause of a window to be polished again with the next piece).
// Pure: DictationStitchTests.
import Foundation

public enum DictationStitch {
    /// One unit: what it is (lower case) and where it is in the text.
    public struct Unit: Equatable {
        public let value: String
        public let range: Range<String.Index>
    }

    static func isCJK(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x3040...0x30FF, 0xAC00...0xD7AF: return true
        default: return false
        }
    }

    static func isWordChar(_ c: Character) -> Bool {
        guard let s = c.unicodeScalars.first else { return false }
        return !isCJK(s) && (c.isLetter || c.isNumber) && !c.isWhitespace
    }

    /// Each CJK character, each Latin word, each digit — with its range.
    /// Too short for polish to tidy ("OK", 「好的」): polish.py answers "short" without its model (`len(units) <= 2`),
    /// so the app doesn't ask — a one-word reply after the polish server's idle exit waited ~2 s for a model load it
    /// didn't use (v0.9 dogfood).
    public static let polishMinUnits = 3
    public static func nothingToPolish(_ text: String) -> Bool { units(text).count < polishMinUnits }

    /// A whole take of three or four Chinese characters (「全部修复」) is typed as heard too: with a service polishing, that
    /// was 0.44 s of the 0.64 s such a take waited, for one changed word in 30 takes (user report 2026-12-27). What polish does
    /// change in a take this short is asked for as before: a Latin word (克劳德 Code), a number (一二三 → 123; 一 alone is
    /// mostly 一下 / 一遍), a hesitation, a stutter (我我要去, 这个这个), a mark inside it, and what may be one of the user's
    /// Words misheard: listed as such (`misheard`), or sounding like one (`words`: 诺娃星云 for 诺瓦星云, 克劳德 for Claude).
    public static let plainMaxUnits = 4
    private static let numberCharacters = Set("〇零二三四五六七八九十百千万亿幺半钟")
    private static let hesitations = Set("嗯呃啊哦噢唔诶欸额")       // polish.py _PAUSES
    public static func plainShort(_ text: String, misheard: [String] = [], words: [String] = []) -> Bool {
        var t = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        while let c = t.last, "。．.！!？?，,、…".contains(c) { t.removeLast() }
        guard (polishMinUnits...plainMaxUnits).contains(t.count) else { return false }
        for c in t {
            guard let s = c.unicodeScalars.first, (0x4E00...0x9FFF).contains(s.value) || c == "〇" else { return false }
            if numberCharacters.contains(c) || hesitations.contains(c) { return false }
        }
        let cs = Array(t)
        if zip(cs, cs.dropFirst()).contains(where: ==) || (cs.count == 4 && cs[0] == cs[2] && cs[1] == cs[3]) { return false }
        if misheard.contains(where: { !$0.isEmpty && t.contains($0) }) { return false }
        return !words.contains { soundsLike($0, in: cs) }
    }

    /// Whether some of `cs` (two characters or more) sounds like `word` without being it. A Chinese word: the same syllables. A
    /// Latin one of four letters or more: as a fix would be told (DictationLearn.similarity), or the same consonants with x as s
    /// (迪普西克 for DeepSeek). Loose (没读 for mode): one match too many only means the usual polish.
    private static func soundsLike(_ word: String, in cs: [Character]) -> Bool {
        guard !String(cs).contains(word) else { return false }
        let chinese = word.unicodeScalars.allSatisfy(isCJK)
        guard chinese ? (2...cs.count).contains(word.count) : word.count >= 4 && !word.unicodeScalars.contains(where: isCJK) else { return false }
        let consonants = { (s: String) in
            DictationLearn.skeleton(s.replacingOccurrences(of: "c", with: "k").replacingOccurrences(of: "x", with: "s"))
        }
        let want = chinese ? DictationLearn.pinyin(word) : consonants(DictationLearn.key(word))
        for n in chinese ? word.count...word.count : 2...cs.count {
            for i in 0...(cs.count - n) {
                let span = String(cs[i..<(i + n)])
                let said = DictationLearn.pinyin(span)
                if chinese ? said == want : DictationLearn.similarity(span, word) != nil || (want.count >= 3 && consonants(said) == want) { return true }
            }
        }
        return false
    }

    /// Language-balanced content length: each CJK character counts as 1, each non-CJK unit (Latin word or digit) as 2.
    public static func contentUnits(_ text: String) -> Int {
        let us = units(text)
        let cjk = us.filter { $0.value.unicodeScalars.first.map(isCJK) ?? false }.count
        return cjk + 2 * (us.count - cjk)
    }

    /// Long enough to hold a list worth suggesting (the ≡ chip's structuring pass after the paste): 24 Chinese
    /// characters, or 12 Latin words — a word carries about what two characters do. Counting both alike, a 22-word
    /// English list of three points never got the chip Chinese got for the same three points (v0.9 dogfood).
    public static let listMinContent = 24
    public static func mayHoldList(_ text: String) -> Bool {
        contentUnits(text) >= listMinContent
    }

    public static func units(_ text: String) -> [Unit] {
        var out: [Unit] = []
        var i = text.startIndex
        while i < text.endIndex {
            let c = text[i]
            if let s = c.unicodeScalars.first, isCJK(s) {
                let j = text.index(after: i)
                out.append(Unit(value: String(c), range: i..<j))
                i = j
            } else if c.isNumber {
                let j = text.index(after: i)
                out.append(Unit(value: String(c).lowercased(), range: i..<j))
                i = j
            } else if c.isLetter {
                var j = text.index(after: i)
                while j < text.endIndex, text[j].isLetter, let s = text[j].unicodeScalars.first, !isCJK(s) { j = text.index(after: j) }
                // an apostrophe inside a word (don't, it's)
                if j < text.endIndex, "'’".contains(text[j]) {
                    let k = text.index(after: j)
                    if k < text.endIndex, text[k].isLetter, let s = text[k].unicodeScalars.first, !isCJK(s) {
                        j = k
                        while j < text.endIndex, text[j].isLetter, let s = text[j].unicodeScalars.first, !isCJK(s) { j = text.index(after: j) }
                    }
                }
                out.append(Unit(value: String(text[i..<j]).lowercased(), range: i..<j))
                i = j
            } else {
                i = text.index(after: i)
            }
        }
        return out
    }

    /// Two pieces' texts as one: a space only where two Latin words (or numbers) meet.
    public static func join(_ a: String, _ b: String) -> String {
        let a = a.trimmingCharacters(in: .whitespacesAndNewlines), b = b.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        let last = a.last!, first = b.first!
        let latinEnd = isWordChar(last) || ".,;:!?)”\"".contains(last)
        let space = latinEnd && isWordChar(first)
        return a + (space ? " " : "") + b
    }

    /// Joins every piece in order (empty ones skipped).
    public static func join(_ parts: [String]) -> String { parts.reduce("") { join($0, $1) } }

    /// The second piece of a hard cut without the words the first already has.
    public static func dropOverlap(previous: String, next: String, maxUnits: Int = 12, slack: Int = 1) -> String {
        let p = units(previous), n = units(next)
        guard p.count >= 2, n.count >= 2 else { return next }
        let longest = min(maxUnits, p.count, n.count)
        guard longest >= 2 else { return next }
        for k in stride(from: longest, through: 2, by: -1) {
            let tail = p[(p.count - k)...].map(\.value)
            for off in 0...min(slack, n.count - k) where off == 0 || k >= 3 {
                if Array(n[off..<(off + k)].map(\.value)) == Array(tail) {
                    let cut = n[off + k - 1].range.upperBound
                    var rest = String(next[cut...])
                    // the punctuation that followed the dropped words goes with them
                    while let c = rest.first, !c.isLetter, !c.isNumber, !(c.unicodeScalars.first.map(isCJK) ?? false) { rest.removeFirst() }
                    return rest
                }
            }
        }
        return next
    }
}

// MARK: seams are pauses, not sentence ends

extension DictationStitch {
    /// A pause at least this long may have ended a sentence; anything shorter is a breath.
    public static let longPause = 1.2
    /// What a pause leaves at the end of a piece: the sentence ends and commas the speech model or polish put there.
    static let trailing: Set<Character> = ["。", ".", "!", "?", "！", "？", "，", ",", "、", "；", ";", "…"]
    static let terminators: Set<Character> = ["。", ".", "!", "?", "！", "？"]
    static let closers: Set<Character> = ["”", "’", "\"", "'", "」", "』", "）", ")"]

    /// The text without the punctuation at its end, and that punctuation.
    public static func splitTrailing(_ text: String) -> (core: String, end: String) {
        var core = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        var end = ""
        while let c = core.last, trailing.contains(c) || c.isWhitespace {
            if !c.isWhitespace { end = String(c) + end }
            core.removeLast()
        }
        return (String(core), end)
    }

    static func endsCJK(_ text: String) -> Bool {
        for c in text.reversed() where c.isLetter || c.isNumber {
            return c.unicodeScalars.first.map(isCJK) ?? false
        }
        return false
    }

    /// The sentence end to write after `text`: the one in `end` (a full stop when it had none), in the text's script.
    public static func terminator(_ end: String, after text: String) -> String {
        let c = end.first(where: { terminators.contains($0) }) ?? "."
        let cjk = endsCJK(text)
        switch c {
        case "!", "！": return cjk ? "！" : "!"
        case "?", "？": return cjk ? "？" : "?"
        default: return cjk ? "。" : "."
        }
    }

    /// The one mark a pause leaves: the sentence end in `end` (in the text's script), else its semicolon or comma.
    public static func mark(_ end: String, after text: String) -> String {
        if end.contains(where: { terminators.contains($0) }) { return terminator(end, after: text) }
        if end.isEmpty { return "" }
        if end.contains(where: { $0 == "；" || $0 == ";" }) { return endsCJK(text) ? "；" : ";" }
        return endsCJK(text) ? "，" : ","
    }

    /// What a pause between two pieces leaves. Mechanical — the pause's length and the speech model's own mark, no
    /// word lists: after a long pause (≥ `longPause`) the mark the speech model ended the piece with stays; after a
    /// breath (or a pause not known) it goes. Words and case are left as they are; with polish on, the model decides
    /// over a window that spans the seam.
    public static func seam(_ previous: String, _ next: String, pause: Double?) -> (String, String) {
        let (core, end) = splitTrailing(previous)
        guard !core.isEmpty else { return (previous, next) }
        if let p = pause, p >= longPause, !end.isEmpty { return (core + mark(end, after: core), next) }
        return (core, next)
    }

    /// The pieces' texts joined with the seam rule. `pauses[i]`: the pause after piece i (nil: not known — a short
    /// one). The last piece keeps its ending: that is where the dictation ended.
    public static func joinPieces(_ texts: [String], pauses: [Double?]) -> String {
        var acc = ""
        var after: Double?
        for (i, t) in texts.enumerated() {
            let pause = i < pauses.count ? pauses[i] : nil
            let t = t.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty {          // a piece with no words: its pause adds to the one before it
                if let a = after, let p = pause { after = a + p }
                continue
            }
            if acc.isEmpty { acc = t } else {
                let (a, b) = seam(acc, t, pause: after)
                acc = join(a, b)
            }
            after = pause
        }
        return acc
    }

    /// Where a polish window fell back to the transcript, its seam (the pause before the piece) still gets
    /// punctuation: after a long pause the seam rule's; after a short one a comma where the speech model heard a
    /// boundary (`heardEnd`: the mark it ended the piece with). Without it a fall-back read 「…跑完第二，把文档…」.
    public static func fallbackSeam(_ previous: String, _ next: String, pause: Double?, heardEnd: String) -> String {
        let (core, end) = splitTrailing(previous)
        guard !core.isEmpty else { return join(previous, next) }
        let m = end.isEmpty ? heardEnd : end
        if let p = pause, p >= longPause {
            let (a, b) = seam(core + m, next, pause: p)
            return join(a, b)
        }
        let rest = next.trimmingCharacters(in: .whitespacesAndNewlines)
        if !m.isEmpty { return core + (endsCJK(core) ? "，" : ", ") + rest }
        return join(core, rest)
    }

    /// The pieces' texts joined as a fall-back types them: `joinPieces`, with `fallbackSeam` at every seam.
    public static func joinPiecesForFallback(_ texts: [String], pauses: [Double?]) -> String {
        var acc = ""
        var after: Double?
        var afterEnd = ""
        for (i, t) in texts.enumerated() {
            let pause = i < pauses.count ? pauses[i] : nil
            let t = t.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty {
                if let a = after, let p = pause { after = a + p }
                continue
            }
            acc = acc.isEmpty ? t : fallbackSeam(acc, t, pause: after, heardEnd: afterEnd)
            after = pause
            afterEnd = splitTrailing(t).end
        }
        return acc
    }

    /// The window's output with the case its first word had in the input: polish capitalises a window as a sentence of
    /// its own (「…, update the docs」 → "Update the docs") when it continues one.
    public static func keepCase(input: String, output: String) -> String {
        let i = input.trimmingCharacters(in: .whitespaces), o = output.trimmingCharacters(in: .whitespaces)
        guard let a = i.first, let b = o.first, a.isLowercase, b.isUppercase, isWordChar(b) else { return output }
        let wi = i.prefix { $0.isLetter || "'’".contains($0) }, wo = o.prefix { $0.isLetter || "'’".contains($0) }
        guard !wi.isEmpty, wi.count == wo.count, wi.lowercased() == wo.lowercased(), wo.dropFirst() == wi.dropFirst() else { return output }
        return String(wi) + o.dropFirst(wo.count)
    }

    /// A polish window's input: the clause carried from the window before + the new piece (its ending taken off), with
    /// no mark between them whatever the pause was. A pause is not punctuation: after a long one (≥ `longPause`) the
    /// carried clause used to go in with the mark the window before had ended it with — a mark polish wrote without
    /// seeing what came next, nearly always 。 — and the model kept a mark there (turning 。 into ，): on real
    /// spontaneous speech 5 of 15 mid-clause thinking pauses ≥ 1.2 s at a cut got one
    /// (「报过绘画班但是，我报的是」), none without it. Whether the clause ended is the model's call from the words on
    /// both sides (docs/design/dictation.md §Thinking pauses on real speech).
    public static func windowInput(carry: String, piece: String) -> String { join(carry, piece) }

    /// The text stops inside a sentence (no sentence end, no line break at its end).
    public static func midSentence(_ text: String) -> Bool {
        guard let last = text.trimmingCharacters(in: .whitespaces).last else { return false }
        return !terminators.contains(last) && last != "\n"
    }

    /// A polish window's output split for committing: everything up to its last sentence end — or, with `atClauses`
    /// (the default), its last comma — is final; the last, unfinished clause (`carry`) is polished again together with
    /// the next piece, so polish decides the punctuation across the pause. Only the window's very end was written
    /// without knowing what came next; every comma inside it was decided with the words on both sides in view. Carrying
    /// a clause rather than a whole sentence keeps each window — and the one left at key-up — small: a long sentence
    /// carried whole made the last polish ~2× slower. `end` is the punctuation the window ended in (taken off the carry:
    /// a pause is not a sentence end).
    public static func commitSplit(_ text: String, atClauses: Bool = true) -> (commit: String, carry: String, end: String) {
        let (core, end) = splitTrailing(text)
        let clause: Set<Character> = atClauses ? ["，", "；", "、", "：", ",", ";", ":"] : []
        var cut: String.Index?
        var i = core.startIndex
        while i < core.endIndex {
            let c = core[i]
            var j = core.index(after: i)
            if terminators.contains(c) || clause.contains(c) {
                while j < core.endIndex, closers.contains(core[j]) { j = core.index(after: j) }
                // Latin punctuation counts only before a space or a CJK character (not 3.5, v0.8, 1,000, 10:30)
                let latin = c.isASCII
                if !latin || j == core.endIndex || core[j].isWhitespace || (core[j].unicodeScalars.first.map(isCJK) ?? false) {
                    cut = j
                }
            }
            i = j
        }
        let commitEnd = cut ?? core.startIndex
        let commit = String(core[..<commitEnd]).trimmingCharacters(in: .whitespaces)
        let carry = String(core[commitEnd...]).trimmingCharacters(in: .whitespaces)
        return (commit, carry, end)
    }

    /// Hearing again (docs/design/dictation.md §Hearing again): the pieces are heard once more in windows of about
    /// `rehearWindow` seconds, with the text so far as context — a 3–8 s piece hears half a sentence, a window the
    /// whole of it (巨幅 → GIF, 强势了 → 尝试了 on the user's own takes). A window closes after a piece once it is that long
    /// and the cut after the piece was a pause: never at a hard cut, so two windows never share audio and nothing is
    /// dropped twice.
    public static let rehearWindow = 10.0

    public static func closesWindow(start: Int, end: Int, hardCut: Bool, sampleRate: Double, window: Double = rehearWindow) -> Bool {
        !hardCut && Double(end - start) >= window * sampleRate
    }

    /// The same windows from a take's pieces (start / end in seconds; `hard`: the piece began at a hard cut): ranges of
    /// piece indices, the last one ending with the take. The Dictation Lab's port is dictation_stitch.rehear_groups.
    public static func rehearGroups(_ pieces: [(start: Double, end: Double, hard: Bool)], window: Double = rehearWindow) -> [Range<Int>] {
        var out: [Range<Int>] = []
        var first = 0
        for (i, p) in pieces.enumerated() where i + 1 < pieces.count {
            if closesWindow(start: Int((pieces[first].start * 1000).rounded()), end: Int((p.end * 1000).rounded()), hardCut: pieces[i + 1].hard,
                            sampleRate: 1000, window: window) {
                out.append(first..<(i + 1)); first = i + 1
            }
        }
        if first < pieces.count { out.append(first..<pieces.count) }
        return out
    }

    /// A window heard again must still cover what its pieces heard: the model hears a window under one language tag,
    /// and a window holding an English sentence then a Chinese one came back with the Chinese only — the English the
    /// user had watched turn final was gone (dogfood 2026-11-21, 3 of 3 takes). Units only, no word lists: for each
    /// script the pieces heard at least `rehearScriptMin` units of (Latin words; CJK characters), at least
    /// `rehearKeepShare` of those units must be in the answer too (counted as a multiset, case and punctuation
    /// ignored). Corrections (巨幅 → GIF, 强势了 → 尝试了), a word cut in half by a piece, and a double dropped at a
    /// hard cut stay well inside it; a lost sentence doesn't.
    /// → nil: the answer keeps; else the script it lost ("latin" / "cjk"), and the pieces' own text is used.
    /// The Dictation Lab's port is dictation_stitch.rehear_loss.
    public static let rehearScriptMin = 3
    public static let rehearKeepShare = 0.6

    public static func rehearLoss(said: String, answer: String) -> String? {
        var have: [String: Int] = [:]
        for u in units(answer) { have[u.value, default: 0] += 1 }
        var total = (latin: 0, cjk: 0), kept = (latin: 0, cjk: 0)
        for u in units(said) {
            guard let s = u.value.unicodeScalars.first else { continue }
            let cjk = isCJK(s)
            guard cjk || u.value.first?.isLetter == true else { continue }      // digits: either script
            let hit = (have[u.value] ?? 0) > 0
            if hit { have[u.value]! -= 1 }
            if cjk { total.cjk += 1; kept.cjk += hit ? 1 : 0 } else { total.latin += 1; kept.latin += hit ? 1 : 0 }
        }
        if total.latin >= rehearScriptMin, Double(kept.latin) < rehearKeepShare * Double(total.latin) { return "latin" }
        if total.cjk >= rehearScriptMin, Double(kept.cjk) < rehearKeepShare * Double(total.cjk) { return "cjk" }
        return nil
    }

    /// Numbered or bulleted lines ("1. …", "2、…", "- …" at a line start): Light must never write one; a structured
    /// text with ≥ 2 of them is a list.
    public static func listLines(_ text: String) -> Int {
        text.components(separatedBy: "\n").filter {
            $0.range(of: #"^[ \t]*(?:[0-9]{1,2}(?:[.)）](?![0-9])|、)|[-•*](?=[ \t]))[ \t]*\S"#, options: .regularExpression) != nil
        }.count
    }
}

/// Mechanical context sanitizer (Stage 2c): strips terminal/TUI chrome (ANSI escapes, Box Drawing U+2500–U+257F,
/// Block Elements U+2580–U+259F, Braille Patterns U+2800–U+28FF, zero-width & control characters), collapses
/// whitespace, and returns "" when no letter or digit remains. Matches dictation_vocab.sanitize_context().
public enum DictationContextSanitizer {
    private static let ansi = try! NSRegularExpression(pattern: #"\x1B(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1B]*(?:\x07|\x1B\\))"#)

    public static func clean(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        let stripped = ansi.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(stripped.unicodeScalars.count)
        for u in stripped.unicodeScalars {
            let v = u.value
            let noise = (0x2500...0x257F).contains(v) || (0x2580...0x259F).contains(v)
                || (0x2800...0x28FF).contains(v) || (0x200B...0x200D).contains(v) || v == 0xFEFF
                || (u.properties.generalCategory == .control && v != 0x09 && v != 0x0A && v != 0x0D)
            scalars.append(noise ? " " : u)
        }
        let collapsed = String(scalars).split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        guard collapsed.unicodeScalars.contains(where: {
            let cat = $0.properties.generalCategory
            return cat == .uppercaseLetter || cat == .lowercaseLetter || cat == .titlecaseLetter
                || cat == .modifierLetter || cat == .otherLetter
                || cat == .decimalNumber || cat == .letterNumber || cat == .otherNumber
        }) else { return "" }
        return collapsed
    }
}
