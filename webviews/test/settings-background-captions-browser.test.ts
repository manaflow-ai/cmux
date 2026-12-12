// cmux-web-test-timeout: 600
// l10n-allow-file: browser assertions and artifact names.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import { mkdir } from "node:fs/promises";
import path from "node:path";
import { webkit, type Browser, type Locator } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("settings-background-captions-browser.test.ts", async () => {
  if (!(await probeEngineOrSkip("settings-background-captions-browser.test.ts", "webkit", webkit))) return;

  setDefaultTimeout(120_000);
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  const entry = "pages.settings";
  const variant = "curated-art";
  const baseline = process.env.SETTINGS_BACKGROUND_CAPTIONS_BASELINE === "1";
  const out = process.env.FAST_CHECKS_OUT;
  let vite: Awaited<ReturnType<typeof createServer>>;
  let browser: Browser;

  beforeAll(async () => {
    vite = await createServer({
      root: webviews,
      configFile: path.join(webviews, "vite.config.ts"),
      server: { port: 0, host: "127.0.0.1" },
      logLevel: "error",
    });
    await vite.listen();
    browser = await webkit.launch({ headless: true });
    await warmGalleryFrame(vite, entry, { browser, params: { variant } });
    if (out) await mkdir(out, { recursive: true });
  }, 240_000);

  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  async function inspect(captions: Locator) {
    await captions.first().waitFor();
    return captions.evaluateAll((nodes) =>
      nodes.map((node) => {
        const caption = node as HTMLElement;
        const tile = caption.parentElement!.getBoundingClientRect();
        const box = caption.getBoundingClientRect();
        const { fontSize, lineHeight, textAlign, textOverflow, whiteSpace } = getComputedStyle(caption);
        return {
          fontSize,
          lineHeight,
          textAlign,
          textOverflow,
          whiteSpace,
          contained: box.left >= tile.left - 0.5 && box.right <= tile.right + 0.5,
          truncated: caption.scrollWidth > caption.clientWidth,
        };
      }),
    );
  }

  async function assertArtworkCredit(tile: Locator) {
    await tile.hover();
    const tooltip = tile.page().locator('[role="tooltip"][data-tooltip-card]:not([data-ending-style])');
    const credit = tooltip.locator(".ui-tooltip-detail");
    await credit.waitFor();
    expect(await tooltip.locator(".ui-tooltip-text").textContent()).toBe("The Starry Night — Vincent van Gogh");
    expect(await credit.textContent()).toBe("1889 · Museum of Modern Art, New York · Public domain");
  }

  for (const [width, colorScheme] of [
    [1000, "light"],
    [480, "light"],
    [480, "dark"],
  ] as const) {
    test(`painting captions fit the shelf and library at ${width}px in ${colorScheme}`, async () => {
      const height = 760;
      const page = await browser.newPage({ viewport: { width, height }, deviceScaleFactor: 1 });
      const name = `${baseline ? "before" : "after"}-${width}-${colorScheme}`;
      try {
        const port = (vite.httpServer!.address() as { port: number }).port;
        await page.goto(`http://127.0.0.1:${port}${galleryFrame(entry, { variant, width, height, colorScheme })}`);
        await page.waitForFunction(() => Boolean(document.documentElement.dataset.galleryReady));
        const shelf = page.locator('[data-card="backgroundShelf"]');
        await shelf.scrollIntoViewIfNeeded();
        const shelfCaptions = await inspect(shelf.locator(".bg-shelf-name"));
        if (!baseline) await assertArtworkCredit(shelf.locator('button[aria-pressed="true"]'));
        if (out) await page.screenshot({ path: path.join(out, `${name}-shelf.png`) });

        await shelf.locator("[data-bg-shelf-toggle]").click();
        const library = page.locator("[data-bg-shelf-drawer]");
        const libraryCaptions = await inspect(library.locator(".bg-pop-cap"));
        if (out) await page.screenshot({ path: path.join(out, `${name}-library.png`) });

        console.log(`SETTINGS_BACKGROUND_CAPTIONS ${JSON.stringify({ name, shelfCaptions, libraryCaptions })}`);
        if (!baseline) {
          await assertArtworkCredit(library.locator('.bg-pop-tile[aria-pressed="true"]'));
          for (const caption of [...shelfCaptions, ...libraryCaptions]) {
            expect(caption).toMatchObject({
              fontSize: "12px",
              lineHeight: "16px",
              textAlign: "start",
              textOverflow: "ellipsis",
              whiteSpace: "nowrap",
              contained: true,
            });
          }
          expect(libraryCaptions.some((caption) => caption.truncated)).toBe(true);
          if (width === 480) expect(shelfCaptions.some((caption) => caption.truncated)).toBe(true);
        }
      } finally {
        await page.close();
      }
    });
  }
});
