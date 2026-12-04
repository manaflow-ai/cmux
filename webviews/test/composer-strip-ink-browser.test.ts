// cmux-web-test-timeout: 300
// The location strip of a new Cloud chat ("No folder", "Cloud" and the Cloud options sliders) measured in Chromium:
// every control's glyphs and words draw in one ink at rest, in a light and a dark theme and over art, and the
// control under the pointer draws all of its own in the text ink (https://github.com/manaflow-ai/cmux/issues/72448:
// the sliders drew bright white beside a gray folder and cloud). The stylesheet guard is composer-strip-ink.test.ts.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("composer-strip-ink-browser.test.ts", async () => {
  setDefaultTimeout(300_000);
  const ENTRY = "agent-pane.no-folder-chip";
  const VARIANT = "no-folder-cloud";
  const STRIP = ".acpmux-composer-context";
  const CONTROLS = `${STRIP} :is(.acpmux-location-button, .acpmux-picker-button)`;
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
    await warmGalleryFrame(server, ENTRY, { browser, params: { variant: VARIANT, colorScheme: "dark" } });
  });
  afterAll(async () => {
    await browser?.close();
    await server?.close();
  });

  for (const [scheme, seeThrough] of [
    ["dark", false],
    ["light", false],
    ["dark", true],
  ] as const)
    test(`${scheme}${seeThrough ? " over art" : ""}: the strip's icons and words share one ink`, async () => {
      const port = (server.httpServer!.address() as { port: number }).port;
      const page = await browser.newPage({
        viewport: { width: 760, height: 240 },
        deviceScaleFactor: 2,
        reducedMotion: "reduce",
        colorScheme: scheme,
      });
      try {
        await installPaintedFrames(page);
        await page.goto(
          `http://127.0.0.1:${port}${galleryFrame(ENTRY, { variant: VARIANT, colorScheme: scheme, width: "wide" })}`,
        );
        await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1");
        if (seeThrough) await page.evaluate(() => document.documentElement.setAttribute("data-cmux-see-through", ""));
        await page.addStyleTag({ content: "* { transition: none !important; }" });
        await page.locator(`${STRIP} .acpmux-cloud-options-trigger`).waitFor();
        await page.mouse.move(1, 1);
        await page.evaluate(() => window.cmuxPaintFrame());

        /** Each strip control's own ink and the computed color of every glyph and label in it. */
        const read = () =>
          page.evaluate((selector) => {
            const parts = (button: Element) =>
              [...button.querySelectorAll("svg, .acpmux-location-label, .acpmux-options-text")]
                .filter((node) => (node as HTMLElement).getBoundingClientRect().width > 0)
                .map((node) => getComputedStyle(node).color);
            return [...document.querySelectorAll(selector)].map((button) => ({
              name: button.getAttribute("aria-label") ?? button.textContent?.trim() ?? "",
              ink: getComputedStyle(button).color,
              parts: parts(button),
            }));
          }, CONTROLS);
        const text = await page.evaluate((strip) => {
          const probe = document.createElement("span");
          probe.style.color = "var(--agent-text)";
          document.querySelector(strip)!.append(probe);
          const color = getComputedStyle(probe).color;
          probe.remove();
          return color;
        }, STRIP);

        const rest = await read();
        // The folder, Cloud and the sliders at least.
        expect(rest.length).toBeGreaterThanOrEqual(3);
        const inks = new Set(rest.flatMap((control) => [control.ink, ...control.parts]));
        expect({ inks: [...inks], rest }).toEqual({ inks: [rest[0]!.ink], rest });
        // At rest the strip is quieter than the text; the sliders are no brighter than the folder.
        expect(rest[0]!.ink).not.toBe(text);

        const count = rest.length;
        for (let i = 0; i < count; i++) {
          const box = await page.locator(CONTROLS).nth(i).boundingBox();
          await page.mouse.move(box!.x + box!.width / 2, box!.y + box!.height / 2);
          await page.evaluate(() => window.cmuxPaintFrame());
          const hovered = (await read())[i]!;
          expect({ name: hovered.name, inks: [...new Set([hovered.ink, ...hovered.parts])] }).toEqual({
            name: hovered.name,
            inks: [text],
          });
          await page.mouse.move(1, 1);
        }
      } finally {
        await page.close();
      }
    });
});
