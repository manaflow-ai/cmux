// The rows of a font family picker (FontPicker): the default ("Ghostty Config", "Terminal Font")
// first, then the fonts picked lately, then every other installed family whose name has the typed
// text. Recent fonts are the host's list (ready().domains.recent_fonts, newest first; the palette's
// Change Font… shares it), so switching back and forth is one step. Kept apart from the component
// so the order is tested without a DOM.
import { matchesQuery } from "./themePickerModel";

/** The row value of the default choice; no family name can start with a NUL. */
export const DEFAULT_FONT_ROW = "\u0000default";

/** How many recent fonts the list shows (the host keeps the same number). */
export const RECENT_FONT_LIMIT = 6;

export type FontRowsInput = {
  names: readonly string[];
  recent: readonly string[];
  query: string;
};

export type FontRows = {
  rows: string[];
  /** The rows listed as recent: they show the Recent tag. */
  recent: ReadonlySet<string>;
};

const FONT_QUOTE_RE = /["\\]/g;

function cleanFontName(name: string): string {
  return name.includes('"') || name.includes("\\") ? name.replace(FONT_QUOTE_RE, "") : name;
}

/** The picker's rows in order. Recent fonts no longer installed are left out; the default shows
 * only while nothing is typed. */
export function fontRows({ names, recent, query }: FontRowsInput): FontRows {
  const installed = new Set(names);
  const recentSet = new Set<string>();
  const rows: string[] = [];
  const emptyQuery = query.trim() === "";
  if (emptyQuery) rows.push(DEFAULT_FONT_ROW);
  let recentCount = 0;
  for (let i = 0; i < recent.length && recentCount < RECENT_FONT_LIMIT; i += 1) {
    const name = recent[i]!;
    if (!installed.has(name)) continue;
    recentCount += 1;
    recentSet.add(name);
    if (emptyQuery || matchesQuery(name, query)) rows.push(name);
  }
  for (let i = 0; i < names.length; i += 1) {
    const name = names[i]!;
    if (!recentSet.has(name) && (emptyQuery || matchesQuery(name, query))) rows.push(name);
  }
  return { rows, recent: recentSet };
}

/** `recent` after picking `name`: it moves to the front, the list keeps its limit. */
export function recentAfterPick(recent: readonly string[], name: string): string[] {
  const out: string[] = [name];
  for (let i = 0; i < recent.length && out.length < RECENT_FONT_LIMIT; i += 1) {
    const other = recent[i]!;
    if (other !== name) out.push(other);
  }
  return out;
}

/** The CSS font stack that draws `name` in its own face (a fixed-pitch fallback). */
export function fontFace(name: string): string {
  return `"${cleanFontName(name)}", monospace`;
}

/** The App Font's stack for `name`: its own face, then the system face cmux's interface draws in
 * (the stack WebTheme.appFontStack sends every page), so a missing face falls back to the system
 * font, not to a fixed-pitch one. */
export function uiFontFace(name: string): string {
  return `"${cleanFontName(name)}", -apple-system, BlinkMacSystemFont, system-ui, sans-serif`;
}

/** The validation of the App Font row (`appearance.appFont`): any installed family. */
export const UI_FONT_VALIDATION = "domain:ui_font_family";
