// The dictation keys and the key that cancels (record.dictation.key / secondary_key / cancel_key): their names. What is
// stored and how it is read: dictation.ts; the engine reads the same values (src-tauri dictation/prefs.rs, trigger.rs): a
// modifier by its name, or a combination or an F-key as record.hotkeys writes them ("ctrl+Space", "F5").
import { ALT_SEP } from '@blurt/ui/key';
import { builds, type AppStatus } from './api';
import { isCombo, normDictationKey, normSecondaryDictationKey, type DictationKeyId, type DictationPrimary } from './dictation';
import { lang, S } from './settings/kit';
import { comboLabel } from './util';

type Dict = { key?: unknown; secondary_key?: unknown; cancel_key?: unknown };

export const CANCELS = { esc: 'Esc', ctrl_esc: 'Ctrl+Esc', shift_esc: 'Shift+Esc' } as const;

export const cancelKey = (d: Dict): string => ((d.cancel_key as string) in CANCELS || isCombo(d.cancel_key) ? (d.cancel_key as string) : 'esc');
export const cancelKeyName = (d: Dict) => CANCELS[cancelKey(d) as keyof typeof CANCELS] ?? comboLabel(cancelKey(d));

/** "Right Alt", "Right Ctrl", "Ctrl+Space" */
export const keyName = (key: DictationPrimary) => (isCombo(key) ? comboLabel(key) : S(`dictation.key.${key}`));

/** What stands on the drawn key. */
const cap = (key: DictationPrimary) => (key === 'either_option' ? S('dictation.key.either_option.cap') : keyName(key));

/** A key's name as one of two in a sentence ("Right Ctrl or Fn"). */
export const pairName = (key: DictationPrimary, form: 'pair_short' | 'pair_inline') =>
  isCombo(key) ? (lang() === 'zh-Hans' ? ' ' : '') + comboLabel(key) : S(`dictation.key.${key}.${form}`);

const both = (d: Dict | null | undefined) => {
  const primary = normDictationKey(d?.key);
  return { primary, secondary: normSecondaryDictationKey(d?.secondary_key, primary) };
};

/** The settings' keys as <Keys> draws them: "Right Ctrl", "Ctrl+Space", or two that each do ("Right Ctrl / Fn"). */
export const dictationKeyName = (d: Dict): string => {
  const { primary, secondary } = both(d);
  return secondary ? cap(primary) + ALT_SEP + cap(secondary) : cap(primary);
};
/** Each of the two by itself; null: no second one. */
export const dictationKeyNames = (d: Dict): [string, string | null] => {
  const { primary, secondary } = both(d);
  return [cap(primary), secondary && cap(secondary)];
};

/** Their short name in a sentence: "Right Ctrl", "either Alt", "Right Ctrl or Fn" / "右 Ctrl 或 Fn". */
export function dictationKeyProse(primary: DictationPrimary, secondary: DictationKeyId | null): string {
  const second = normSecondaryDictationKey(secondary, primary);
  if (!second) return primary === 'either_option' ? S('dictation.key.either_option.short') : cap(primary);
  return S('dictation.key.pair.short', pairName(primary, 'pair_short'), pairName(second, 'pair_short')).trim();
}

/** The key that dictates here, as <Keys> draws it: the settings' own (both, when there are two), or on Linux without
 *  /dev/input the shortcut GNOME bound, whatever the settings say. "" while GNOME has none: no sentence names a key then.
 *  (GNOME binds after the launch: read app_status again on hotkeys://changed.) */
export const boundKeyName = (status: AppStatus, cfg: Record<string, any> | null | undefined): string =>
  builds(status).portalKey ?? dictationKeyName(cfg?.record?.dictation ?? {});

/** The same in a sentence ("Right Ctrl or Fn"). */
export const boundKeyText = (status: AppStatus, cfg: Record<string, any> | null | undefined): string => {
  const { primary, secondary } = both(cfg?.record?.dictation);
  return builds(status).portalKey ?? dictationKeyProse(primary, secondary);
};

/** What a screen reader says between two keys that each do (" or "; " 或" / " 或 " by what follows). */
export function altKeySep(next: string): string {
  if (lang() !== 'zh-Hans') return ' or ';
  return /^[A-Za-z0-9]/.test(next.trimStart()) ? ' 或 ' : ' 或';
}
/** A label as it is read out: "Right Ctrl / Fn" → "Right Ctrl or Fn". */
export const spokenKeys = (label: string) => label.split(ALT_SEP).reduce((a, b) => a + altKeySep(b) + b);

/** The key inside a sentence: "the right Alt key", "Ctrl+Space", "the right Ctrl key or the Fn key" */
export const dictationKeyInline = (d: Dict) => {
  const k = normDictationKey(d.key);
  const second = normSecondaryDictationKey(d.secondary_key, k);
  if (second) return S('dictation.key.pair.inline', pairName(k, 'pair_inline'), pairName(second, 'pair_inline'));
  return isCombo(k) ? S('dictation.key.custom.inline', comboLabel(k)) : S(`dictation.key.${k}.inline`);
};
