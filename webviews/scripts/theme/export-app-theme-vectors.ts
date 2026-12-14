#!/usr/bin/env bun
// Writes schemas/theme/app-theme-vectors.json: the web app-theme module's output (src/theme/appTheme.ts)
// for a fixed sample of the bundled Ghostty themes, so the Swift port (CmuxTheme AppTheme.swift)
// replays the same inputs and must produce the same tokens.
//   bun scripts/theme/export-app-theme-vectors.ts          # write
//   bun scripts/theme/export-app-theme-vectors.ts --check  # fail when stale
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { readShippedThemes } from "../../dev-server/galleryHost";
import { APP_THEME_TOKENS, deriveAppTheme, type AppAccent } from "../../src/theme/appTheme";

export const VECTORS_PATH = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  "../../../schemas/theme/app-theme-vectors.json",
);

/** Every 8th bundled theme by name, plus the cases that exercise the fallbacks. */
const PINNED = ["Apple System Colors", "Apple System Colors Light", "Dracula", "Grass", "Hot Dog Stand", "Nord"];
/** Themes replayed with `appearance.accent: theme` too (ThemeAccent), dark and light. */
const ACCENTED = ["Apple System Colors Light", "Grass", "Rose Pine", "Rose Pine Dawn", "Rose Pine Moon"];
/** Named accents (namedAccent): a slot that reads as its hue, slots a theme gave another hue (Vesper
 * and Rose Pine's pink "cyan", issue 66144), and a gray slot. */
const NAMED: ReadonlyArray<readonly [string, AppAccent]> = [
  ["Apple System Colors", "cyan"],
  ["Vesper", "cyan"],
  ["Rose Pine", "cyan"],
  ["Wild Cherry", "cyan"],
  ["Serendipity Morning", "yellow"],
  ["Matrix", "magenta"],
  ["Monokai Pro", "blue"],
  ["Grass", "red"],
  ["Vesper", "green"],
];

export function vectors(): string {
  const themes = readShippedThemes().sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
  const sample = themes.filter((theme, index) => index % 8 === 0 || PINNED.includes(theme.name));
  const accented = themes.filter((theme) => ACCENTED.includes(theme.name));
  const runs = [
    ...sample.map((theme) => ({ theme, accent: "neutral" as AppAccent })),
    ...accented.map((theme) => ({ theme, accent: "theme" as AppAccent })),
    ...NAMED.map(([name, accent]) => ({ theme: themes.find((theme) => theme.name === name)!, accent })),
  ];
  const cases = runs.map(({ theme, accent }) => {
    const app = deriveAppTheme(theme, accent);
    return {
      name: theme.name,
      input: {
        background: theme.background,
        foreground: theme.foreground,
        palette: theme.palette,
        // The theme's own accent (`# cmux-accent`), which wins over `accent`; absent when the theme has none.
        ...(theme.accent ? { accentColor: theme.accent } : {}),
      },
      // Absent: neutral, as before the accent setting.
      ...(accent === "neutral" ? {} : { accent }),
      isDark: app.isDark,
      tokens: app.tokens,
    };
  });
  const tokens = Object.fromEntries(Object.entries(APP_THEME_TOKENS).map(([name, spec]) => [name, spec.variable]));
  // One case per line keeps the file short and its diffs readable.
  return [
    "{",
    `"generator": ${JSON.stringify("webviews/scripts/theme/export-app-theme-vectors.ts (do not edit)")},`,
    `"tokens": ${JSON.stringify(tokens)},`,
    '"cases": [',
    cases.map((item) => JSON.stringify(item)).join(",\n"),
    "]",
    "}",
    "",
  ].join("\n");
}

if ((import.meta as ImportMeta & { main?: boolean }).main) {
  const text = vectors();
  if (process.argv.includes("--check")) {
    const current = fs.existsSync(VECTORS_PATH) ? fs.readFileSync(VECTORS_PATH, "utf8") : "";
    if (current !== text) {
      console.error(`${VECTORS_PATH} is stale; run bun scripts/theme/export-app-theme-vectors.ts`);
      process.exit(1);
    }
  } else {
    fs.writeFileSync(VECTORS_PATH, text);
    console.log(`wrote ${VECTORS_PATH}`);
  }
}
