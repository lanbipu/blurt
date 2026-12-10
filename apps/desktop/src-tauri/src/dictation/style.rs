//! Category variants of light and short-dictation final punctuation removal (docs/design/dictation.md §Styles,
//! docs/design/dictation-styles.md §3.1), ported from the Mac's BlurtCore `DictationStyleVariant`.
//!
//!  • Chat: collapses blank lines (`blank_lines`); tone words stay via polish's `"chat"` variant.
//!  • Code and terminals: flattens multi-line prose to one line (`one_line`) unless a structured list was typed.
//!  • Global (all apps, all styles, controlled by `record.dictation.drop_final_punct`, default on): strips trailing
//!    sentence-ending punctuation (。 . ！ ! ？ ?) on short dictations (1 sentence ≤ 50 content units, or 2 very short
//!    sentences ≤ 16 content units such as "OK。好的。"), while longer passages, ≥ 3 sentences, multi-line text,
//!    ellipses (... / …… / 。。), and initialisms (e.g., U.S., a.m.) keep theirs.
//!
//! Pure and mechanical (no word lists): tests below share `tests/fixtures/dictation_final_punct.jsonl` with Swift and
//! Python.

use super::apps::Category;
use super::stitch::{self, is_cjk};

/// Maximum weighted content units (CJK = 1, non-CJK unit = 2) for stripping ending punctuation on 1 sentence / 2 sentences.
pub const SINGLE_SENTENCE_MAX_CONTENT: usize = 50;
pub const TWO_SENTENCE_MAX_CONTENT: usize = 16;

fn is_final_mark(c: char) -> bool {
    matches!(c, '。' | '.' | '！' | '!' | '？' | '?')
}

fn is_non_stop_final_mark(c: char) -> bool {
    matches!(c, '！' | '!' | '？' | '?')
}

fn is_inner_non_dot_mark(c: char) -> bool {
    matches!(c, '。' | '！' | '!' | '？' | '?')
}

/// Apply the app category's layout variant and short-dictation final punctuation removal.
/// Returns `(text, changes)` where `changes` may contain `"blank_lines"`, `"one_line"`, `"final_punct"`.
pub fn apply_variant(
    text: &str,
    category: Category,
    structured: bool,
    drop_final_punct_on: bool,
) -> (String, Vec<&'static str>) {
    let mut t = text.to_string();
    let mut changes: Vec<&'static str> = vec![];
    let had_newline = t.contains('\n');
    match category {
        Category::Chat => {
            let squeezed = squeeze_blank_lines(&t);
            if squeezed != t {
                t = squeezed;
                changes.push("blank_lines");
            }
        }
        Category::Code => {
            if !structured && t.contains('\n') {
                t = one_line(&t);
                changes.push("one_line");
            }
        }
        Category::Mail | Category::Notes | Category::Other => {}
    }
    if drop_final_punct_on && !structured && !had_newline {
        if let Some(s) = drop_final_punct(&t) {
            t = s;
            changes.push("final_punct");
        }
    }
    (t, changes)
}

/// Drop trailing sentence-ending punctuation (。 . ！ ! ？ ?) on short dictations. Returns `None` when nothing changes.
pub fn drop_final_punct(text: &str) -> Option<String> {
    let t = text.trim();
    if t.is_empty() || t.contains('\n') {
        return None;
    }
    let chars: Vec<char> = t.chars().collect();
    let last = *chars.last()?;
    if !is_final_mark(last) {
        return None;
    }
    if t.ends_with("..") || t.ends_with("。。") {
        return None;
    }
    // Initialism / abbreviation ending in ".<letter>." (e.g. "e.g.", "U.S.", "a.m."): keep its period.
    if last == '.' && chars.len() >= 3 && chars[chars.len() - 2].is_ascii_alphabetic() && chars[chars.len() - 3] == '.' {
        return None;
    }
    let mut end = chars.len();
    if last == '。' || last == '.' {
        end -= 1;
    } else {
        while end > 0 && is_non_stop_final_mark(chars[end - 1]) {
            end -= 1;
        }
    }
    let body_raw: String = chars[..end].iter().collect();
    let body = body_raw.trim_end();
    if body.is_empty() || stitch::units(body).is_empty() {
        return None;
    }
    // Count inner sentence boundaries mechanically (ignoring decimals, filenames, ellipses, and initialisms).
    let cs: Vec<char> = body.chars().collect();
    let mut inner_ends = 0usize;
    let mut i = 0usize;
    while i < cs.len() {
        let c = cs[i];
        if is_inner_non_dot_mark(c) {
            inner_ends += 1;
            while i < cs.len() && is_final_mark(cs[i]) {
                i += 1;
            }
        } else if c == '.' {
            if i + 1 < cs.len() && cs[i + 1] == '.' {
                while i < cs.len() && cs[i] == '.' {
                    i += 1;
                }
            } else {
                let is_init = i >= 2 && cs[i - 1].is_ascii_alphabetic() && cs[i - 2] == '.';
                let followed_by_break = i + 1 < cs.len() && (cs[i + 1] == ' ' || is_cjk(cs[i + 1]));
                if !is_init && followed_by_break {
                    inner_ends += 1;
                }
                i += 1;
            }
        } else {
            i += 1;
        }
    }
    let sentences = inner_ends + 1;
    let content = stitch::content_units(body);
    if (sentences == 1 && content <= SINGLE_SENTENCE_MAX_CONTENT)
        || (sentences == 2 && content <= TWO_SENTENCE_MAX_CONTENT)
    {
        return Some(body.to_string());
    }
    None
}

/// Collapse runs of blank lines (`\n[ \t]*\n[\n \t]*`) into a single `\n`.
fn squeeze_blank_lines(text: &str) -> String {
    let cs: Vec<char> = text.chars().collect();
    let mut out = String::with_capacity(text.len());
    let mut i = 0;
    while i < cs.len() {
        if cs[i] == '\n' {
            let mut j = i + 1;
            while j < cs.len() && matches!(cs[j], ' ' | '\t') {
                j += 1;
            }
            if j < cs.len() && cs[j] == '\n' {
                while j < cs.len() && matches!(cs[j], '\n' | ' ' | '\t') {
                    j += 1;
                }
                out.push('\n');
                i = j;
                continue;
            }
        }
        out.push(cs[i]);
        i += 1;
    }
    out
}

/// Line breaks out (terminals, editors, Claude Code: a multi-line paste collapses into "[Pasted N lines]"):
/// a space between Latin words, nothing between CJK characters.
pub fn one_line(text: &str) -> String {
    let mut out = String::new();
    for part in text
        .split('\n')
        .map(|p| p.trim_matches(|c: char| c == ' ' || c == '\t'))
        .filter(|p| !p.is_empty())
    {
        if let (Some(a), Some(b)) = (out.chars().next_back(), part.chars().next()) {
            if !(is_cjk(a) || is_cjk(b) || "，。！？：；、".contains(a)) {
                out.push(' ');
            }
        }
        out.push_str(part);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    #[test]
    fn shared_final_punct_fixture() {
        let path = concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../tests/fixtures/dictation_final_punct.jsonl"
        );
        let raw = std::fs::read_to_string(path).expect("tests/fixtures/dictation_final_punct.jsonl");
        let rows: Vec<Value> = raw
            .lines()
            .filter(|l| !l.trim().is_empty())
            .map(|l| serde_json::from_str(l).expect("valid jsonl row"))
            .collect();
        assert!(rows.len() >= 40);
        for r in rows {
            let input = r["input"].as_str().unwrap();
            let want = r["want"].as_str().unwrap();
            let got = drop_final_punct(input).unwrap_or_else(|| input.to_string());
            assert_eq!(got, want, "input={input:?}");
        }
    }

    #[test]
    fn short_dictations_drop_final_punct_across_all_categories() {
        for cat in [Category::Chat, Category::Code, Category::Mail, Category::Notes, Category::Other] {
            assert_eq!(apply_variant("好的，那我们晚上七点见吧。", cat, false, true), ("好的，那我们晚上七点见吧".into(), vec!["final_punct"]), "{cat:?}");
            assert_eq!(apply_variant("OK。好的。", cat, false, true), ("OK。好的".into(), vec!["final_punct"]), "{cat:?}");
            assert_eq!(apply_variant("你来吗？", cat, false, true), ("你来吗".into(), vec!["final_punct"]), "{cat:?}");
            assert_eq!(apply_variant("好的。", cat, false, false), ("好的。".into(), vec![]), "{cat:?}");
        }
        assert_eq!(apply_variant("第一段。\n\n第二段。", Category::Chat, false, true), ("第一段。\n第二段。".into(), vec!["blank_lines"]));
    }

    #[test]
    fn code_gets_one_line_and_keeps_multiline_final_punct() {
        assert_eq!(apply_variant("Run the tests.\n\nThen push.", Category::Code, false, true), ("Run the tests. Then push.".into(), vec!["one_line"]));
        assert_eq!(apply_variant("先跑测试。\n再推上去。", Category::Code, false, true), ("先跑测试。再推上去。".into(), vec!["one_line"]));
        assert_eq!(apply_variant("先跑 tests\nthen push", Category::Code, false, true), ("先跑 tests then push".into(), vec!["one_line"]));
        assert_eq!(apply_variant("1. A\n2. B", Category::Code, true, true), ("1. A\n2. B".into(), vec![]));
        assert_eq!(apply_variant("One line.", Category::Code, false, true), ("One line".into(), vec!["final_punct"]));
        assert_eq!(apply_variant("One line.", Category::Code, false, false), ("One line.".into(), vec![]));
    }
}
