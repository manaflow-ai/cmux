// The chrome tokens of every Ghostty theme in a folder, as JSON on stdout, from the gallery's port of
// ThemeTokens.derive (src/gallery/theme/tokens.ts). scripts/measure/light-tint-sweep.py reads it.
//
//   bun scripts/light-tint-sweep-tokens.ts ../Resources/ghostty/themes > tokens.json
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { parseGhosttyTheme } from "../src/gallery/theme/ghostty";
import { themeInput } from "../src/gallery/theme/web";
import { deriveTokens, wallpaperTintOpacity, type ThemeRGB } from "../src/gallery/theme/tokens";

const dir = process.argv[2];
if (!dir) throw new Error("usage: bun scripts/light-tint-sweep-tokens.ts THEMES_DIR");
const rgb = (c: ThemeRGB) => [c.red, c.green, c.blue];
const rows = readdirSync(dir)
  .sort()
  .flatMap((name) => {
    const theme = parseGhosttyTheme(name, readFileSync(join(dir, name), "utf8"));
    if (!theme) return [];
    const t = deriveTokens(themeInput(theme));
    return [
      {
        name,
        isDark: t.isDark,
        surface: rgb(t.windowBackground),
        primary: rgb(t.textPrimary),
        secondary: rgb(t.textSecondary),
        tertiary: rgb(t.textTertiary),
        tint: wallpaperTintOpacity(t),
      },
    ];
  });
console.log(JSON.stringify(rows));
