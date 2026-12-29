// What a key drawn on a keycap plate says, as a Mac keyboard prints it (Leo 2026-11-22: "this
// command palette's icons are really bad and not even properly depicting the keys"): modifiers stay
// glyphs (⌘ ⌥ ⌃ ⇧), named keys are the lowercase words on the key (return, tab, esc, delete, space),
// anything else (letters, digits, arrows) as given. Every plated keycap goes through here, so a call
// site can pass "↩" or "⌘↩" and the cap reads "return" or "⌘ return". Plain menu-hint text keeps the
// macOS menu glyphs (⌘↩) and does not use this.

/** The modifier glyphs, in the order macOS writes them. */
export const KEYCAP_MODIFIERS = ["⌃", "⌥", "⇧", "⌘"] as const;

/** The word drawn between the two strokes of a chord (⌘J then S), as plain text, not a cap. */
export const KEYCAP_THEN = "then";

const NAMED: Record<string, string> = {
  "↩": "return",
  "↵": "return",
  "⏎": "return",
  "⌤": "return",
  return: "return",
  enter: "return",
  "⇥": "tab",
  tab: "tab",
  "⎋": "esc",
  esc: "esc",
  escape: "esc",
  "⌫": "delete",
  delete: "delete",
  backspace: "delete",
  "␣": "space",
  space: "space",
};

const MOD_CTRL = 0x2303;
const MOD_ALT = 0x2325;
const MOD_SHIFT = 0x21e7;
const MOD_CMD = 0x2318;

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

/** One key's legend: "↩" and "Enter" read "return", "⎋" and "Esc" read "esc", "⌘" stays "⌘". */
function namedLegend(key: string): string | undefined {
  const direct = NAMED[key];
  if (direct !== undefined) return direct;
  const len = key.length;
  if (len < 3 || len > 9 || key.charCodeAt(0) > 122) return undefined;
  return NAMED[key.toLowerCase()];
}

/** A combined key string split into one entry per key, each as its cap reads: "⌘↩" is
 * ["⌘", "return"], "⌥⌘2" is ["⌥", "⌘", "2"], "Esc" is ["esc"]. */
export function keycapKeys(combo: string): string[] {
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
  if (start < end) {
    const rest = start === 0 && end === combo.length ? combo : combo.slice(start, end);
    keys.push(namedLegend(rest) ?? rest);
  }
  return keys;
}

const LEGEND_CACHE_CAP = 256;
const legendCache = new Map<string, string>();

/** A key, or a combined key string, as one plate reads it: "↩" is "return", "⌘↩" is "⌘ return",
 * "⌘D" stays "⌘D" (a word gets a space after the modifiers, a glyph or letter does not). */
export function keycapLegend(key: string): string {
  const cached = legendCache.get(key);
  if (cached !== undefined) return cached;
  let start = 0;
  let end = key.length;
  while (start < end && isJsWhitespace(key.charCodeAt(start))) start += 1;
  while (end > start && isJsWhitespace(key.charCodeAt(end - 1))) end -= 1;
  let mods = "";
  let modCount = 0;
  let lastMod = "";
  while (start < end) {
    const glyph = modifierGlyph(key.charCodeAt(start));
    if (glyph === undefined) break;
    mods += glyph;
    lastMod = glyph;
    modCount += 1;
    start += 1;
    while (start < end && isJsWhitespace(key.charCodeAt(start))) start += 1;
  }
  let result: string;
  if (start < end) {
    const rest = start === 0 && end === key.length ? key : key.slice(start, end);
    const last = namedLegend(rest) ?? rest;
    if (modCount === 0) {
      result = last;
    } else {
      const word = last.length > 1;
      result = word ? `${mods} ${last}` : `${mods}${last}`;
    }
  } else if (modCount === 0) {
    result = key;
  } else if (modCount === 1) {
    result = lastMod;
  } else {
    result = mods;
  }
  if (legendCache.size >= LEGEND_CACHE_CAP) {
    const oldest = legendCache.keys().next().value;
    if (oldest !== undefined) legendCache.delete(oldest);
  }
  legendCache.set(key, result);
  return result;
}

/** A keycaps array (one entry per key, as native sends) split into its strokes: a stroke ends at
 * its first key that is not a modifier, so ["⌘", "J", "S"] is [["⌘", "J"], ["S"]], drawn as
 * ⌘ J, then, S. Each key is its cap's legend. */
export function keycapStrokes(caps: readonly string[]): string[][] {
  const strokes: string[][] = [];
  let stroke: string[] = [];
  for (let i = 0; i < caps.length; i += 1) {
    const cap = caps[i]!;
    if (isModifier(cap)) {
      stroke.push(cap);
    } else {
      stroke.push(keycapLegend(cap));
      strokes.push(stroke);
      stroke = [];
    }
  }
  if (stroke.length > 0) strokes.push(stroke);
  return strokes;
}
