// The names polish puts right again and again (docs/design/dictation.md §Auto-learn): 虎迪尼 → Houdini in three dictations
// is a word the user says often and the recogniser doesn't know, though nobody edited anything. It goes into Words like
// one of the user's own fixes, so the recogniser is told about it, and polish what it was heard as.
import Foundation

public enum DictationRepeats {
    /// a name put right in this many dictations is learned (one user's 1,885 takes, 2026-12-27: eleven names, all wanted;
    /// two brought in symlink, md and Wi-Fi)
    public static let takes = 3

    /// The names polish changed in one dictation: `DictationLearn.fixes` of what was heard against what was typed, with Latin
    /// letters in them (a Chinese word put right is an ordinary homophone nearly every time). `caseOrSpacing`: the word was
    /// heard and only written another way (linear → Linear, A P P → App).
    public static func names(heard: String, typed: String, isCommonWord: (String) -> Bool = { _ in false }) -> [DictationLearn.Fix] {
        DictationLearn.fixes(typed: heard, edited: typed, isCommonWord: isCommonWord).compactMap { f in
            guard f.fixed.contains(where: { $0.isASCII && $0.isLetter }) else { return nil }
            // "Surg，嗯": the fix took a clause beside it along
            let heard = f.heard.components(separatedBy: CharacterSet(charactersIn: "，。、；：！？,;:!?…"))
                .map { $0.trimmingCharacters(in: .whitespaces) }.max { $0.count < $1.count } ?? f.heard
            let h = DictationLearn.key(heard), w = DictationLearn.key(f.fixed)
            // "A P P呃" is App, heard right; an ordinary word it begins with is that word (Agent → AGENTS)
            let written = h.contains(w) || (w.hasPrefix(h) && isCommonWord(heard))
            return DictationLearn.Fix(heard: heard, fixed: f.fixed, kind: written ? .caseOrSpacing : f.kind)
        }
    }

    /// The names in the newest dictation that polish has now put right in `takes` of them (`earlier`: the others), misheard at
    /// least once, each with what was heard instead: every form heard twice, else the newest.
    public static func due(_ newest: (heard: String, typed: String), earlier: [(heard: String, typed: String)],
                           isCommonWord: (String) -> Bool = { _ in false }) -> [(fixed: String, heard: [String])] {
        var out: [(fixed: String, heard: [String])] = []
        for f in names(heard: newest.heard, typed: newest.typed, isCommonWord: isCommonWord) where !out.contains(where: { $0.fixed == f.fixed }) {
            var forms: [String: Int] = f.kind == .caseOrSpacing ? [:] : [f.heard: 1], n = 1
            for e in earlier where e.typed.contains(f.fixed) && !e.heard.contains(f.fixed) {
                guard let g = names(heard: e.heard, typed: e.typed, isCommonWord: isCommonWord).first(where: { $0.fixed == f.fixed }) else { continue }
                if g.kind != .caseOrSpacing { forms[g.heard, default: 0] += 1 }
                n += 1
            }
            // "呃 Cloud" beside "Cloud": the fix took a word next to it along
            let whole = forms.filter { a in !forms.keys.contains { $0 != a.key && $0.count < a.key.count && a.key.contains($0) } }
            guard n >= takes, !whole.isEmpty else { continue }
            let often = whole.sorted { ($0.value, $0.key == f.heard ? 1 : 0, $1.key) > ($1.value, $1.key == f.heard ? 1 : 0, $0.key) }
            let twice = often.filter { $0.value >= 2 }.map(\.key)
            out.append((f.fixed, twice.isEmpty ? [often[0].key] : twice))
        }
        return out
    }
}
