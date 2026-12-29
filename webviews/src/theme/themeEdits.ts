// Per-token color edits to themes (appearance.themeEdits, cx-wqn5): `{"<theme>/<token>": "#rrggbb"}`,
// the same keys and tokens as the app's ThemeEditsSetting. Edits derive "Rose Pine (custom)" and
// never change the theme itself: the theme's colors, then its edits.
import type { GhosttyTheme } from "./ghosttyTheme";

/**
 * The tokens an edit can set: background, foreground, cursor, selection, ANSI 0-15, and the app
 * accent for this theme (`accent`, over appearance.accent; no Ghostty color).
 */
export const THEME_EDIT_TOKENS = [
  "background",
  "foreground",
  "cursor",
  "selection",
  ...Array.from({ length: 16 }, (_, index) => String(index)),
  "accent",
] as const;

export type ThemeEditToken = (typeof THEME_EDIT_TOKENS)[number];
export type ThemeEditMap = Readonly<Record<string, string>>;

const COLOR = /^#[0-9a-fA-F]{6}$/;
const THEME_EDIT_TOKEN_SET: ReadonlySet<string> = new Set(THEME_EDIT_TOKENS);

/** The key of one edit. */
export function themeEditKey(theme: string, token: ThemeEditToken): string {
  return `${theme}/${token}`;
}

/** `theme`'s edits, token to `#rrggbb`; bad entries are left out, as the app drops them. */
export function editsFor(
  edits: ThemeEditMap | null | undefined,
  theme: string,
): Partial<Record<ThemeEditToken, string>> {
  const found: Partial<Record<ThemeEditToken, string>> = {};
  if (!edits) return found;
  for (const key in edits) {
    if (!Object.prototype.hasOwnProperty.call(edits, key) || key === "__proto__") continue;
    const slash = key.lastIndexOf("/");
    if (slash < 0 || key.slice(0, slash) !== theme) continue;
    const value = edits[key];
    if (typeof value !== "string" || !COLOR.test(value)) continue;
    const token = key.slice(slash + 1);
    if (THEME_EDIT_TOKEN_SET.has(token)) found[token as ThemeEditToken] = value.toLowerCase();
  }
  return found;
}

/** Whether `theme` has edits: it shows as "<theme> (custom)". */
export function isEdited(edits: ThemeEditMap | null | undefined, theme: string): boolean {
  if (!edits) return false;
  for (const key in edits) {
    if (!Object.prototype.hasOwnProperty.call(edits, key) || key === "__proto__") continue;
    const slash = key.lastIndexOf("/");
    if (slash < 0 || key.slice(0, slash) !== theme) continue;
    const value = edits[key];
    if (typeof value === "string" && COLOR.test(value) && THEME_EDIT_TOKEN_SET.has(key.slice(slash + 1))) return true;
  }
  return false;
}

function applyThemeEdits(theme: GhosttyTheme, found: Partial<Record<ThemeEditToken, string>>): GhosttyTheme {
  const palette: string[] = [];
  for (let index = 0; index < theme.palette.length; index += 1) {
    palette.push(found[String(index) as ThemeEditToken] ?? theme.palette[index]!);
  }
  return {
    ...theme,
    background: found.background ?? theme.background,
    foreground: found.foreground ?? theme.foreground,
    cursorColor: found.cursor ?? theme.cursorColor,
    selectionBackground: found.selection ?? theme.selectionBackground,
    accent: found.accent ?? theme.accent,
    palette,
  };
}

/** `theme` with its edits applied; the same object when it has none. */
export function withEdits(theme: GhosttyTheme, edits: ThemeEditMap | null | undefined): GhosttyTheme {
  if (!edits) return theme;
  let found: Partial<Record<ThemeEditToken, string>> | undefined;
  for (const key in edits) {
    if (!Object.prototype.hasOwnProperty.call(edits, key) || key === "__proto__") continue;
    const slash = key.lastIndexOf("/");
    if (slash < 0 || key.slice(0, slash) !== theme.name) continue;
    const value = edits[key];
    if (typeof value !== "string" || !COLOR.test(value)) continue;
    const token = key.slice(slash + 1);
    if (!THEME_EDIT_TOKEN_SET.has(token)) continue;
    if (!found) found = {};
    found[token as ThemeEditToken] = value.toLowerCase();
  }
  return found ? applyThemeEdits(theme, found) : theme;
}

/** Every theme in `colors` with its edits applied. */
export function withAllEdits(
  colors: ReadonlyMap<string, GhosttyTheme> | null,
  edits: ThemeEditMap | null | undefined,
): ReadonlyMap<string, GhosttyTheme> | null {
  if (!colors || !edits) return colors;
  const byTheme = new Map<string, Partial<Record<ThemeEditToken, string>>>();
  for (const key in edits) {
    if (!Object.prototype.hasOwnProperty.call(edits, key) || key === "__proto__") continue;
    const slash = key.lastIndexOf("/");
    if (slash < 0) continue;
    const value = edits[key];
    if (typeof value !== "string" || !COLOR.test(value)) continue;
    const token = key.slice(slash + 1);
    if (!THEME_EDIT_TOKEN_SET.has(token)) continue;
    const themeName = key.slice(0, slash);
    let found = byTheme.get(themeName);
    if (!found) {
      found = {};
      byTheme.set(themeName, found);
    }
    found[token as ThemeEditToken] = value.toLowerCase();
  }
  if (byTheme.size === 0) return colors;
  let anyMatched = false;
  for (const theme of colors.values()) {
    if (byTheme.has(theme.name)) {
      anyMatched = true;
      break;
    }
  }
  if (!anyMatched) return colors;
  const out = new Map<string, GhosttyTheme>();
  for (const [name, theme] of colors) {
    const found = byTheme.get(theme.name);
    out.set(name, found ? applyThemeEdits(theme, found) : theme);
  }
  return out;
}
