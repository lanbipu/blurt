#!/usr/bin/env python3
# /// script
# requires-python = ">=3.10,<3.15"
# ///
"""Dictation styles for tools outside the app (docs/design/dictation-styles.md §3): which text a style types, the
category variants of light and the app → category table — the same rules as BlurtCore's DictationStyle.swift. Whether
and how a take is structured is the polish model's call (polish.py `structure`); this only picks the text and applies
the variant. The Dictation Lab (dictation_lab.py) re-runs a case per style with these.

  dictation_styles.py style --text "…" --style structured [--category chat] [--structured "…"]
"""
from __future__ import annotations

import argparse
import json
import re
import sys
import unicodedata
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import dictation_stitch as stitch  # noqa: E402

STYLES = ("verbatim", "light", "structured", "auto")
CATEGORIES = ("chat", "code", "mail", "notes", "other")
_LIST_LINE = re.compile(r"^[ \t]*(?:[0-9]{1,2}(?:[.)）](?![0-9])|、)|[-•*](?=[ \t]))[ \t]*\S", re.M)
SINGLE_SENTENCE_MAX_CONTENT = 50
TWO_SENTENCE_MAX_CONTENT = 16
_FINAL_MARKS = set("。.！!？?")
_NON_STOP_FINAL = set("！!？?")
_INNER_NON_DOT = set("。！!？?")


def _cjk(c: str) -> bool:
    o = ord(c)
    return 0x3400 <= o <= 0x4DBF or 0x4E00 <= o <= 0x9FFF or 0xF900 <= o <= 0xFAFF or 0x3040 <= o <= 0x30FF or 0xAC00 <= o <= 0xD7AF


def list_lines(text: str) -> int:
    """The numbered or bulleted lines in a text ("1. …", "- …" at a line start): what Light must never produce, and
    what tells a structured text that is a list from one that stayed a paragraph."""
    return len(_LIST_LINE.findall(text or ""))


# ------------------------------------------------------------------ the category variants (DictationStyleVariant)
def drop_final_punct(text: str) -> str | None:
    """Drop trailing sentence-ending punctuation (。 . ！ ! ？ ?) on short dictations (1 sentence ≤ 50 content units,
    or 2 very short sentences ≤ 16 content units such as "OK。好的。"). Longer passages, ≥ 3 sentences, multi-line
    text, ellipses (... / …… / 。。), and initialisms (e.g., U.S., a.m.) keep theirs. None: nothing to change."""
    t = (text or "").strip()
    if not t or "\n" in t or t[-1] not in _FINAL_MARKS:
        return None
    if t.endswith("..") or t.endswith("。。"):
        return None
    last = t[-1]
    if last == "." and len(t) >= 3 and t[-2].isascii() and t[-2].isalpha() and t[-3] == ".":
        return None
    end = len(t)
    if last in "。.":
        end -= 1
    else:
        while end > 0 and t[end - 1] in _NON_STOP_FINAL:
            end -= 1
    body = t[:end].rstrip()
    if not body or not stitch.units(body):
        return None
    inner_ends = 0
    i = 0
    n = len(body)
    while i < n:
        c = body[i]
        if c in _INNER_NON_DOT:
            inner_ends += 1
            while i < n and body[i] in _FINAL_MARKS:
                i += 1
        elif c == ".":
            if i + 1 < n and body[i + 1] == ".":
                while i < n and body[i] == ".":
                    i += 1
            else:
                is_init = i >= 2 and body[i - 1].isascii() and body[i - 1].isalpha() and body[i - 2] == "."
                followed_by_break = i + 1 < n and (body[i + 1] == " " or _cjk(body[i + 1]))
                if not is_init and followed_by_break:
                    inner_ends += 1
                i += 1
        else:
            i += 1
    sentences = inner_ends + 1
    content = stitch.content_units(body)
    if (sentences == 1 and content <= SINGLE_SENTENCE_MAX_CONTENT) or (
        sentences == 2 and content <= TWO_SENTENCE_MAX_CONTENT
    ):
        return body
    return None


def one_line(text: str) -> str:
    out = ""
    for part in [p.strip() for p in (text or "").split("\n") if p.strip()]:
        if out:
            a, b = out[-1], part[0]
            out += "" if _cjk(a) or _cjk(b) or a in "，。！？：；、" else " "
        out += part
    return out


def variant(text: str, category: str, structured: bool, drop_final_punct_on: bool = True) -> tuple[str, list[str]]:
    t, changes = text or "", []
    had_newline = "\n" in t
    if category == "chat":
        s = re.sub(r"\n[ \t]*\n[\n \t]*", "\n", t)
        if s != t:
            t = s
            changes.append("blank_lines")
    elif category == "code" and not structured and "\n" in t:
        t = one_line(t)
        changes.append("one_line")
    if drop_final_punct_on and not structured and not had_newline and (d := drop_final_punct(t)) is not None:
        t = d
        changes.append("final_punct")
    return t, changes


def apply_style(text: str, style: str, category: str = "other", structured: str | None = None,
                drop_final_punct: bool = True) -> dict:
    """The text in `style` for an app of `category`. `structured`: the structuring pass's text for this take (the
    polish model's: polish.py `structure`) — Structured types it; Auto only when it is a list (≥ 2 list lines), else
    Light's text. Then the category's variant and short-dictation final punctuation removal. → {"text", "rendered", "variant"}."""
    if style not in STYLES:
        raise ValueError(f"unknown style {style!r}")
    out, rendered = text or "", False
    if style in ("structured", "auto") and structured is not None and structured.strip():
        if style == "structured" or list_lines(structured) >= 2:
            out = structured.strip()
            rendered = list_lines(out) >= 2
    out, changes = variant(out, category, rendered, drop_final_punct_on=drop_final_punct)
    return {"text": out, "rendered": rendered, "variant": changes}


# ------------------------------------------------------------------ app → category (DictationAppCategory)
_EXACT = {
    **dict.fromkeys(["com.tencent.xinwechat", "com.tencent.qq", "com.tinyspeck.slackmacgap", "ru.keepcoder.telegram",
                     "com.apple.mobilesms", "com.hnc.discord", "net.whatsapp.whatsapp", "com.alibaba.dingtalkmac",
                     "com.microsoft.teams2", "com.microsoft.teams", "org.whispersystems.signal-desktop", "com.facebook.archon",
                     "com.electron.lark", "com.bytedance.lark", "com.tencent.wework"], "chat"),
    **dict.fromkeys(["com.apple.terminal", "com.googlecode.iterm2", "dev.warp.warp-stable", "com.microsoft.vscode",
                     "com.microsoft.vscodeinsiders", "com.todesktop.230313mzl4w4u92", "com.apple.dt.xcode",
                     "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "org.alacritty", "io.alacritty", "co.zeit.hyper",
                     "dev.zed.zed", "com.exafunction.windsurf", "com.sublimetext.4", "com.github.wez.wezterm",
                     "com.panic.nova", "com.barebones.bbedit", "dev.herdr.app"], "code"),
    **dict.fromkeys(["com.apple.mail", "com.microsoft.outlook", "com.readdle.smartemail-mac", "com.superhuman.electron",
                     "it.bloop.airmail2", "com.mimestream.mimestream", "com.netease.mailmaster"], "mail"),
    **dict.fromkeys(["com.apple.notes", "md.obsidian", "notion.id", "net.shinyfrog.bear", "com.apple.iwork.pages",
                     "com.microsoft.word", "com.lukilabs.lukiapp", "com.logseq.logseq", "abnerworks.typora",
                     "com.ulyssesapp.mac", "com.apple.textedit", "com.evernote.evernote", "com.youdao.note.youdaonotemac"], "notes"),
}
_PARTS = [
    ("chat", {"wechat", "xinwechat", "feishu", "lark", "dingtalk", "slack", "telegram", "discord", "whatsapp", "signal",
              "teams", "wework", "messenger"}),
    ("code", {"terminal", "iterm2", "warp", "vscode", "jetbrains", "xcode", "ghostty", "kitty", "alacritty", "zed",
              "windsurf", "sublimetext", "wezterm", "herdr"}),
    ("mail", {"mail", "outlook", "mailmaster", "airmail", "spark", "superhuman"}),
    ("notes", {"notes", "obsidian", "notion", "bear", "logseq", "typora", "ulysses", "evernote", "craft"}),
]


_TERMINALS = {"com.apple.terminal", "com.googlecode.iterm2", "dev.warp.warp-stable", "com.mitchellh.ghostty",
              "net.kovidgoyal.kitty", "org.alacritty", "io.alacritty", "co.zeit.hyper", "com.github.wez.wezterm",
              "dev.herdr.app"}
_TERMINAL_PARTS = {"terminal", "iterm2", "warp", "ghostty", "kitty", "alacritty", "wezterm", "herdr"}


def is_terminal(bundle: str | None) -> bool:
    """A terminal (DictationAppCategory.isTerminal): polish's "terminal" variant — a command said there stays a command."""
    b = (bundle or "").lower()
    return bool(b) and (b in _TERMINALS or bool(set(re.split(r"[.\-_]", b)) & _TERMINAL_PARTS))


def category(bundle: str | None) -> str:
    b = (bundle or "").lower()
    if not b:
        return "other"
    if b in _EXACT:
        return _EXACT[b]
    parts = set(re.split(r"[.\-_]", b))
    for c, names in _PARTS:
        if parts & names:
            return c
    return "other"


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("style")
    s.add_argument("--text", required=True)
    s.add_argument("--style", choices=STYLES, required=True)
    s.add_argument("--category", choices=CATEGORIES, default="other")
    s.add_argument("--structured", help="the structuring pass's text (polish.py run --style structured)")
    s.add_argument("--keep-final-punct", action="store_true", help="keep trailing punctuation on short dictations")
    a = ap.parse_args()
    text = unicodedata.normalize("NFC", a.text)
    print(json.dumps({"ok": True, **apply_style(text, a.style, a.category, a.structured,
                                                drop_final_punct=not a.keep_final_punct)}, ensure_ascii=False))


if __name__ == "__main__":
    try:
        main()
    except ValueError as e:
        print(json.dumps({"ok": False, "error": str(e)}), file=sys.stderr)
        sys.exit(2)
