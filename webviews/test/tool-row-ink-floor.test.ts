// A tool row's ink (`--cv-activity-text`: the text color at the instrument's 58% over the window) reads at
// text contrast in every theme. Sakura's plum (#3b2230 on #fff5f8) and Frutiger Aero 2027's navy
// (#0b2a44 on #eef7ff) read 3.72 and 3.78:1 at 58% (golden-look-contrast); the theme sends the least
// share that reads 4.6:1, a margin over 4.5 (ThemeTokens.toolRowInkFloor) and the rows draw at the higher of the two, so a
// theme that already reads at 58% keeps it.
import { expect, test } from "bun:test";
import { parseGhosttyTheme } from "../src/gallery/theme/ghostty";
import {
  composited,
  contrast,
  mixed,
  TOOL_ROW_INK_CONTRAST,
  toolRowInkFloor,
  withAlpha,
} from "../src/gallery/theme/tokens";
import { agentPaneTheme, themeTokens } from "../src/gallery/theme/web";

const LEVEL = 0.58;

const THEMES: Array<[string, string, string]> = [
  ["Sakura", "#fff5f8", "#3b2230"],
  ["Frutiger Aero 2027", "#eef7ff", "#0b2a44"],
  ["Paper", "#ffffff", "#1f1f1f"],
  ["Night", "#1e1e2e", "#cdd6f4"],
];

for (const [name, background, foreground] of THEMES) {
  test(`${name}: the tool row's ink reads 4.5:1 at the higher of the level and the theme's floor`, () => {
    const tokens = themeTokens(parseGhosttyTheme(name, `background = ${background}\nforeground = ${foreground}\n`)!);
    const floor = toolRowInkFloor(tokens);
    const surface = withAlpha(tokens.windowBackground, 1);
    const primary = composited(tokens.textPrimary, surface);
    const share = Math.max(LEVEL, Math.ceil(floor * 100) / 100);
    expect(contrast(mixed(surface, primary, share), surface)).toBeGreaterThanOrEqual(4.5);
    // The least share for the floor's aim (4.6:1, a margin over the line for 8-bit mixing and antialiasing).
    expect(contrast(mixed(surface, primary, floor), surface)).toBeGreaterThanOrEqual(TOOL_ROW_INK_CONTRAST);
    expect(contrast(mixed(surface, primary, floor - 0.01), surface)).toBeLessThan(TOOL_ROW_INK_CONTRAST);
    expect(agentPaneTheme(tokens, false).toolRowInkFloor).toBe(`${Math.ceil(floor * 100)}%`);
  });
}

// A plain paper's near-black also sits near the line (#1f1f1f on #ffffff needs about 61%), so only the
// dark theme is held under it: the floor is a measure, not a list of themes.
test("the two tinted light papers need more than the 58% level; a dark theme does not", () => {
  const floor = (background: string, foreground: string) =>
    toolRowInkFloor(themeTokens(parseGhosttyTheme("t", `background = ${background}\nforeground = ${foreground}\n`)!));
  expect(floor("#fff5f8", "#3b2230")).toBeGreaterThan(LEVEL);
  expect(floor("#eef7ff", "#0b2a44")).toBeGreaterThan(LEVEL);
  expect(floor("#1e1e2e", "#cdd6f4")).toBeLessThan(LEVEL);
});
