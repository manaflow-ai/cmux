// A floating surface's glass (a menu, popover, hover card, transient list) mixes from the popup surface,
// never from the page's own color. Liquid Glass on, the composer's + menu mixed --glass-surface (the page
// color) over a blur of that same page, so it read at 1:1 against the window in every shipped theme ("why
// is there almost no contrast between the composer main menu vs the background"), while Liquid Glass off
// drew the lifted popup surface (--surface-popup). Glass on and off now differ in alpha and blur only.
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { readShippedThemes } from "../dev-server/galleryHost";
import { OPAQUE_OVERLAY_LIFT } from "../src/gallery/theme/overlays";
import { composited, contrast, opaqueOverlayFill, withAlpha } from "../src/gallery/theme/tokens";
import { themeTokens, webThemePayload } from "../src/gallery/theme/web";

const glassCss = readFileSync(new URL("../src/ui/glass/glass.css", import.meta.url), "utf8");
const popupCss = readFileSync(new URL("../src/ui/popupSurface.css", import.meta.url), "utf8");
/** --ds-transient-web-tint light and dark (TransientMaterial.webTint, webTintDark). */
const LEVEL_TINT = { light: 0.8, dark: 0.72 };

/** The declarations of the first rule whose selector is exactly `selector`. */
function rule(css: string, selector: string): string {
  const start = css.indexOf(`${selector} {`);
  expect(start).toBeGreaterThan(-1);
  return css.slice(start, css.indexOf("}", start));
}

test("the floating surface color is the popup surface, read on each floating surface", () => {
  expect(glassCss).toMatch(/:root \{[^}]*--glass-float-surface: var\(--surface-popup, var\(--glass-surface\)\);/);
  const scoped = rule(glassCss, ".ui-popup,\n.ui-card,\n.ui-dialog,\n.ui-glass-transient");
  expect(scoped).toContain("--glass-float-surface: var(--surface-popup, var(--glass-surface));");
});

test("every floating glass tint mixes from the floating surface, none from the page color", () => {
  expect(rule(glassCss, ".ui-popup.ui-glass,\n.ui-card.ui-glass,\n.ui-glass.ui-glass-transient")).toContain(
    "color-mix(in srgb, var(--glass-float-surface) var(--ds-transient-web-tint), transparent)",
  );
  expect(rule(glassCss, ".ui-popup.ui-glass")).toContain("var(--glass-float-surface)");
  expect(rule(popupCss, ".ui-dialog.ui-glass.ui-glass-transient")).toContain("var(--glass-float-surface)");
  for (const role of ["popover", "menu", "tooltip", "hoverCard"])
    expect(glassCss).toContain(
      `--surface-${role}-fill: color-mix(in srgb, var(--glass-float-surface) var(--ds-transient-web-tint), transparent);`,
    );
  // No rule for a floating surface (a popup, card, transient list, App-glass menu or the menu level) tints
  // from the page color itself; docked glass (chrome, the composer, in-page levels) keeps it.
  const floating = /\.ui-popup|\.ui-card|\.ui-glass-transient|data-host-glass="menu"|data-glass-level="menu"/;
  const offenders = [...glassCss.matchAll(/([^{}]+)\{([^{}]*)\}/g)]
    .filter(
      ([, selector, body]) =>
        floating.test(selector ?? "") && /--glass-tint:[^;]*var\(--glass-surface\)/.test(body ?? ""),
    )
    .map(([, selector]) => selector?.trim());
  expect(offenders).toEqual([]);
});

test("a menu's glass reads apart from the dark window it floats over in every shipped theme", () => {
  const themes = readShippedThemes();
  expect(themes.length).toBeGreaterThan(500);
  const flat: string[] = [];
  for (const theme of themes) {
    const tokens = themeTokens(theme);
    if (!tokens.isDark) continue;
    const clear = Number(webThemePayload(tokens).variables["--cmux-menu-clear"] ?? "1");
    const tint = 1 - (1 - LEVEL_TINT.dark) * clear;
    const window = withAlpha(tokens.surfaceBackground, 1);
    // The blur under the menu is the window itself, so the menu's ground is its tint over the window.
    const menu = composited(withAlpha(opaqueOverlayFill(tokens, OPAQUE_OVERLAY_LIFT), tint), window);
    const separation = contrast(menu, window);
    // Glass off (the opaque popup surface) must not read further apart than the glass in kind: both lift.
    if (separation < 1.02) flat.push(`${theme.name}: ${separation.toFixed(3)}:1`);
  }
  expect(flat).toEqual([]);
});
