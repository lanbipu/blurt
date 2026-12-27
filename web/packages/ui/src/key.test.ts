import { describe, expect, it } from "vitest";
import { alternativesOf, keysHtml, keysOf, keyTone, keyTones } from "./key";

describe("a shortcut as keys", () => {
  it("is one key each", () => {
    expect(keysOf("Alt+Shift+A")).toEqual(["Alt", "Shift", "A"]);
    expect(keysOf("Right Alt")).toEqual(["Right Alt"]);
    expect(keysOf(" Ctrl + , ")).toEqual(["Ctrl", ","]);
    expect(keysOf("Ctrl++")).toEqual(["Ctrl", "+"]);
    expect(keysOf("+")).toEqual(["+"]);
    expect(keysOf("⌘⇧⏎")).toEqual(["⌘", "⇧", "⏎"]);
    expect(keysOf("")).toEqual([]);
  });
  it("colours the key, never its modifiers", () => {
    expect(keyTones(["Alt", "Shift", "R"], keyTone("record"))).toEqual(["plain", "plain", "coral"]);
    expect(keyTones(["Right Alt"], keyTone("dictation"))).toEqual(["mint"]);
    expect(keyTone("snap")).toBe("plain");
  });
  it("keeps two that each do apart, each the key itself", () => {
    expect(alternativesOf("Right Ctrl / Fn")).toEqual(["Right Ctrl", "Fn"]);
    expect(alternativesOf("Ctrl+/")).toEqual(["Ctrl+/"]);
    expect(alternativesOf("/")).toEqual(["/"]);
    expect(keysHtml("Ctrl+Space / Fn", "mint")).toBe(
      '<span class="keycaps"><kbd>Ctrl</kbd><kbd data-tone="mint">Space</kbd><span class="key-or">/</span><kbd data-tone="mint">Fn</kbd></span>',
    );
  });
  it("is escaped as HTML", () => {
    expect(keysHtml("Alt+<", "coral")).toBe('<span class="keycaps"><kbd>Alt</kbd><kbd data-tone="coral">&lt;</kbd></span>');
  });
});
