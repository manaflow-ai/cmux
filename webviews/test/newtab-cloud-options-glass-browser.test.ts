// l10n-allow-file: browser fixture labels and diagnostics, not shipped UI.
// cmux-web-test-timeout: 300
// The New Tab page's Cloud options menu over the composer card, in a see-through Chromium page over a photo
// (https://github.com/manaflow-ai/cmux/issues/76077). The menu opens down from the strip above the card, over
// the card and the page below it. The parked chat's stage under New Tab counted as something it blurs in place
// (data-glass-over), so it dropped its underlay, and lying over the card's App glass it got no App glass
// either (data-host-glass-own): its tint alone over the card. In the App, whose window glass is under the page
// and out of the page's backdrop, the card's glass showed as a dark band behind its top rows, the card's
// placeholder ("… or URL") read crisp through it, and past the card it was clear. It now keeps the page's glass
// at the popup text floor over its whole box (chatUnderGlass.ts hostGlassCover, hoverCardGlass.ts COMPOSERS),
// and the App draws none under it (hostGlass.ts keepsPageGlass), so one glass reads behind every row.
//
// The gallery's agent pane runs the pane's own host-glass reporter (mountModel.tsx) against its stand-in
// bridge, which answers `pane.glass` as the App does, and New Tab keeps the parked chat's stage mounted as the
// App does. A headless page's backdrop reaches the gallery's photo, so the base's look does not show here (the
// photo and the placeholder blur under its tint): the test reads the glass the menu chose, and its stills show
// the fixed menu.
// Locally: CMUX_BROWSER_TESTS=1 bun test test/newtab-cloud-options-glass-browser.test.ts
// CMUX_NEWTAB_GLASS_CAPTURE_DIR=<dir> keeps stills of the open menu per scheme.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import { mkdir } from "node:fs/promises";
import path from "node:path";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("newtab-cloud-options-glass-browser.test.ts", async () => {
  setDefaultTimeout(300_000);
  const ENTRY = "agent-pane.new-tab-machine-menu";
  const VARIANT = "cloud-options";
  const MENU = ".acpmux-cloud-options-menu";
  const WIDTH = 760;
  const HEIGHT = 640;
  const { chromium } = await import("playwright");
  const { createServer } = await import("vite");
  let server: Awaited<ReturnType<typeof createServer>>;
  let browser: Awaited<ReturnType<typeof chromium.launch>>;
  beforeAll(async () => {
    server = await createServer({
      root: path.resolve(import.meta.dir, ".."),
      configFile: path.resolve(import.meta.dir, "../vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await server.listen();
    browser = await chromium.launch({ headless: true });
    // The agent pane's first cold transform on a fresh fleet runner outran the default 100 s (App.tsx alone
    // is over Babel's 500 KB styling limit).
    await warmGalleryFrame(server, ENTRY, {
      browser,
      params: { variant: VARIANT, colorScheme: "dark" },
      timeoutMs: 200_000,
    });
  }, 240_000);
  afterAll(async () => {
    await browser?.close();
    await server?.close();
  });

  for (const [scheme, background] of [
    ["dark", "photo-dark"],
    ["light", "photo-light"],
  ] as const)
    test(`${scheme} over a photo: the Cloud options menu over the New Tab composer keeps one readable glass`, async () => {
      const port = (server.httpServer!.address() as { port: number }).port;
      const page = await browser.newPage({
        viewport: { width: WIDTH, height: HEIGHT },
        deviceScaleFactor: 2,
        reducedMotion: "reduce",
        colorScheme: scheme,
      });
      try {
        await page.goto(
          `http://127.0.0.1:${port}${galleryFrame(ENTRY, { variant: VARIANT, colorScheme: scheme, width: WIDTH, height: HEIGHT, background })}`,
        );
        await page.waitForFunction(() => ["1", "error"].includes(document.documentElement.dataset.galleryReady ?? ""));
        expect(await page.evaluate(() => document.documentElement.dataset.galleryReady)).toBe("1");
        await page.locator(MENU).waitFor();
        // Drawn by the reporter, past its hold and the first report's answer.
        await page.waitForFunction(
          (selector) => document.querySelector(selector)?.getAttribute("data-host-glass-drawn") === "1",
          MENU,
        );
        await page.waitForTimeout(400);

        const seen = await page.evaluate((selector) => {
          const menu = document.querySelector<HTMLElement>(selector)!;
          const card = document.querySelector<HTMLElement>(".nt-box")!;
          const [m, c] = [menu.getBoundingClientRect(), card.getBoundingClientRect()];
          const fill = getComputedStyle(menu).backgroundColor;
          // `rgba(r, g, b, a)`, or `color(srgb r g b / a)` from a color-mix; no alpha is opaque.
          const alpha =
            /\/\s*([\d.]+)\s*\)$/.exec(fill)?.[1] ??
            /^rgba\([^)]*,\s*([\d.]+)\)$/.exec(fill)?.[1] ??
            (fill === "transparent" ? "0" : "1");
          const root = document.documentElement;
          const left = Math.max(0, Math.min(m.left, c.left) - 16);
          const top = Math.max(0, Math.min(m.top, c.top) - 16);
          return {
            seeThrough: root.hasAttribute("data-cmux-see-through"),
            hostGlassOn: root.hasAttribute("data-host-glass-on"),
            parkedStage: document.querySelector(".acpmux-stage") !== null,
            overCard: m.top < c.bottom && c.top < m.bottom && m.left < c.right && c.left < m.right,
            keepsUnderlay: menu.hasAttribute("data-glass-keeps-underlay"),
            blursInPlace: menu.hasAttribute("data-glass-over"),
            fill,
            fillAlpha: Number(alpha),
            clip: {
              x: left,
              y: top,
              width: Math.min(innerWidth, Math.max(m.right, c.right) + 16) - left,
              height: Math.min(innerHeight, Math.max(m.bottom, c.bottom) + 16) - top,
            },
          };
        }, MENU);

        const dir = process.env.CMUX_NEWTAB_GLASS_CAPTURE_DIR;
        if (dir) {
          await mkdir(dir, { recursive: true });
          await page.screenshot({ path: path.join(dir, `newtab-cloud-options-${scheme}.png`), clip: seen.clip });
          await page.screenshot({ path: path.join(dir, `newtab-cloud-options-${scheme}-full.png`) });
          console.log(`newtab-cloud-options ${scheme}: ${JSON.stringify(seen)}`);
        }

        // The case of the report: a see-through page on the App's glass, a parked stage, the menu over the card.
        expect({
          seeThrough: seen.seeThrough,
          hostGlassOn: seen.hostGlassOn,
          parkedStage: seen.parkedStage,
          overCard: seen.overCard,
        }).toEqual({ seeThrough: true, hostGlassOn: true, parkedStage: true, overCard: true });
        // One glass: the page's, at the text floor over its whole box (the App draws none under it).
        expect({ keepsUnderlay: seen.keepsUnderlay, blursInPlace: seen.blursInPlace }).toEqual({
          keepsUnderlay: true,
          blursInPlace: false,
        });
        expect(seen.fillAlpha).toBeGreaterThanOrEqual(0.5);
      } finally {
        await page.close();
      }
    });
});
