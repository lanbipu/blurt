import { describe, expect, it } from 'vitest';
import type { DictationEntry } from './api';
import { appName, byDay, CANCELLED_REASON, changes, DICTATION_KEYS, differs, exception, failedNotCancelled, marked, matches, normDictationKey, onHome, preview, ranPolish, stats, units, wouldPrune } from './dictation';
import EN from './locales/en.json';
import ZH from './locales/zh-Hans.json';
import { checkCatalogs } from '@blurt/i18n';

const e = (o: Partial<DictationEntry>): DictationEntry => ({
  id: 'd-1', t: '2026-11-02T10:00:00+08:00', app: 'chrome', bundle: 'chrome.exe', duration: 3, raw: 'um hello', polished: 'Hello.',
  text: 'Hello.', model: 'm', fell_back: false, reason: null, insert: 'pasted', audio: null, ...o,
});

describe('dictation page rules', () => {
  it('says how a take went in, one fact', () => {
    expect(exception(e({}))).toBeNull();
    expect(exception(e({ insert: 'copied' }))).toBe('copied');
    expect(exception(e({ insert: 'copied', fell_back: true }))).toBe('copied_raw');
    expect(exception(e({ fell_back: true }))).toBe('fell_back');
  });

  it('a failed take is one the user did not cancel, and Home lists it while it can be retried', () => {
    const failed = e({ raw: '', polished: null, text: '', reason: 'asr_failed:timeout', insert: 'none', audio: 'audio/d-1.wav' });
    const cancelled = e({ ...failed, reason: CANCELLED_REASON });
    expect(failedNotCancelled(failed)).toBe(true);
    expect(failedNotCancelled(e({ ...failed, reason: 'asr_failed:interrupted' }))).toBe(true);
    expect(failedNotCancelled(cancelled)).toBe(false);
    expect(failedNotCancelled(e({}))).toBe(false);
    expect(onHome(e({}), false)).toBe(true);
    expect(onHome(failed, true)).toBe(true);
    // its recording gone, or no Retry on this system
    expect(onHome(failed, false)).toBe(false);
    // a cancelled take was meant: never on Home
    expect(onHome(cancelled, true)).toBe(false);
    expect(onHome(e({ text: '  ', raw: '' }), true)).toBe(false);
  });

  it('names Windows apps by what people call them', () => {
    expect(appName(e({ app: 'WINWORD' }))).toBe('Word');
    expect(appName(e({ app: 'chrome' }))).toBe('Chrome');
    expect(appName(e({ app: 'myapp' }))).toBe('Myapp');
    expect(appName(e({ app: null, bundle: null }))).toBeNull();
  });

  it('searches the text as it stands, what was heard and the app', () => {
    const x = e({ corrected: 'Hello there.' });
    expect(matches(x, 'there', appName)).toBe(true);
    expect(matches(x, 'um', appName)).toBe(true);
    expect(matches(x, 'chrome', appName)).toBe(true);
    expect(matches(x, 'slack', appName)).toBe(false);
  });

  it('marks the search words', () => {
    expect(marked('Hello hello', ['hel'])).toEqual([['Hel', true], ['lo ', false], ['hel', true], ['lo', false]]);
  });

  it('counts a CJK character as a word and the minutes saved', () => {
    expect(units('记得问 the design')).toEqual([3, 2]);
    expect(stats([e({ text: 'word '.repeat(80), duration: 30 })]).savedMinutes).toBe(1);
  });

  it('groups by local day, newest first', () => {
    const g = byDay([e({ id: 'a', t: '2026-11-02T10:00:00' }), e({ id: 'b', t: '2026-11-02T08:00:00' }), e({ id: 'c', t: '2026-11-01T22:00:00' })]);
    expect(g.map((x) => x.rows.map((r) => r.id))).toEqual([['a', 'b'], ['c']]);
  });

  it('marks what polish left out and added, never punctuation alone', () => {
    const r = changes('um can you push the release', 'Can you push the release?');
    expect(r.filter((x) => x.op === 'removed').map((x) => x.text.trim())).toEqual(['um']);
    expect(r.filter((x) => x.op === 'added').map((x) => x.text)).toEqual(['Can']);
    expect(r.map((x) => (x.op === 'removed' ? '' : x.text)).join('')).toBe('Can you push the release?');
    expect(changes('hello big world', 'hello world').map((x) => x.text).join('')).toBe('hello big world');
    expect(changes('那个结算按钮', '结算按钮。').filter((x) => x.op === 'removed').map((x) => x.text)).toEqual(['那个']);
  });

  it('keeps a list typed on several lines as one paragraph in the row', () => {
    expect(preview('Three things:\n1. A\n2. B')).toBe('Three things: 1. A 2. B');
  });

  it('treats single-call cloud_structure_light entries with model set as polished', () => {
    const same = e({ raw: '报告一下进度。', polished: null, text: '报告一下进度。', model: 'deepseek:deepseek-flash' });
    const edited = e({ raw: '呃，报告一下进度。', polished: null, text: '报告一下进度。', model: 'deepseek:deepseek-flash' });
    const unpolishedFitted = e({ raw: 'G O S E P H I N E。', polished: null, text: ' G O S E P H I N E。', model: null });
    const fellBack = e({ raw: 'um hi', polished: 'Hi.', text: ' um hi', model: 'deepseek:deepseek-flash', fell_back: true, reason: 'timeout' });
    expect(ranPolish(same)).toBe(true);
    expect(differs(same)).toBe(false);
    expect(ranPolish(edited)).toBe(true);
    expect(differs(edited)).toBe(true);
    expect(ranPolish(unpolishedFitted)).toBe(false);
    expect(differs(unpolishedFitted)).toBe(false);
    expect(ranPolish(fellBack)).toBe(false);
    expect(differs(fellBack)).toBe(false);
  });

  it('has every dictation_page string in both languages', () => {
    const pick = (c: Record<string, string>) => Object.fromEntries(Object.entries(c).filter(([k]) => k.startsWith('dictation_page.')));
    expect(checkCatalogs(pick(EN), pick(ZH))).toEqual([]);
  });
});

describe('wouldPrune', () => {
  it('counts what a shorter retention deletes, so it can ask first', () => {
    const now = Date.parse('2026-11-21T12:00:00Z');
    const ago = (d: number) => new Date(now - d * 86_400_000).toISOString();
    const es = [e({ id: 'a', t: ago(0.1) }), e({ id: 'b', t: ago(10) }), e({ id: 'c', t: ago(20) })];
    expect(wouldPrune(es, 30, now)).toBe(0);
    expect(wouldPrune(es, 7, now)).toBe(2);
    expect(wouldPrune(es, 0, now)).toBe(3);
    // Don't keep: a take waiting for Retry still gets a day
    const retry = e({ id: 'r', t: ago(0.5), text: '', reason: 'asr_failed:timeout', audio_path: '/x.wav' });
    expect(wouldPrune([retry], 0, now)).toBe(0);
  });
});

describe('dictation key normalisation', () => {
  it('defaults to right_ctrl and recognises fn and Alt choices', () => {
    expect(DICTATION_KEYS).toEqual(['right_ctrl', 'fn', 'right_option', 'either_option']);
    expect(normDictationKey(undefined)).toBe('right_ctrl');
    expect(normDictationKey('')).toBe('right_ctrl');
    expect(normDictationKey('right_ctrl')).toBe('right_ctrl');
    expect(normDictationKey('right_control')).toBe('right_ctrl');
    expect(normDictationKey('fn')).toBe('fn');
    expect(normDictationKey('right_option')).toBe('right_option');
    expect(normDictationKey('right_alt')).toBe('right_option');
    expect(normDictationKey('either_option')).toBe('either_option');
    expect(normDictationKey('either_alt')).toBe('either_option');
  });
});
