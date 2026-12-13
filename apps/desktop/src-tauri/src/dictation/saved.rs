//! Saved info (常用信息; docs/design/dictation.md §Saved info, the Mac's BlurtCore `DictationSavedInfo`): an address, a
//! mailbox, a phone number the user keeps under a name, typed when they say the name ("发到我的 126 邮箱").
//! `$BLURT_HOME/dictation/saved.json`, the Mac's file, readable by the user only (0600; on Windows it has the profile
//! folder's permissions, which are the user's). The speech and polish models are told the names, never what is kept
//! under them: the content goes in on this computer, after the text is finished, and what is sent to a service has it
//! taken out again (`mask`). Whether a sentence wants the content or only talks about the thing ("我的 126 邮箱收不到信")
//! is the model's call (polish.py `saved`), never a rule's. Pure but for the file; the cases are the Mac's,
//! tests/fixtures/dictation_saved.json.

use std::ops::Range;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use serde_json::{json, Value};

use super::stitch::is_cjk;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Info {
    pub id: String,
    pub name: String,
    pub text: String,
}

impl Info {
    fn from_json(o: &Value) -> Option<Info> {
        let s = |k: &str| o[k].as_str().filter(|x| !x.is_empty()).map(String::from);
        let (name, text) = (s("name")?, s("text")?);
        Some(Info { id: s("id").unwrap_or_else(|| format!("name:{name}")), name, text })
    }
    pub fn json(&self) -> Value {
        json!({"id": self.id, "name": self.name, "text": self.text})
    }
}

/// A name found in a finished text: where (in characters, with a "我的" / "my" in front of it, which goes with it), and
/// the words around it for the model to judge.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Hit {
    pub info: Info,
    pub range: Range<usize>,
    pub before: String,
    pub said: String,
    pub after: String,
}

/// Characters on either side of a name that the model gets.
const AROUND: usize = 120;

/// Letters and digits only, in one case and width: "126邮箱" is "126 邮箱".
fn key(c: char) -> Option<char> {
    let c = match c as u32 {
        w @ 0xFF01..=0xFF5E => char::from_u32(w - 0xFEE0)?,
        _ => c,
    };
    c.is_alphanumeric().then(|| c.to_lowercase().next().unwrap_or(c))
}

fn keys(s: &str) -> Vec<char> {
    s.chars().filter_map(key).collect()
}

fn latin(c: char) -> bool {
    c.is_ascii_alphanumeric()
}

/// `a..b` isn't inside a Latin word or a number ("home" isn't in "homepage").
fn whole_word(t: &[char], a: usize, b: usize) -> bool {
    !(a > 0 && latin(t[a]) && latin(t[a - 1]) || b < t.len() && b > 0 && latin(t[b]) && latin(t[b - 1]))
}

/// The names in `text`, in order; the longest one where two overlap.
pub fn hits(text: &str, items: &[Info]) -> Vec<Hit> {
    let t: Vec<char> = text.chars().collect();
    let chars: Vec<(usize, char)> = t.iter().enumerate().filter_map(|(i, c)| key(*c).map(|k| (i, k))).collect();
    let mut taken = vec![false; chars.len()];
    let mut out: Vec<Hit> = vec![];
    let mut sorted: Vec<&Info> = items.iter().collect();
    sorted.sort_by_key(|i| std::cmp::Reverse(i.name.chars().count()));
    for item in sorted {
        let name = keys(&item.name);
        if name.is_empty() || chars.len() < name.len() {
            continue;
        }
        for a in 0..=(chars.len() - name.len()) {
            let b = a + name.len();
            if (a..b).any(|i| taken[i] || chars[i].1 != name[i - a]) {
                continue;
            }
            let (mut from, to) = (chars[a].0, chars[b - 1].0 + 1);
            if !whole_word(&t, from, to) {
                continue;
            }
            taken[a..b].fill(true);
            let s = |r: Range<usize>| t[r].iter().collect::<String>();
            let (before, said, after) = (s(from.saturating_sub(AROUND)..from), s(from..to), s(to..(to + AROUND).min(t.len())));
            let mut head = from;
            while head > 0 && matches!(t[head - 1], ' ' | '\u{3000}') {
                head -= 1;
            }
            for mine in ["我的", "my", "My"] {
                let n = mine.chars().count();
                if head >= n && t[head - n..head].iter().copied().eq(mine.chars()) {
                    if mine == "我的" || whole_word(&t, head - n, head) {
                        from = head - n;
                    }
                    break;
                }
            }
            out.push(Hit { info: item.clone(), range: from..to, before, said, after });
        }
    }
    out.sort_by_key(|h| h.range.start);
    out
}

/// The whole take is a name and nothing else: what is kept under it is what was asked for — no model needed.
pub fn alone(text: &str, hits: &[Hit]) -> bool {
    let [h] = hits else { return false };
    !text.chars().enumerate().any(|(i, c)| !h.range.contains(&i) && key(c).is_some())
}

/// The text with the content in place of the hits `fill` says yes to.
pub fn filled(text: &str, hits: &[Hit], fill: &[bool]) -> String {
    if hits.len() != fill.len() || !fill.contains(&true) {
        return text.to_string();
    }
    if alone(text, hits) {
        return hits[0].info.text.clone();
    }
    // Chinese next to a letter or a digit: a space, as the rest of the text has it
    let gap = |a: Option<char>, b: Option<char>| a.zip(b).is_some_and(|(a, b)| is_cjk(a) && latin(b) || latin(a) && is_cjk(b));
    let t: Vec<char> = text.chars().collect();
    let (mut out, mut at) = (String::new(), 0);
    for (h, _) in hits.iter().zip(fill).filter(|(_, yes)| **yes) {
        out.extend(&t[at..h.range.start]);
        if gap(out.chars().last(), h.info.text.chars().next()) {
            out.push(' ');
        }
        out.push_str(&h.info.text);
        at = h.range.end;
        if gap(h.info.text.chars().last(), t.get(at).copied()) {
            out.push(' ');
        }
    }
    out.extend(&t[at..]);
    out
}

/// `text` ends with what is kept under a name: its last mark is the content's own ("Acme Corp."), not a sentence's that a
/// short dictation drops.
pub fn ends_with_content(text: &str, items: &[Info]) -> bool {
    let t = text.trim_end();
    items.iter().map(|i| i.text.trim()).any(|c| !c.is_empty() && t.ends_with(c))
}

/// What is kept, taken out of a text that goes to a service (the field around the cursor, the last dictations): its name
/// instead. Short content (under 4 characters) would hit by chance and is left alone.
pub fn mask(text: &str, items: &[Info]) -> String {
    let mut long: Vec<&Info> = items.iter().filter(|i| i.text.chars().count() >= 4).collect();
    long.sort_by_key(|i| std::cmp::Reverse(i.text.chars().count()));
    long.iter().fold(text.to_string(), |t, i| t.replace(&i.text, &i.name))
}

/// A text on its way to a service with what is kept taken out, each place with a mark of its own ("SAVED_1"), so the answer
/// gets exactly that back there: a name in its place couldn't be told from the name when the sentence says both ("我的手机号
/// 是138…"), and a translation would translate it. Of the marks tried the plain word came back from polish and translation
/// as it went out; brackets were tidied away (docs/design/dictation.md §Saved info).
pub struct Held {
    pub sent: String,
    mark: String,
    kept: Vec<String>,
}

/// `text` without what is kept in it. Short content is left alone, as in `mask`, and so is a longer number it is part of.
pub fn hold(text: &str, items: &[Info]) -> Held {
    let mut mark = String::from("SAVED_");
    while text.contains(&mark) {
        mark.insert(0, 'X');
    }
    let t: Vec<char> = text.chars().collect();
    let mut long: Vec<Vec<char>> = items.iter().map(|i| i.text.chars().collect::<Vec<_>>()).filter(|c| c.len() >= 4).collect();
    long.sort_by_key(|c| std::cmp::Reverse(c.len()));
    let (mut sent, mut kept, mut i) = (String::new(), Vec::<String>::new(), 0);
    while i < t.len() {
        match long.iter().find(|c| t[i..].starts_with(c) && whole_word(&t, i, i + c.len())) {
            Some(c) => {
                kept.push(c.iter().collect());
                // a mark is a Latin word: it never runs into another one, or into a number
                if sent.chars().last().is_some_and(latin) {
                    sent.push(' ');
                }
                sent.push_str(&format!("{mark}{}", kept.len()));
                i += c.len();
                if t.get(i).copied().is_some_and(latin) {
                    sent.push(' ');
                }
            }
            None => {
                sent.push(t[i]);
                i += 1;
            }
        }
    }
    Held { sent, mark, kept }
}

impl Held {
    /// The content back in the answer. None: a mark is missing, changed or there twice — the answer can't be used.
    pub fn back(&self, answer: &str) -> Option<String> {
        let mut parts = answer.split(&self.mark);
        let mut out = parts.next().unwrap_or("").to_string();
        let mut left: Vec<Option<&String>> = self.kept.iter().map(Some).collect();
        for p in parts {
            let digits = p.chars().take_while(char::is_ascii_digit).count(); // (ASCII: as many bytes)
            let n = p[..digits].parse::<usize>().ok()?.checked_sub(1)?;
            let content = left.get_mut(n)?.take()?;
            let mut rest = &p[digits..];
            // the spaces a Latin word has in Chinese text, where the content is Chinese itself
            let cjk = |c: Option<char>| c.is_some_and(is_cjk);
            if cjk(content.chars().next()) && cjk(out.trim_end_matches(' ').chars().last()) {
                out.truncate(out.trim_end_matches(' ').len());
            }
            if cjk(content.chars().last()) && cjk(rest.trim_start_matches(' ').chars().next()) {
                rest = rest.trim_start_matches(' ');
            }
            out.push_str(content);
            out.push_str(rest);
        }
        left.iter().all(Option::is_none).then_some(out)
    }
}

// ------------------------------------------------------------------ the file

/// Why an edit wasn't stored.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refusal {
    NameTaken,
    Empty,
    /// the file can't be read or written: it is never written over
    Unreadable,
}

impl Refusal {
    pub fn code(self) -> &'static str {
        match self {
            Refusal::NameTaken => "name_taken",
            Refusal::Empty => "empty",
            Refusal::Unreadable => "unreadable",
        }
    }
}

static EDITING: Mutex<()> = Mutex::new(());

pub fn path() -> PathBuf {
    crate::paths::blurt_home().join("dictation").join("saved.json")
}

/// None: the file is there and can't be read.
fn read(p: &Path) -> Option<Vec<Info>> {
    match std::fs::read_to_string(p) {
        Ok(s) => Some(serde_json::from_str::<Value>(&s).ok()?.as_array()?.iter().filter_map(Info::from_json).collect()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Some(vec![]),
        Err(_) => None,
    }
}

pub fn load() -> Vec<Info> {
    read(&path()).unwrap_or_default()
}

/// Written whole, then put in place.
fn write(p: &Path, items: &[Info]) -> std::io::Result<()> {
    use std::io::Write;
    if let Some(d) = p.parent() {
        std::fs::create_dir_all(d)?;
    }
    let tmp = p.with_extension("json.tmp");
    let _ = std::fs::remove_file(&tmp); // one left over could have other permissions
    let mut o = std::fs::OpenOptions::new();
    o.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        o.mode(0o600);
    }
    let body = serde_json::to_string_pretty(&items.iter().map(Info::json).collect::<Vec<_>>())?;
    o.open(&tmp)?.write_all(body.as_bytes())?;
    std::fs::rename(&tmp, p)
}

fn edit<T>(p: &Path, f: impl FnOnce(&mut Vec<Info>) -> Result<T, Refusal>) -> Result<T, Refusal> {
    let _one = EDITING.lock().unwrap_or_else(|e| e.into_inner());
    let mut items = read(p).ok_or(Refusal::Unreadable)?;
    let out = f(&mut items)?;
    write(p, &items).map_err(|_| Refusal::Unreadable)?;
    Ok(out)
}

/// Adds the item, or replaces the one with its id (an edit, an Undo); `at`: where it was.
pub fn put(p: &Path, i: Info, at: Option<usize>) -> Result<(), Refusal> {
    let v = Info { id: i.id, name: i.name.trim().to_string(), text: i.text.trim().to_string() };
    let k = keys(&v.name);
    if k.is_empty() || v.text.is_empty() {
        return Err(Refusal::Empty);
    }
    edit(p, |items| {
        if items.iter().any(|x| x.id != v.id && keys(&x.name) == k) {
            return Err(Refusal::NameTaken);
        }
        match items.iter().position(|x| x.id == v.id) {
            Some(n) => items[n] = v,
            None => items.insert(at.unwrap_or(usize::MAX).min(items.len()), v),
        }
        Ok(())
    })
}

/// Where it was, for Undo (None: not there).
pub fn remove(p: &Path, id: &str) -> Result<Option<usize>, Refusal> {
    edit(p, |items| {
        let was = items.iter().position(|x| x.id == id);
        if let Some(n) = was {
            items.remove(n);
        }
        Ok(was)
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture() -> (Value, Vec<Info>) {
        let p = concat!(env!("CARGO_MANIFEST_DIR"), "/../../../tests/fixtures/dictation_saved.json");
        let v: Value = serde_json::from_str(&std::fs::read_to_string(p).unwrap()).unwrap();
        let items = v["items"].as_array().unwrap().iter().filter_map(Info::from_json).collect();
        (v, items)
    }
    fn pick(all: &[Info], ids: &Value) -> Vec<Info> {
        ids.as_array().unwrap().iter().map(|i| all.iter().find(|x| x.id == i.as_str().unwrap()).unwrap().clone()).collect()
    }

    #[test]
    fn the_content_goes_in_for_the_name() {
        let (v, all) = fixture();
        for c in v["cases"].as_array().unwrap() {
            let (text, items) = (c["text"].as_str().unwrap(), pick(&all, &c["items"]));
            let h = hits(text, &items);
            assert_eq!(json!(h.iter().map(|x| &x.info.id).collect::<Vec<_>>()), c["hits"], "{text}");
            if let Some(a) = c["alone"].as_bool() {
                assert_eq!(alone(text, &h), a, "{text}");
            }
            let fill = vec![c["fill"] == true; h.len()];
            assert_eq!(filled(text, &h, &fill), c["want"].as_str().unwrap());
        }
    }

    #[test]
    fn the_contents_own_last_mark_is_told_from_a_sentences() {
        let i = |text: &str| Info { id: "x".into(), name: "公司".into(), text: text.into() };
        let items = [i("Acme Corp."), i("示例路 1 号")];
        assert!(ends_with_content("Acme Corp.", &items));
        assert!(ends_with_content("写上 Acme Corp. ", &items));
        assert!(!ends_with_content("写上 Acme Corp.。", &items));
        assert!(!ends_with_content("寄到示例路 1 号。", &items));
        assert!(!ends_with_content("好的。", &items));
        assert!(!ends_with_content("好的。", &[]));
    }

    #[test]
    fn the_content_never_goes_to_a_service() {
        let (v, all) = fixture();
        for c in v["mask"].as_array().unwrap() {
            assert_eq!(mask(c["text"].as_str().unwrap(), &pick(&all, &c["items"])), c["want"].as_str().unwrap());
        }
    }

    #[test]
    fn a_text_that_has_it_already_gets_it_back() {
        let i = |name: &str, text: &str| Info { id: name.into(), name: name.into(), text: text.into() };
        let items = [i("手机号", "13800001234"), i("公司地址", "上海市示例路"), i("公司全址", "上海市示例路 1 号"), i("门牌", "1 号")];
        // the name said beside it stays the name
        let h = hold("我的手机号是13800001234", &items);
        assert_eq!(h.sent, "我的手机号是SAVED_1");
        assert_eq!(h.back("我的手机号是 SAVED_1。").unwrap(), "我的手机号是 13800001234。");
        // also in another language, where the name would have been translated
        assert_eq!(h.back("My phone number is SAVED_1.").unwrap(), "My phone number is 13800001234.");
        // the longest one, every place its own mark, and they may change places
        let h = hold("寄到上海市示例路 1 号，不是上海市示例路", &items);
        assert_eq!(h.sent, "寄到SAVED_1，不是SAVED_2");
        assert_eq!(h.back("不是 SAVED_2，寄到 SAVED_1 就行").unwrap(), "不是上海市示例路，寄到上海市示例路 1 号就行");
        // lost, changed, made up or said twice: not an answer to this text
        for bad in ["寄到 SAVED_1", "寄到 SAVED_1，不是 saved_2", "SAVED_1 SAVED_2 SAVED_3", "SAVED_1 SAVED_1 SAVED_2", "SAVED_1 SAVED_2 SAVED_", "SAVED_0 SAVED_1 SAVED_2"] {
            assert_eq!(h.back(bad), None, "{bad}");
        }
        // nothing kept in it: as it is; a longer number isn't the one that is kept
        for plain in ["发到126邮箱就行", "订单 9138000012345"] {
            let h = hold(plain, &items);
            assert_eq!(h.sent, plain);
            assert_eq!(h.back("好的").unwrap(), "好的");
        }
        // a number right after it isn't the mark's
        let h = hold("在上海市示例路2号楼", &items);
        assert_eq!(h.sent, "在SAVED_1 2号楼");
        assert_eq!(h.back(&h.sent).unwrap(), "在上海市示例路 2号楼");
        // a text that has such a word itself
        let h = hold("SAVED_1 是 13800001234", &items);
        assert_eq!(h.sent, "SAVED_1 是 XSAVED_1");
        assert_eq!(h.back("SAVED_1 是 XSAVED_1。").unwrap(), "SAVED_1 是 13800001234。");
        // more than nine
        let many = vec!["13800001234"; 11].join("，");
        let h = hold(&many, &items);
        assert!(h.sent.ends_with("SAVED_10，SAVED_11"));
        assert_eq!(h.back(&h.sent).unwrap(), many);
    }

    #[test]
    fn what_the_model_gets_of_the_sentence() {
        let (_, all) = fixture();
        let h = hits("把文件发到我的126邮箱吧", &all);
        assert_eq!((h[0].before.as_str(), h[0].said.as_str(), h[0].after.as_str()), ("把文件发到我的", "126邮箱", "吧"));
    }

    #[test]
    fn the_file() {
        let dir = std::env::temp_dir().join(format!("blurt-saved-{}", std::process::id()));
        let p = dir.join("dictation").join("saved.json");
        let i = |id: &str, name: &str, text: &str| Info { id: id.into(), name: name.into(), text: text.into() };
        assert_eq!(read(&p), Some(vec![]));
        put(&p, i("m", " 126 邮箱 ", "someone@126.com\n"), None).unwrap();
        put(&p, i("o", "公司地址", "示例路 1 号"), None).unwrap();
        assert_eq!(put(&p, i("x", "126邮箱", "x"), None), Err(Refusal::NameTaken));
        assert_eq!(put(&p, i("x", " ", "x"), None), Err(Refusal::Empty));
        assert_eq!(put(&p, i("x", "x", " "), None), Err(Refusal::Empty));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(std::fs::metadata(&p).unwrap().permissions().mode() & 0o777, 0o600);
        }
        // removed, and back where it was
        assert_eq!(remove(&p, "m"), Ok(Some(0)));
        assert_eq!(remove(&p, "m"), Ok(None));
        put(&p, i("m", "126 邮箱", "someone@126.com"), Some(0)).unwrap();
        // an edit keeps its place
        put(&p, i("m", "126 邮箱", "other@126.com"), None).unwrap();
        assert_eq!(read(&p).unwrap(), [i("m", "126 邮箱", "other@126.com"), i("o", "公司地址", "示例路 1 号")]);
        // a file that can't be read isn't written over
        std::fs::write(&p, "not json").unwrap();
        assert_eq!(put(&p, i("h", "home", "12 Example St"), None), Err(Refusal::Unreadable));
        assert_eq!(std::fs::read_to_string(&p).unwrap(), "not json");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
