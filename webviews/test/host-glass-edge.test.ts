// Issue 74715 (Austin, Liquid Glass on): New Tab's suggestions had a border under a borderless composer.
// Both are the App's popover glass when it draws them in time, and the page's own glass when it does not
// (the deadline, or nothing under a cover surface to blur), and the App drew its theme edge under every
// surface it drew whatever the page's edge was. So the edge now rides with the host glass report
// (ui/glass/hostGlass.ts hostGlassEdge), read from the surface's one edge as the page resolves it
// (glass.css THE ONE EDGE, RESOLVED). This holds the composer family and the popups to one edge in the
// real stylesheets, light and dark, in either stylesheet order (a lazily loaded ui.css brings
// popupSurface.css in after the New Tab's sheet): the composer and its suggestions report no edge, a
// menu and a plain popover report the theme's, Increase Contrast gives the composer family its edge on
// both, and appearance.borders none clears every one.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import fs from "node:fs";
import path from "node:path";
import { chromium, webkit, type Browser, type BrowserType } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("host-glass-edge.test.ts", async () => {
  setDefaultTimeout(120_000);
  const source = path.resolve(import.meta.dir, "../src");
  const read = (file: string) => fs.readFileSync(path.join(source, file), "utf8").replace(/^@import .*$/gm, "");
  const sheets = [
    "pages/shared/desktop.css",
    "ui/glass/glass.css",
    "ui/popupSurface.css",
    "agent-session/shared/styles.css",
    "agent-session/acpmux/styles.css",
    "agent-session/acpmux/composerStates.css",
    "agent-session/acpmux/newtab/screen.css",
  ];
  const orders = {
    shipped: sheets.map(read).join("\n"),
    // ui.css (with popupSurface.css) arriving in a chunk after the New Tab's sheet.
    "popups last": [...sheets, "ui/popupSurface.css"].map(read).join("\n"),
  };
  const built = await Bun.build({
    entrypoints: [path.join(source, "ui/glass/hostGlass.ts")],
    target: "browser",
    format: "esm",
  });
  const reporter = (await built.outputs[0]!.text()).replace(/export\s*\{[^}]*\};?\s*$/, "");
  const script = `${reporter}\nwindow.__edges = () => Object.fromEntries([...document.querySelectorAll("[data-host-glass]")].map((element) => [element.id, hostGlassSurface(element, element.id)?.edge !== false]));`;

  const body = `<div class="acpmux-shell"><div class="nt-screen"><div class="nt-composer">
<div id="composer" class="ui-glass ui-glass-floats nt-composer-surface nt-box" data-host-glass="popover"><div class="nt-input"><textarea class="nt-field"></textarea></div></div>
</div></div></div>
<div class="ui-positioner" style="--anchor-width:600px"><div id="suggestions" class="ui-popup ui-glass ui-popover nt-composer-surface nt-popover" data-host-glass="popover" data-host-glass-cover><div class="nt-rows"><div class="nt-row is-selected">Ask Claude Code</div></div></div></div>
<div class="ui-positioner"><div id="menu" class="ui-popup ui-glass ui-menu" data-host-glass="menu" data-host-glass-cover><div class="ui-menu-item">Copy</div></div></div>
<div class="ui-positioner"><div id="popover" class="ui-popup ui-glass ui-popover" data-host-glass="popover" data-host-glass-cover>Summary</div></div>`;

  // The host's theme tokens (WebTheme) the edges mix from, over a see-through page.
  const THEMES = {
    light:
      "--agent-text:rgb(29, 29, 31);--cmux-text:rgb(29, 29, 31);--agent-page-bg:transparent;--cmux-surface-solid:rgb(255, 255, 255);--cmux-surface-background:rgba(255, 255, 255, 0)",
    dark: "--agent-text:rgb(236, 236, 236);--cmux-text:rgb(236, 236, 236);--agent-page-bg:transparent;--cmux-surface-solid:rgb(30, 30, 30);--cmux-surface-background:rgba(30, 30, 30, 0)",
  };
  const engines: [string, BrowserType][] = [
    ["chromium", chromium],
    ["webkit", webkit],
  ];
  for (const [name, engine] of engines) {
    describe(`one edge on the App's glass and the page's in ${name}`, () => {
      let browser: Browser;
      beforeAll(async () => {
        browser = await engine.launch({ headless: true });
      });
      afterAll(async () => browser?.close());

      const edges = async (
        css: string,
        scheme: "light" | "dark",
        {
          contrast = "no-preference",
          attributes = "",
        }: { contrast?: "more" | "no-preference"; attributes?: string } = {},
      ) => {
        const page = await browser.newPage({ colorScheme: scheme, contrast });
        await page.setContent(
          `<!doctype html><html data-cmux-see-through data-glass="plain" data-theme="${scheme}" ${attributes} style="color-scheme:${scheme};${THEMES[scheme]}"><head><style>${css}</style></head><body>${body}</body></html>`,
        );
        await page.addScriptTag({ content: script });
        const shown = (await page.evaluate("window.__edges()")) as Record<string, boolean>;
        await page.close();
        return shown;
      };

      for (const [order, css] of Object.entries(orders))
        for (const scheme of ["light", "dark"] as const) {
          test(`${scheme}, ${order}: the composer and its suggestions have no edge; a menu and a popover have the theme's`, async () => {
            expect(await edges(css, scheme)).toEqual({
              composer: false,
              suggestions: false,
              menu: true,
              popover: true,
            });
          });

          test(`${scheme}, ${order}: Increase Contrast gives the composer and its suggestions their edge together`, async () => {
            expect(await edges(css, scheme, { contrast: "more" })).toEqual({
              composer: true,
              suggestions: true,
              menu: true,
              popover: true,
            });
          });

          test(`${scheme}, ${order}: borders none clears every edge`, async () => {
            expect(await edges(css, scheme, { attributes: 'data-borders="none"' })).toEqual({
              composer: false,
              suggestions: false,
              menu: false,
              popover: false,
            });
          });
        }
    });
  }
});
