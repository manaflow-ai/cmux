import { expect, test } from "bun:test";
import { rawBlursInCss, rawBlursInScript, rawNativeGlass } from "../scripts/check-glass-levels";
import { cssKeyHintFindings, keyHintFindings } from "../scripts/check-key-hints";

test("check-key-hints fast-skip preserves escapes, .ts DOM text assignments, and CSS selectors", () => {
  expect(
    keyHintFindings("feat/Clean.tsx", String.raw`export const Clean = () => <span>{"\u0000Save"}</span>;`),
  ).toEqual([]);
  // Plain .ts file with modifier glyph in data/comment (no textContent/innerText) is clean.
  expect(keyHintFindings("feat/shortcuts.ts", 'export const LABEL = "⌘K";')).toEqual([]);
  // Plain .ts file assigning a modifier glyph to textContent/innerText must still be caught.
  expect(
    keyHintFindings("feat/dom.ts", 'export const f = (el: HTMLElement) => { el.textContent = "⌘K"; };'),
  ).toHaveLength(1);
  expect(
    keyHintFindings("feat/dom2.ts", 'export const f = (el: HTMLElement) => { el.innerText = "⌥P"; };'),
  ).toHaveLength(1);
  // Raw escape sequences (`\x6bbd` = "kbd", `\u2318` = "⌘", `textCont\u0065nt`) must not be skipped.
  expect(
    keyHintFindings("feat/Esc.tsx", String.raw`export const f = (d: Document) => d.createElement("\x6bbd");`),
  ).toHaveLength(1);
  expect(keyHintFindings("feat/Mod.tsx", String.raw`export const Mod = () => <span>{"\u2318K"}</span>;`)).toHaveLength(
    1,
  );
  expect(
    keyHintFindings(
      "feat/EscTs.ts",
      String.raw`export const f = (el: HTMLElement) => { el.textCont\u0065nt = "⌘K"; };`,
    ),
  ).toHaveLength(1);
  expect(cssKeyHintFindings("feat/clean.css", ".card { color: red; }")).toEqual([]);
  expect(cssKeyHintFindings("feat/bad.css", ".card kbd { padding: 2px; }")).toHaveLength(1);
});

test("check-glass-levels fast-skip preserves multi-line css, script backdropFilter, and Swift glass", () => {
  expect(rawBlursInCss(".a { color: red; }", "a.css")).toEqual([]);
  expect(rawBlursInCss(".a {\n  color: red;\n  backdrop-filter: blur(12px);\n}", "a.css")).toEqual([
    "a.css:3: backdrop-filter: blur(12px)",
  ]);
  expect(rawBlursInScript("const x = 1;", "a.ts")).toEqual([]);
  expect(rawBlursInScript('const s = { backdropFilter: "blur(10px)" };', "a.ts")).toHaveLength(1);
  expect(rawNativeGlass("struct Plain {}", "Plain.swift")).toEqual([]);
  expect(rawNativeGlass("let v = NSVisualEffectView()", "Bad.swift")).toHaveLength(1);
});
