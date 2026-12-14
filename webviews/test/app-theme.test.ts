// The app theme's shared vectors (schemas/theme/app-theme-vectors.json), which the Swift port replays:
// the committed file must equal a fresh export.
import { expect, test } from "bun:test";

test("the Swift port's vectors are current (schemas/theme/app-theme-vectors.json)", async () => {
  const { vectors, VECTORS_PATH } = await import("../scripts/theme/export-app-theme-vectors");
  const fs = await import("node:fs");
  expect(fs.readFileSync(VECTORS_PATH, "utf8")).toBe(vectors());
});

// appearance.accent: the theme's own hue reaches the accent, and every bundled theme still meets
// the WCAG contract with every accent.
test("a theme accent takes the palette's hue and keeps every contract pair", async () => {
  const { readShippedThemes } = await import("../dev-server/galleryHost");
  const { APP_ACCENTS, contrastReport, deriveAppTheme } = await import("../src/theme/appTheme");
  const themes = readShippedThemes();
  const rosePine = themes.find((theme) => theme.name === "Rose Pine")!;
  expect(deriveAppTheme(rosePine, "neutral").tokens.accent).toBe("#e1e1e1");
  expect(deriveAppTheme(rosePine, "theme").tokens.accent).toBe("#c4a7e7");
  const failures = themes.flatMap((theme) =>
    APP_ACCENTS.flatMap((accent) =>
      contrastReport(deriveAppTheme(theme, accent))
        .filter((pair) => !pair.pass)
        .map((pair) => `${theme.name} ${accent}: ${pair.token} on ${pair.on} ${pair.ratio.toFixed(2)}`),
    ),
  );
  expect(failures).toEqual([]);
});

// appearance.accent names a hue: Cyan draws cyan whatever the theme's ANSI cyan slot holds. Vesper's
// cyan slot is pink, so a space themed Vesper drew a pinkish-red accent for a person who picked Cyan
// (https://github.com/manaflow-ai/cmux/issues/66144).
test("a named accent draws its hue in every bundled theme", async () => {
  const { readShippedThemes } = await import("../dev-server/galleryHost");
  const { APP_ACCENTS, deriveAppTheme, namedAccent, resolvedPalette } = await import("../src/theme/appTheme");
  const { parseHex, toOklch } = await import("../src/theme/color");
  type RGB = NonNullable<ReturnType<typeof parseHex>>;
  const themes = readShippedThemes();
  const vesper = themes.find((theme) => theme.name === "Vesper")!;
  expect(deriveAppTheme(vesper, "cyan").tokens.accent).toBe("#99ffe4");
  const hues = { red: 29, green: 142, yellow: 110, blue: 264, magenta: 328, cyan: 195 } as const;
  const names = APP_ACCENTS.filter((accent): accent is keyof typeof hues => accent in hues);
  // A color within 45 degrees of the hue (namedAccent's tolerance; a degree more for the contrast
  // fit's rounding); a gray passes only where `allowGray`.
  const off = (color: RGB, hue: number, allowGray: boolean) => {
    const lch = toOklch(color);
    const d = Math.abs(lch.h - hue) % 360;
    if (lch.c < 0.05) return allowGray ? null : "gray";
    return Math.min(d, 360 - d) > 46 ? `hue ${lch.h.toFixed(0)}` : null;
  };
  const misses = themes.flatMap((theme) =>
    names.flatMap((name) => {
      const seed = off(namedAccent(name, resolvedPalette(theme)), hues[name], false);
      // The contrast contract can wash any accent to near white or black on a mid-luminance background
      // (Grass, Hot Dog Stand), never to another hue. A theme's own accent (`# cmux-accent`) wins over
      // the setting, so only its seed is checked.
      const drawn = theme.accent ? null : off(parseHex(deriveAppTheme(theme, name).tokens.accent)!, hues[name], true);
      return seed || drawn ? [`${theme.name} ${name}: seed ${seed ?? "ok"}, drawn ${drawn ?? "ok"}`] : [];
    }),
  );
  expect(misses).toEqual([]);
});

// What the agent pane (Send, unread marks) and web pages (--cmux-accent) get: the text color by
// default, the theme's hue with appearance.accent, and glyphs on it that read at 4.5:1.
test("the agent pane and pages take the accent, with readable glyphs on it", async () => {
  const { readShippedThemes } = await import("../dev-server/galleryHost");
  const { agentPaneTheme, themeTokens, webThemePayload } = await import("../src/gallery/theme/web");
  const { contrast, parseHex } = await import("../src/theme/color");
  const rgba = (css: string) => {
    const [r, g, b] = css.match(/\d+(\.\d+)?/g)!.map(Number);
    return parseHex(`#${[r, g, b].map((v) => v!.toString(16).padStart(2, "0")).join("")}`)!;
  };
  const themes = readShippedThemes();
  for (const name of ["Rose Pine", "Rose Pine Moon", "Rose Pine Dawn"]) {
    const theme = themes.find((candidate) => candidate.name === name)!;
    const neutral = agentPaneTheme(themeTokens(theme), false);
    expect(neutral.accent).toBe(neutral.text);
    const accented = agentPaneTheme(themeTokens(theme, "theme"), false);
    expect(accented.accent).not.toBe(accented.text);
    expect(contrast(rgba(accented.onAccent as string), rgba(accented.accent as string))).toBeGreaterThanOrEqual(4.5);
    const page = webThemePayload(themeTokens(theme, "theme")).variables;
    expect(page["--cmux-accent"]).toBe(accented.accent as string);
    expect(page["--cmux-on-accent"]).toBe(accented.onAccent as string);
  }
});
