import { createContext, useContext } from "react";
import { experimentArm } from "../../experiments/experiment";
import { shortcutKeycaps, type ShortcutKeycapLook } from "./shortcutKeycaps.experiment";

/// Modifier glyphs as the host draws them (Shortcut+Display.swift modifierGlyphs), with their
/// `aria-keyshortcuts` names.
const MODIFIERS: Readonly<Record<string, string>> = { "⌃": "Control", "⌥": "Alt", "⇧": "Shift", "⌘": "Meta" };

/// Key glyphs the host draws for non-printing keys (Shortcut+Display.swift keyGlyph), as
/// `aria-keyshortcuts` key names.
const KEY_NAMES: Readonly<Record<string, string>> = {
  "↑": "ArrowUp",
  "↓": "ArrowDown",
  "←": "ArrowLeft",
  "→": "ArrowRight",
  "↩": "Enter",
  "⇥": "Tab",
  "⎋": "Escape",
  "⌫": "Backspace",
};

/// A shortcut's display string as one cap per key, in order: "⇧⌘P" is ["⇧", "⌘", "P"]. A chord
/// ("⌘K ⌘S") keeps its strokes apart, so the result is one list of caps per stroke. The key after
/// the modifiers stays whole ("F12", "Space").
const isWs = (code: number) => code <= 32 || code === 160 || code === 0xfeff || (code >= 0x2000 && code <= 0x200a);

export function splitShortcutKeycaps(display: string | undefined): string[][] {
  if (!display) return [];
  const out: string[][] = [];
  const len = display.length;
  let pos = 0;
  while (pos < len) {
    while (pos < len && isWs(display.charCodeAt(pos))) pos += 1;
    if (pos >= len) break;
    let end = pos + 1;
    while (end < len && !isWs(display.charCodeAt(end))) end += 1;
    const caps: string[] = [];
    let i = pos;
    while (i < end) {
      const ch = display[i]!;
      if (Object.prototype.hasOwnProperty.call(MODIFIERS, ch)) {
        caps.push(ch);
        i += 1;
      } else {
        break;
      }
    }
    if (i < end) caps.push(display.slice(i, end));
    out.push(caps);
    pos = end + 1;
  }
  return out;
}

/// The display string in `aria-keyshortcuts` syntax: "⇧⌘P" is "Shift+Meta+P", a chord's strokes
/// joined by a space. Undefined when there is no shortcut.
export function ariaKeyshortcuts(display: string | undefined): string | undefined {
  const strokes = splitShortcutKeycaps(display);
  if (strokes.length === 0) return undefined;
  let out = "";
  for (let i = 0; i < strokes.length; i += 1) {
    if (i > 0) out += " ";
    const caps = strokes[i]!;
    for (let j = 0; j < caps.length; j += 1) {
      if (j > 0) out += "+";
      const cap = caps[j]!;
      out += MODIFIERS[cap] ?? KEY_NAMES[cap] ?? cap;
    }
  }
  return out;
}

/// The gallery pins a look here; the app leaves it unset and reads the experiment.
export const ShortcutKeycapLookContext = createContext<ShortcutKeycapLook | undefined>(undefined);

/// The keycap look buttons draw now: the gallery's pin, else the experiment's arm (off by default).
export function useShortcutKeycapLook(): ShortcutKeycapLook {
  return useContext(ShortcutKeycapLookContext) ?? experimentArm(shortcutKeycaps);
}
