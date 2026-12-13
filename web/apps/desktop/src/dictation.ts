// The Dictation page's rules, kept apart from the view so they can be tested (the Mac's DictationPage.swift:
// DictationHistoryModel, DictationStats, DictationChanges; BlurtCore's DictationEntry.preview / rowMark).
import type { DictationEntry } from './api';
import { i18n } from './i18n';

export type DictationKeyId = 'right_ctrl' | 'fn' | 'right_option' | 'either_option';
/** The dictation key: one of them, or a combination's spec as record.hotkeys writes it ("ctrl+Space", "F5"). */
export type DictationPrimary = DictationKeyId | (string & {});

export const isCombo = (v: unknown): v is string => typeof v === 'string' && (/^F\d{1,2}$/.test(v) || /^((ctrl|opt|shift|cmd)\+)+[^+]+$/.test(v));

/** All dictation key choices on Windows / Linux, default first (trigger.rs Key::ALL). */
export const DICTATION_KEYS: readonly DictationKeyId[] = ['right_ctrl', 'fn', 'right_option', 'either_option'];

const DICTATION_KEY_CODES: Record<string, readonly string[]> = {
  right_ctrl: ['ControlRight'],
  fn: ['Fn'],
  right_option: ['AltRight'],
  either_option: ['AltLeft', 'AltRight'],
};

/** Parse `record.dictation.key` / `secondary_key` to a canonical choice id, or null when unset / unknown. */
export function parseDictationKey(v: unknown): DictationKeyId | null {
  switch (v) {
    case 'right_ctrl':
    case 'right_control':
      return 'right_ctrl';
    case 'fn':
      return 'fn';
    case 'right_option':
    case 'right_alt':
      return 'right_option';
    case 'either_option':
    case 'either_alt':
      return 'either_option';
    default:
      return null;
  }
}

/** Normalise `record.dictation.key` from config.json to its canonical choice id (default: right_ctrl). */
export function normDictationKey(v: unknown): DictationPrimary {
  return isCombo(v) ? v : parseDictationKey(v) ?? 'right_ctrl';
}

/** True when two choices share any physical keyboard code (e.g. right_option and either_option), or `b` is a modifier of
 *  the combination `a`. */
export function dictationKeyOverlaps(a: DictationPrimary, b: DictationKeyId): boolean {
  if (isCombo(a)) return a.split('+').some((m) => (m === 'ctrl' && b === 'right_ctrl') || (m === 'opt' && b.endsWith('_option')));
  return DICTATION_KEY_CODES[a].some((c) => DICTATION_KEY_CODES[b].includes(c));
}

/** Choices eligible as the secondary shortcut alongside `primary` (excludes anything overlapping `primary`). */
export function secondaryDictationKeys(primary: DictationPrimary): DictationKeyId[] {
  return DICTATION_KEYS.filter((k) => !dictationKeyOverlaps(primary, k));
}

/** Normalise `record.dictation.secondary_key`, dropping choices that overlap `primary`. */
export function normSecondaryDictationKey(v: unknown, primary: DictationPrimary): DictationKeyId | null {
  const k = parseDictationKey(v);
  return k && !dictationKeyOverlaps(primary, k) ? k : null;
}

/** (A combination is a shortcut of the system's: it doesn't come here.) True when a DOM KeyboardEvent.code ("ControlRight", "Fn", "AltRight", "AltLeft") belongs to primary or secondary. */
export function matchesDictationCode(code: string, primary: DictationPrimary, secondary: DictationKeyId | null = null): boolean {
  if (DICTATION_KEY_CODES[primary]?.includes(code)) return true;
  const sec = normSecondaryDictationKey(secondary, primary);
  return sec !== null && DICTATION_KEY_CODES[sec].includes(code);
}

/** True when Right Ctrl is either the primary or secondary dictation shortcut (so Translate uses Left Ctrl). */
export function usesRightCtrl(primary: DictationPrimary, secondary: DictationKeyId | null = null): boolean {
  return primary === 'right_ctrl' || normSecondaryDictationKey(secondary, primary) === 'right_ctrl';
}

/** `en.json` / `zh-Hans.json` key name for a DictationKeyId. */
export const DICTATION_KEY_LOCALE: Record<DictationKeyId, string> = {
  right_ctrl: 'dictation.key.right_ctrl',
  fn: 'dictation.key.fn',
  right_option: 'dictation.key.right_alt',
  either_option: 'dictation.key.either_alt',
};

/** The text as it stands: the user's correction when there is one, else what was typed. */
export const finalText = (e: DictationEntry) => e.corrected ?? e.text;

/** Polish ran and its text went in (including single-call cloud_structure_light entries where `model` was recorded while `polished` stayed null). */
export const ranPolish = (e: DictationEntry) =>
  !e.fell_back && e.reason !== 'short' && (e.polished != null || !!(e.model && e.model.length > 0));

/** Polish changed it (so there are two texts to tell apart). */
export const differs = (e: DictationEntry) => ranPolish(e) && e.text !== e.raw;

/** A take the speech model couldn't recognise. */
export const isFailed = (e: DictationEntry) => !e.text && (e.reason ?? '').startsWith('asr_failed');

/** The reason a take the user cancelled (Esc) is kept under: meant, so only the Dictation page offers it. */
export const CANCELLED_REASON = 'asr_failed:cancelled';

/** Recognition failed and the user didn't cancel it: the speech model failed, was too slow, the app quit before the
 *  text came (the Mac's DictationRetry.failed; Rust history.rs `failed`). */
export const failedNotCancelled = (e: DictationEntry) => isFailed(e) && e.reason !== CANCELLED_REASON;

/** Home's timeline lists it: a dictation with text, or a failed one whose recording is kept and can be retried here
 *  (`retryable`: `can_retry` and the recording on disk) — never a cancelled one (DictationRetry.onHome). */
export const onHome = (e: DictationEntry, retryable: boolean) =>
  !!finalText(e).trim() || (failedNotCancelled(e) && retryable);

/** How many entries a retention of `days` deletes now (the Mac's DictationHistory.wouldPrune): older than the period;
 *  under Don't keep (0) a take waiting for Retry still gets a day. A shorter period that deletes any asks first. */
export const wouldPrune = (entries: DictationEntry[], days: number, now = Date.now()): number => {
  const day = 86_400_000;
  return entries.filter((e) => {
    const cut = now - (days > 0 ? days : isFailed(e) && e.audio_path ? 1 : 0) * day;
    return Date.parse(e.t) < cut;
  }).length;
};

/** One paragraph: line breaks and runs of spaces become one space, so every row clamps the same way. */
export const preview = (s: string) => s.split(/\s+/).filter(Boolean).join(' ');

/** How it went in, when it didn't simply go in polished at the cursor: the row's chip, the detail's line. */
export function exception(e: DictationEntry): 'copied_raw' | 'copied' | 'fell_back' | null {
  const copied = e.insert === 'copied';
  if (copied && e.fell_back) return 'copied_raw';
  if (copied) return 'copied';
  if (e.fell_back) return 'fell_back';
  return null;
}

/** Search over the text (as it stands, typed, heard, polished), the app's name and the words used. */
export function matches(e: DictationEntry, q: string, appName: (e: DictationEntry) => string | null): boolean {
  const s = q.trim().toLowerCase();
  if (!s) return true;
  const hay = [finalText(e), e.text, e.raw, e.polished ?? '', appName(e) ?? '', ...(e.terms_applied ?? [])];
  return hay.some((h) => h.toLowerCase().includes(s));
}

/** The search's words, for marking them in the rows. */
export const queryTerms = (q: string) => q.toLowerCase().split(/\s+/).filter(Boolean);

/** `s` cut around the terms: [text, marked][] (case-insensitive). */
export function marked(s: string, terms: string[]): [string, boolean][] {
  if (!terms.length) return [[s, false]];
  const low = s.toLowerCase();
  const on = new Array<boolean>(s.length).fill(false);
  for (const t of terms) {
    for (let i = low.indexOf(t); i >= 0 && t; i = low.indexOf(t, i + t.length)) on.fill(true, i, i + t.length);
  }
  const out: [string, boolean][] = [];
  for (let i = 0; i < s.length; i++) {
    const last = out[out.length - 1];
    if (last && last[1] === on[i]) last[0] += s[i];
    else out.push([s[i], on[i]]);
  }
  return out;
}

const CJK = /[぀-ヿ㐀-䶿一-鿿가-힯豈-﫿]/u;

/** (CJK characters, other words) — a CJK character counts as one word. */
export function units(s: string): [number, number] {
  let cjk = 0;
  let words = 0;
  let inWord = false;
  for (const ch of s) {
    if (CJK.test(ch)) {
      cjk++;
      inWord = false;
      continue;
    }
    const letter = /[\p{L}\p{N}'’]/u.test(ch);
    if (letter && !inWord) words++;
    inWord = letter;
  }
  return [cjk, words];
}

/** Today's numbers: dictations, words, roughly the minutes saved over typing (~40 English words or ~50 Chinese
 *  characters a minute, minus the time spent talking). */
export function stats(entries: DictationEntry[]) {
  let cjk = 0;
  let latin = 0;
  let spoken = 0;
  for (const e of entries) {
    const [c, w] = units(e.text);
    cjk += c;
    latin += w;
    spoken += e.duration || 0;
  }
  return { count: entries.length, words: cjk + latin, savedMinutes: Math.floor(Math.max(0, latin / 40 + cjk / 50 - spoken / 60)) };
}

/** Local calendar day, "2026-11-02". */
export function dayKey(iso: string): string {
  const d = new Date(iso);
  return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`;
}

/** Newest day first, the rows in the order given. */
export function byDay(entries: DictationEntry[]): { day: string; rows: DictationEntry[] }[] {
  const out: { day: string; rows: DictationEntry[] }[] = [];
  for (const e of entries) {
    const k = dayKey(e.t);
    const last = out[out.length - 1];
    if (last?.day === k) last.rows.push(e);
    else out.push({ day: k, rows: [e] });
  }
  return out;
}

/** The names Windows apps go by (the history keeps the exe's name). */
const APP_NAMES: Record<string, string> = {
  chrome: 'Chrome', msedge: 'Microsoft Edge', firefox: 'Firefox', brave: 'Brave', opera: 'Opera', arc: 'Arc',
  winword: 'Word', excel: 'Excel', powerpnt: 'PowerPoint', outlook: 'Outlook', onenote: 'OneNote', olk: 'Outlook',
  'ms-teams': 'Teams', teams: 'Teams', explorer: 'File Explorer', notepad: 'Notepad', code: 'VS Code', cursor: 'Cursor',
  windowsterminal: 'Windows Terminal', cmd: 'Command Prompt', powershell: 'PowerShell', pwsh: 'PowerShell',
  slack: 'Slack', discord: 'Discord', notion: 'Notion', obsidian: 'Obsidian', wechat: 'WeChat', weixin: 'WeChat',
  feishu: 'Feishu', lark: 'Lark', dingtalk: 'DingTalk', qq: 'QQ', telegram: 'Telegram', whatsapp: 'WhatsApp',
  'blurt-desktop': 'Blurt', blurt: 'Blurt',
};
/** …as a Chinese Windows names them (older takes kept no name of their own) */
const APP_NAMES_ZH: Record<string, string> = {
  explorer: '文件资源管理器', notepad: '记事本', cmd: '命令提示符', windowsterminal: '终端', wechat: '微信', weixin: '微信',
  feishu: '飞书', dingtalk: '钉钉', wxwork: '企业微信', qq: 'QQ',
};

export function appName(e: { app?: string | null; bundle?: string | null; app_name?: unknown }): string | null {
  // the apps this page knows by name, in the page's language (Notepad in English, 记事本 in Chinese — the name kept at
  // the take is in the language Windows had then); else Windows' own name kept at the take (the exe's FileDescription)
  const raw = (e.app ?? e.bundle ?? '').replace(/\.exe$/i, '').trim();
  const k = raw.toLowerCase();
  const zh = i18n().locale.startsWith('zh');
  const known = k ? ((zh ? APP_NAMES_ZH[k] : undefined) ?? APP_NAMES[k]) : undefined;
  if (known) return known;
  if (typeof e.app_name === 'string' && e.app_name.trim()) return e.app_name.trim();
  if (!raw) return null;
  return raw.charAt(0).toUpperCase() + raw.slice(1);
}

// ---- what polish changed (DictationChanges): the words it left out struck through, the ones it added or respelled
// underlined; punctuation alone is not a change worth marking

export type Run = { op: 'same' | 'removed' | 'added'; text: string };

const TOKEN = /[぀-ヿ㐀-䶿一-鿿가-힯豈-﫿]|[\p{L}\p{N}'’_-]+|\s+|[^\s\p{L}\p{N}]/gu;
const isSpace = (t: string) => /^\s+$/.test(t);
const isPunct = (t: string) => /^[^\p{L}\p{N}]+$/u.test(t);

export function changes(heard: string, typed: string): Run[] {
  const a = (heard.match(TOKEN) ?? []).filter((t) => !isSpace(t));
  const all = typed.match(TOKEN) ?? [];
  const bi = all.map((t, i) => [t, i] as const).filter(([t]) => !isSpace(t));
  const b = bi.map(([t]) => t);
  const n = a.length;
  const m = b.length;
  if (n * m > 400_000) return [{ op: 'same', text: typed }];
  const eq = (x: string, y: string) => x === y || x.toLowerCase() === y.toLowerCase();
  // LCS over the tokens (a word only recased is the same word)
  const L = Array.from({ length: n + 1 }, () => new Uint16Array(m + 1));
  for (let i = n - 1; i >= 0; i--)
    for (let j = m - 1; j >= 0; j--) L[i][j] = eq(a[i], b[j]) ? L[i + 1][j + 1] + 1 : Math.max(L[i + 1][j], L[i][j + 1]);
  const out: Run[] = [];
  const push = (op: Run['op'], text: string) => {
    const last = out[out.length - 1];
    if (last?.op === op) last.text += text;
    else out.push({ op, text });
  };
  let lastB = -1;
  const emitB = (j: number, op: Run['op']) => {
    const at = bi[j][1];
    for (let k = lastB + 1; k < at; k++) push('same', all[k]);
    push(op === 'added' && isPunct(b[j]) ? 'same' : op, b[j]);
    lastB = at;
  };
  let i = 0;
  let j = 0;
  while (i < n || j < m) {
    if (i < n && j < m && eq(a[i], b[j])) {
      emitB(j, a[i] === b[j] ? 'same' : 'added'); // recased: changed, nothing left out
      i++;
      j++;
    } else if (i < n && (j >= m || L[i + 1][j] >= L[i][j + 1])) {
      // what was left out reads before what took its place, after the space that leads to it
      if (!isPunct(a[i])) {
        const until = j < m ? bi[j][1] : all.length;
        for (let k = lastB + 1; k < until; k++) push('same', all[k]);
        lastB = until - 1;
        push('removed', CJK.test(a[i]) ? a[i] : `${a[i]} `);
      }
      i++;
    } else {
      emitB(j, 'added');
      j++;
    }
  }
  for (let k = lastB + 1; k < all.length; k++) push('same', all[k]);
  return out;
}
