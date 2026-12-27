import { describe, expect, it } from 'vitest';
import type { AppStatus } from './api';
import { altKeySep, boundKeyName, boundKeyText, dictationKeyInline, dictationKeyNames, dictationKeyProse, spokenKeys } from './dictkey';
import { i18n, setLang } from './i18n';
import { setArguments, textIn } from './settings/catalog';

const status = (o: Partial<AppStatus>) => ({ platform: 'gnome', ...o }) as AppStatus;
const cfg = (key: string, secondary_key?: string) => ({ record: { dictation: { key, secondary_key } } });

describe('the key that dictates', () => {
  it('is the settings’ own where Blurt reads the keyboard', () => {
    expect(boundKeyName(status({ platform: 'win', dictation_keys: 'hook' }), {})).toBe('Right Ctrl');
    expect(boundKeyName(status({ dictation_keys: 'evdev' }), cfg('right_control'))).toBe('Right Ctrl');
    expect(boundKeyName(status({ dictation_keys: 'evdev' }), cfg('ctrl+Space'))).toBe('Ctrl+Space');
  });

  it('is GNOME’s shortcut where that is the key, whatever the settings say; none until it is bound', () => {
    expect(boundKeyName(status({ dictation_keys: 'portal', dictation_key: 'Menu' }), cfg('right_option'))).toBe('Menu');
    expect(boundKeyName(status({ dictation_keys: 'portal', dictation_key: null }), cfg('right_option'))).toBe('');
  });
});

describe('two keys that dictate', () => {
  const win = status({ platform: 'win', dictation_keys: 'hook' });
  const portal = status({ dictation_keys: 'portal', dictation_key: 'Menu' });
  const inLang = (l: string, f: () => void) => {
    const before = i18n().lang;
    setLang(l);
    try {
      f();
    } finally {
      setLang(before);
    }
  };

  it('are drawn side by side, never as one chord', () => {
    expect(boundKeyName(win, cfg('right_ctrl', 'fn'))).toBe('Right Ctrl / Fn');
    expect(boundKeyName(win, cfg('ctrl+Space', 'fn'))).toBe('Ctrl+Space / Fn');
    expect(boundKeyName(win, cfg('right_option', 'either_option'))).toBe('Right Alt'); // (the same key twice)
    expect(dictationKeyNames({ key: 'right_ctrl', secondary_key: 'fn' })).toEqual(['Right Ctrl', 'Fn']);
    expect(dictationKeyNames({ key: 'right_ctrl' })).toEqual(['Right Ctrl', null]);
    expect(boundKeyName(portal, cfg('right_ctrl', 'fn'))).toBe('Menu');
  });

  it('are both named in a sentence', () => {
    inLang('en', () => {
      expect(dictationKeyProse('right_ctrl', null)).toBe('Right Ctrl');
      expect(dictationKeyProse('either_option', null)).toBe('either Alt');
      expect(dictationKeyProse('right_ctrl', 'fn')).toBe('Right Ctrl or Fn');
      expect(dictationKeyProse('right_ctrl', 'either_option')).toBe('Right Ctrl or Alt');
      expect(dictationKeyProse('right_option', 'either_option')).toBe('Right Alt');
      expect(boundKeyText(win, cfg('fn', 'right_option'))).toBe('Fn or Right Alt');
      expect(dictationKeyInline({ key: 'right_ctrl', secondary_key: 'fn' })).toBe('the right Ctrl key or the Fn key');
      expect(boundKeyText(portal, cfg('right_ctrl', 'fn'))).toBe('Menu');
      expect(boundKeyText(status({ dictation_keys: 'portal', dictation_key: null }), {})).toBe('');
    });
    inLang('zh-Hans', () => {
      expect(dictationKeyProse('right_ctrl', null)).toBe('右 Ctrl');
      expect(dictationKeyProse('either_option', null)).toBe('任一 Alt');
      expect(dictationKeyProse('right_ctrl', 'fn')).toBe('右 Ctrl 或 Fn');
      expect(dictationKeyProse('fn', 'right_option')).toBe('Fn 或右 Alt');
      expect(boundKeyName(win, cfg('right_ctrl', 'fn'))).toBe('右 Ctrl / Fn');
      expect(boundKeyText(win, cfg('right_ctrl', 'either_option'))).toBe('右 Ctrl 或任一 Alt');
    });
  });

  it('are read out with a word between them', () => {
    inLang('en', () => {
      expect(altKeySep('Fn')).toBe(' or ');
      expect(spokenKeys('Right Ctrl / Fn')).toBe('Right Ctrl or Fn');
      expect(spokenKeys('Alt+Shift+A')).toBe('Alt+Shift+A');
      expect(spokenKeys('')).toBe('');
    });
    inLang('zh-Hans', () => {
      expect(spokenKeys('右 Ctrl / Fn')).toBe('右 Ctrl 或 Fn');
      expect(spokenKeys('Fn / 右 Alt')).toBe('Fn 或右 Alt');
    });
  });
});

describe('a line that names a shortcut', () => {
  it('has another to read when none is set', () => {
    setArguments((k) => (k === 'feature.dictation.what' ? 'speech.purpose.dictation.detail' : undefined));
    expect(textIn('feature.dictation.what', 'en')).toBe('Types what you say at the cursor.');
    setArguments((k) => (k === 'feature.dictation.what' ? { a: 'Menu' } : undefined));
    expect(textIn('feature.dictation.what', 'en')).toContain('Menu');
    setArguments(() => undefined);
  });
});
