// The glass secondary ink (glass.css: the text at --ds-glass-ink-secondary over the glass) labels controls, so it
// is text ink: WebTheme sends --cmux-glass-ink-secondary, the least share from 68% up in 2% steps at which it reads
// 4.5:1 on the theme's surface (or the text's own contrast less 0.05). Rose Pine Dawn's text is ~7:1, so at a fixed
// 68% its "Model", attach and quick-rail labels read 3.2-3.8:1 (control-contrast-7/9/10).
import { expect, test } from "bun:test";
import { readShippedThemes } from "../dev-server/galleryHost";
import { themeTokens, webThemePayload } from "../src/gallery/theme/web";
import { composited, contrast, withAlpha } from "../src/gallery/theme/tokens";

test("the glass secondary ink reads 4.5:1 on its theme's surface in every shipped theme", () => {
  const themes = readShippedThemes();
  expect(themes.length).toBeGreaterThan(500);
  const misses: string[] = [];
  for (const theme of themes) {
    const tokens = themeTokens(theme);
    const css = webThemePayload(tokens).variables["--cmux-glass-ink-secondary"];
    const share = Number(String(css).replace("%", "")) / 100;
    const surface = withAlpha(tokens.surfaceBackground, 1);
    const text = withAlpha(tokens.textPrimary, 1);
    const wants = Math.min(4.5, contrast(text, surface) - 0.05);
    const reads = contrast(composited(withAlpha(text, share), surface), surface);
    if (!(share >= 0.68 && share <= 1 && reads >= wants))
      misses.push(`${theme.name}: ${css} reads ${reads.toFixed(2)}, wants ${wants.toFixed(2)}`);
  }
  expect(misses).toEqual([]);
});

test("Rose Pine Dawn's glass secondary ink rises to 86%", () => {
  const byName = new Map(readShippedThemes().map((theme) => [theme.name, theme]));
  const share = (name: string) => {
    const theme = byName.get(name);
    expect(theme).toBeDefined();
    return webThemePayload(themeTokens(theme!)).variables["--cmux-glass-ink-secondary"];
  };
  expect(share("Rose Pine Dawn")).toBe("86%");
});
