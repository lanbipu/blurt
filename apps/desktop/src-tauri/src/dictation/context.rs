//! What dictation reads from the text field it types into (docs/design/dictation.md §Context, §Field context; the Mac's
//! DictationContext), read-only and never from a password field: at the take's start, ≈ 500 characters before and after
//! the cursor, the selection and the window's title. They go to polish as context (spelling hints, the sentence the
//! dictation continues) and the text before the cursor to the speech model (`before`, its last 300 characters — a model
//! whose catalogue entry has `field_context_chars` hears it). The history keeps none of it. The UI Automation reads are
//! insert_win.rs (Windows); this is the pure cut, in UTF-16 units as UI Automation counts. Tests below.

use serde_json::{json, Value};

/// characters on either side of the cursor that polish gets
pub const AROUND: usize = 500;
/// characters before the cursor that the speech model gets
pub const ASR_BEFORE: usize = 300;

/// The field's text around the cursor.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Context {
    pub before: String,
    pub after: String,
    pub selection: String,
    pub title: String,
    /// the app's executable, without ".exe"
    pub app: Option<String>,
    /// Cleaned terminal screen tail (Stage 4a, docs/design/dictation.md §Field context): recorded in history only when
    /// keep_audio is on, never sent to ASR or polish, and stripped unconditionally from feedback bundles.
    pub screen: String,
}

impl Context {
    /// `text` the field's text, `sel_start` / `sel_len` the selection in UTF-16 units (clamped to the text).
    pub fn around(text: &str, sel_start: usize, sel_len: usize) -> Context {
        let u: Vec<u16> = text.encode_utf16().collect();
        let start = sel_start.min(u.len());
        let len = sel_len.min(u.len() - start);
        let s = |a: usize, b: usize| String::from_utf16_lossy(&u[a..b]);
        let before = s(0, start);
        let selection = s(start, start + len);
        let after = s(start + len, u.len());
        Context {
            before: tail(&before, AROUND),
            after: head(&after, AROUND),
            selection: head(&selection, AROUND),
            ..Context::default()
        }
    }

    /// The text before the cursor the speech model hears (`before` in a transcribe request), sanitized of TUI chrome.
    pub fn asr_before(&self) -> String {
        tail(&sanitize_context(&self.before), ASR_BEFORE)
    }

    /// For the speech model's request (the Mac's DictationContext.hint): the window's title and 300 characters on either
    /// side of the cursor, sanitized of TUI chrome. Only which of the user's words appear in it is used (their order in
    /// the model's word list); none of it goes to the model.
    pub fn hint(&self) -> String {
        [
            sanitize_context(&self.title),
            tail(&sanitize_context(&self.before), ASR_BEFORE),
            sanitize_context(&self.selection),
            head(&sanitize_context(&self.after), ASR_BEFORE),
        ]
        .into_iter()
        .filter(|x| !x.is_empty())
        .collect::<Vec<_>>()
        .join("\n")
    }

    /// True when no usable non-screen field/title text remains after TUI sanitization (excludes `screen`).
    pub fn is_empty(&self) -> bool {
        sanitize_context(&self.before).is_empty()
            && sanitize_context(&self.after).is_empty()
            && sanitize_context(&self.selection).is_empty()
            && sanitize_context(&self.title).is_empty()
    }

    /// polish.py's `context` (`{"before","after","selection","title","app"}`): sanitized, only what is there; never
    /// includes `screen`.
    pub fn polish_json(&self) -> Value {
        let mut o = json!({ "app": self.app });
        for (k, v) in [
            ("before", &self.before),
            ("after", &self.after),
            ("selection", &self.selection),
            ("title", &self.title),
        ] {
            let clean = sanitize_context(v);
            if !clean.is_empty() {
                o[k] = json!(clean);
            }
        }
        o
    }
}

/// Mechanical context sanitizer (the Mac's DictationContextSanitizer.clean, Stage 2c): strips ANSI CSI/OSC escape
/// sequences, Box Drawing (U+2500–U+257F), Block Elements (U+2580–U+259F), Braille Patterns (U+2800–U+28FF),
/// zero-width and control characters, collapses whitespace, and returns "" when no Unicode letter or number remains.
pub fn sanitize_context(text: &str) -> String {
    if text.is_empty() {
        return String::new();
    }
    let stripped = strip_ansi(text);
    let mut cleaned = String::with_capacity(stripped.len());
    for ch in stripped.chars() {
        let v = ch as u32;
        let noise = (0x2500..=0x257F).contains(&v)
            || (0x2580..=0x259F).contains(&v)
            || (0x2800..=0x28FF).contains(&v)
            || (0x200B..=0x200D).contains(&v)
            || v == 0xFEFF
            || (ch.is_control() && v != 0x09 && v != 0x0A && v != 0x0D);
        cleaned.push(if noise { ' ' } else { ch });
    }
    let collapsed = cleaned.split_whitespace().collect::<Vec<_>>().join(" ");
    if !collapsed.chars().any(|c| c.is_alphanumeric()) {
        return String::new();
    }
    collapsed
}

/// Strip ANSI CSI (`\x1B[...[@-~]`) and OSC (`\x1B]...(\x07|\x1B\\)`) escape sequences, replacing each with a space.
fn strip_ansi(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = String::with_capacity(s.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == 0x1B && i + 1 < bytes.len() {
            match bytes[i + 1] {
                b'[' => {
                    let mut j = i + 2;
                    while j < bytes.len() && (0x30..=0x3F).contains(&bytes[j]) {
                        j += 1;
                    }
                    while j < bytes.len() && (0x20..=0x2F).contains(&bytes[j]) {
                        j += 1;
                    }
                    if j < bytes.len() && (0x40..=0x7E).contains(&bytes[j]) {
                        out.push(' ');
                        i = j + 1;
                        continue;
                    }
                }
                b']' => {
                    let mut j = i + 2;
                    while j < bytes.len() && bytes[j] != 0x07 && bytes[j] != 0x1B {
                        j += 1;
                    }
                    if j < bytes.len() && bytes[j] == 0x07 {
                        out.push(' ');
                        i = j + 1;
                        continue;
                    }
                    if j + 1 < bytes.len() && bytes[j] == 0x1B && bytes[j + 1] == b'\\' {
                        out.push(' ');
                        i = j + 2;
                        continue;
                    }
                }
                _ => {}
            }
        }
        let ch = s[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

/// Terminal screen tail (the Mac's DictationTerminalTail.tail, Stage 4a): takes the last `raw_u16` UTF-16 code units,
/// sanitizes via `sanitize_context`, and keeps the last `chars` characters.
pub fn terminal_tail(text: &str, raw_u16: usize, chars: usize) -> String {
    if text.is_empty() || raw_u16 == 0 || chars == 0 {
        return String::new();
    }
    let slice = tail_utf16(text, raw_u16);
    let cleaned = sanitize_context(slice);
    if cleaned.is_empty() {
        return String::new();
    }
    tail(&cleaned, chars)
}

fn tail_utf16(s: &str, max_u16: usize) -> &str {
    let mut used = 0usize;
    let mut start = s.len();
    for (idx, ch) in s.char_indices().rev() {
        let w = ch.len_utf16();
        if used + w > max_u16 {
            break;
        }
        used += w;
        start = idx;
    }
    &s[start..]
}

/// The last `n` characters (never splitting a character).
pub fn tail(s: &str, n: usize) -> String {
    let c = s.chars().count();
    s.chars().skip(c.saturating_sub(n)).collect()
}

/// The first `n` characters.
pub fn head(s: &str, n: usize) -> String {
    s.chars().take(n).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_text_around_the_cursor() {
        let c = Context::around("Hello world", 6, 0);
        assert_eq!((c.before.as_str(), c.after.as_str(), c.selection.as_str()), ("Hello ", "world", ""));
        let c = Context::around("send the old text", 9, 3);
        assert_eq!((c.before.as_str(), c.selection.as_str(), c.after.as_str()), ("send the ", "old", " text"));
        // UTF-16 units: an emoji is two
        let c = Context::around("😀 hi", 3, 0); // glyph-ok: text data (an emoji in a field), not an icon
        assert_eq!(c.after, "hi");
        // past the end: clamped
        let c = Context::around("ab", 99, 99);
        assert_eq!((c.before.as_str(), c.after.as_str()), ("ab", ""));
    }

    #[test]
    fn at_most_five_hundred_characters_each_side() {
        let long = "字".repeat(800);
        let text = format!("{long}{long}");
        let c = Context::around(&text, 800, 0);
        assert_eq!(c.before.chars().count(), AROUND);
        assert_eq!(c.after.chars().count(), AROUND);
        assert_eq!(c.asr_before().chars().count(), ASR_BEFORE);
    }

    #[test]
    fn the_speech_models_hint() {
        let mut c = Context::around("git log\n$ ", 10, 0);
        c.title = "Windows PowerShell".into();
        assert_eq!(c.hint(), "Windows PowerShell\ngit log $");
        assert_eq!(Context::default().hint(), "");
    }

    #[test]
    fn polish_gets_only_what_is_there() {
        let mut c = Context::around("我刚截了", 4, 0);
        c.app = Some("WeChat".into());
        let j = c.polish_json();
        assert_eq!(j["before"], "我刚截了");
        assert_eq!(j["app"], "WeChat");
        assert!(j.get("after").is_none());
        assert!(Context::default().is_empty());
    }

    #[test]
    fn sanitizer_strips_tui_chrome_and_ansi() {
        assert_eq!(sanitize_context("┌────────┐\n│ ⠿ ▓▓ │\n└────────┘"), "");
        assert_eq!(sanitize_context("\x1b[32mhello\x1b[0m \x1b]0;title\x07world\u{200b}"), "hello world");
        let mut c = Context::default();
        c.before = "─── ⠿ ───".into();
        assert!(c.is_empty());
        assert_eq!(c.polish_json(), json!({"app": null}));
    }

    #[test]
    fn terminal_tail_is_sanitized_and_excluded_from_polish_and_asr() {
        let raw = format!("{}\n\x1b[31merror[E0308]\x1b[0m: mismatched types ───", "x ".repeat(4000));
        let t = terminal_tail(&raw, 6000, 500);
        assert!(t.contains("error[E0308]") && t.ends_with("mismatched types"));
        assert!(t.chars().count() <= 500);
        let c = Context { screen: t, app: Some("windowsterminal".into()), ..Context::default() };
        assert!(c.is_empty());
        assert_eq!(c.asr_before(), "");
        assert_eq!(c.hint(), "");
        assert_eq!(c.polish_json(), json!({"app": "windowsterminal"}));
    }
}
