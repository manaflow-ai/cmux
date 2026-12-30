// The one key hint: how every shortcut in the web UI is drawn (tooltips, menus, the command palette,
// buttons, cards). Leo 2026-11-22, on a tooltip's "^⌘M" plate: "such a nonsense long hover and a
// nonsense looking command icon. what are we styling our key input hints as? go
// pick the best and centralize our stuff."
//
// The look is macOS's menu shortcut column: the keys as plain text in the host's secondary ink, the
// UI font at the caption size and regular weight, no plate (keyHint.css; the looks considered are in
// the gallery, `ui.key-hint`). The legends are keycapLegend's: modifiers as glyphs (⌃ ⌥ ⇧ ⌘), named
// keys as the word on the key (return, tab, esc, delete), a chord as "⌘J then S".
//
// React draws it with <KeyHint> (KeyHint.tsx); DOM code (ui/titleTooltips.ts, the UI pointer overlay)
// with keyHintElement. Both make the same markup from keyHintStrokes, so the two paths cannot drift:
//
//   <kbd class="ui-key-hint" data-keys="⌃⌘M"><span class="ui-key-hint-key">⌃</span>…</kbd>
//
// scripts/check-key-hints.ts refuses a <kbd>, a keycap class or a run of modifier glyphs drawn
// anywhere else.
import "./keyHint.css";
import { KEYCAP_THEN, keycapKeys, keycapLegend, keycapStrokes } from "./keycapLegend";

/** A shortcut as a call site has it: one combined string ("⌃⌘M", "⌘↩", "Esc") or the keycaps array
 * native sends, one entry per key (["⌘", "J", "S"] is the chord ⌘J then S). */
export type KeyHintKeys = string | readonly string[];

/** The class of the hint's root; a host places it, never restyles it. */
export const KEY_HINT_CLASS = "ui-key-hint";

const MOD_CTRL = 0x2303;
const MOD_ALT = 0x2325;
const MOD_SHIFT = 0x21e7;
const MOD_CMD = 0x2318;
const WORD_RE = /\p{L}{2}/u;

function modifierGlyph(code: number): string | undefined {
  if (code === MOD_CMD) return "⌘";
  if (code === MOD_SHIFT) return "⇧";
  if (code === MOD_ALT) return "⌥";
  if (code === MOD_CTRL) return "⌃";
  return undefined;
}

function isModifier(key: string): boolean {
  if (key.length !== 1) return false;
  const code = key.charCodeAt(0);
  return code === MOD_CMD || code === MOD_SHIFT || code === MOD_ALT || code === MOD_CTRL;
}

function isJsWhitespace(code: number): boolean {
  if (code === 0x20) return true;
  if (code > 0x20) {
    if (code < 0x00a0) return false;
    return (
      code === 0x00a0 ||
      code === 0xfeff ||
      (code >= 0x2000 && code <= 0x200a) ||
      code === 0x2028 ||
      code === 0x2029 ||
      code === 0x202f ||
      code === 0x205f ||
      code === 0x3000 ||
      code === 0x1680
    );
  }
  return code >= 0x09 && code <= 0x0d;
}

function symbolKeys(combo: string): string[] {
  const keys: string[] = [];
  let start = 0;
  let end = combo.length;
  while (start < end && isJsWhitespace(combo.charCodeAt(start))) start += 1;
  while (end > start && isJsWhitespace(combo.charCodeAt(end - 1))) end -= 1;
  while (start < end) {
    const glyph = modifierGlyph(combo.charCodeAt(start));
    if (glyph === undefined) break;
    keys.push(glyph);
    start += 1;
    while (start < end && isJsWhitespace(combo.charCodeAt(start))) start += 1;
  }
  if (start < end) keys.push(start === 0 && end === combo.length ? combo : combo.slice(start, end));
  return keys;
}

function symbolStrokes(caps: readonly string[]): string[][] {
  const strokes: string[][] = [];
  let stroke: string[] = [];
  for (let i = 0; i < caps.length; i += 1) {
    const cap = caps[i]!;
    stroke.push(cap);
    if (!isModifier(cap)) {
      strokes.push(stroke);
      stroke = [];
    }
  }
  if (stroke.length > 0) strokes.push(stroke);
  return strokes;
}

/** The shortcut split into strokes, each a list of its keys' legends: "⌘↩" is [["⌘", "return"]],
 * ["⌘", "J", "S"] is [["⌘", "J"], ["S"]]. With `symbols`, named keys stay as given ("⌘↩" is [["⌘", "↩"]]). */
export function keyHintStrokes(keys: KeyHintKeys, symbols = false): string[][] {
  if (typeof keys === "string") {
    const stroke = symbols ? symbolKeys(keys) : keycapKeys(keys);
    return stroke.length ? [stroke] : [];
  }
  return symbols ? symbolStrokes(keys) : keycapStrokes(keys);
}

/** The raw shortcut, for `data-keys` (what a native host or a test reads back). */
export function keyHintSource(keys: KeyHintKeys): string {
  return typeof keys === "string" ? keys : keys.join("");
}

/** A key's legend is a word ("return", "esc") rather than a glyph or a letter: it gets a space before it. */
export function keyHintIsWord(key: string): boolean {
  const len = key.length;
  if (len <= 1) return false;
  let prevLetter = false;
  for (let i = 0; i < len; i += 1) {
    const c = key.charCodeAt(i);
    if (c >= 0x80) return WORD_RE.test(key);
    if (((c | 32) - 97) >>> 0 <= 25) {
      if (prevLetter) return true;
      prevLetter = true;
    } else {
      prevLetter = false;
    }
  }
  return false;
}

/** The pieces in order, as both renderers draw them. */
export type KeyHintPart = { kind: "key"; text: string; word: boolean } | { kind: "then"; text: string };

export function keyHintParts(keys: KeyHintKeys, symbols = false): KeyHintPart[] {
  const parts: KeyHintPart[] = [];
  if (typeof keys === "string") {
    let start = 0;
    let end = keys.length;
    while (start < end && isJsWhitespace(keys.charCodeAt(start))) start += 1;
    while (end > start && isJsWhitespace(keys.charCodeAt(end - 1))) end -= 1;
    while (start < end) {
      const glyph = modifierGlyph(keys.charCodeAt(start));
      if (glyph === undefined) break;
      parts.push({ kind: "key", text: glyph, word: false });
      start += 1;
      while (start < end && isJsWhitespace(keys.charCodeAt(start))) start += 1;
    }
    if (start < end) {
      const rest = start === 0 && end === keys.length ? keys : keys.slice(start, end);
      const text = symbols ? rest : keycapLegend(rest);
      parts.push({ kind: "key", text, word: keyHintIsWord(text) });
    }
    return parts;
  }
  let needThen = false;
  for (let i = 0; i < keys.length; i += 1) {
    const cap = keys[i]!;
    if (needThen) {
      parts.push({ kind: "then", text: KEYCAP_THEN });
      needThen = false;
    }
    if (isModifier(cap)) {
      parts.push({ kind: "key", text: cap, word: false });
    } else {
      const text = symbols ? cap : keycapLegend(cap);
      parts.push({ kind: "key", text, word: keyHintIsWord(text) });
      needThen = true;
    }
  }
  return parts;
}

/** The hint as DOM, for code that builds nodes by hand (the title tooltips). Same markup and class as
 * <KeyHint>. */
export function keyHintElement(doc: Document, keys: KeyHintKeys, className?: string): HTMLElement {
  const root = doc.createElement("kbd");
  root.className = className ? `${KEY_HINT_CLASS} ${className}` : KEY_HINT_CLASS;
  root.setAttribute("data-keys", keyHintSource(keys));
  for (const part of keyHintParts(keys)) {
    const node = doc.createElement("span");
    if (part.kind === "then") node.className = "ui-key-hint-then";
    else {
      node.className = "ui-key-hint-key";
      if (part.word) node.setAttribute("data-word", "");
    }
    node.textContent = part.text;
    root.append(node);
  }
  return root;
}
