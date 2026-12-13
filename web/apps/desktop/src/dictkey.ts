// The dictation keys and the key that cancels (record.dictation.key / secondary_key / cancel_key): their names. What is
// stored and how it is read: dictation.ts; the engine reads the same values (src-tauri dictation/prefs.rs, trigger.rs): a
// modifier by its name, or a combination or an F-key as record.hotkeys writes them ("ctrl+Space", "F5").
import { isCombo, normDictationKey, normSecondaryDictationKey, type DictationPrimary } from './dictation';
import { lang, S } from './settings/kit';
import { comboLabel } from './util';

type Dict = { key?: unknown; secondary_key?: unknown; cancel_key?: unknown };

export const CANCELS = { esc: 'Esc', ctrl_esc: 'Ctrl+Esc', shift_esc: 'Shift+Esc' } as const;

export const cancelKey = (d: Dict): string => ((d.cancel_key as string) in CANCELS || isCombo(d.cancel_key) ? (d.cancel_key as string) : 'esc');
export const cancelKeyName = (d: Dict) => CANCELS[cancelKey(d) as keyof typeof CANCELS] ?? comboLabel(cancelKey(d));

/** "Right Alt", "Right Ctrl", "Ctrl+Space" */
export const keyName = (key: DictationPrimary) => (isCombo(key) ? comboLabel(key) : S(`dictation.key.${key}`));

/** A key's name as one of two in a sentence ("Right Ctrl or Fn"). */
export const pairName = (key: DictationPrimary, form: 'pair_short' | 'pair_inline') =>
  isCombo(key) ? (lang() === 'zh-Hans' ? ' ' : '') + comboLabel(key) : S(`dictation.key.${key}.${form}`);

/** The key inside a sentence: "the right Alt key", "Ctrl+Space", "the right Ctrl key or the Fn key" */
export const dictationKeyInline = (d: Dict) => {
  const k = normDictationKey(d.key);
  const second = normSecondaryDictationKey(d.secondary_key, k);
  if (second) return S('dictation.key.pair.inline', pairName(k, 'pair_inline'), pairName(second, 'pair_inline'));
  return isCombo(k) ? S('dictation.key.custom.inline', comboLabel(k)) : S(`dictation.key.${k}.inline`);
};
