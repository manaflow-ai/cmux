// cmux-web-test-timeout: 600
// A narrow pane never draws one composer control over another, or outside its card (Leo, 2026-12-08: "1. fine other
// than the composer hat not properly tucking away things when really small like the time/hide buttons side
// buttons 2. new tab page's composer gets messed up with its attachments and the permissions icon moving off").
//
// Both surfaces at 320, 380, 430 and 600 px, at Default and at a 1.5x composer (a large text size, as Leo's pane
// was): the chat's composer hat (its crown bar, both badges at 9+ and a clock past three hours,
// ComposerHatCrown.gallery.ts `long-run-closed`) and the New Tab card (NewTabScreen.gallery.ts `reasoning-chip`).
// Every visible text run and glyph in the card is checked against every other (support/inkOverlap.ts): two
// controls never meet and nothing leaves the card. The controls that always stay are there at every width: the
// hat's two badges, its spinner and its chevron, and Hide and Panel or the More menu that holds them; the card's +,
// shield, model, mic and Send.
//
//   CMUX_BROWSER_TESTS=1 bun test test/composer-narrow-no-overlap.browser.test.ts
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { inkProblems } from "./support/inkOverlap";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("composer-narrow-no-overlap.browser.test.ts", async () => {
  const WIDTHS = [320, 380, 430, 600];
  const SCALES = [1, 1.5];

  type Surface = {
    entry: string;
    variant: string;
    card: string;
    scope: string | null;
    owners: string;
    /** Selectors that must each draw at every width. */
    stays: string[];
    height: number;
  };

  const SURFACES: Record<string, Surface> = {
    "composer hat": {
      entry: "agent-pane.composer-hat-crown",
      variant: "long-run-closed",
      card: ".acpmux-running-tray",
      scope: ".acpmux-crown__bar",
      owners:
        ".acpmux-crown__icon-badge, .acpmux-crown__name, .acpmux-crown__time, .acpmux-crown__state-slot, .acpmux-crown__tool",
      stays: [
        '.acpmux-crown__icon-badge[data-badge-kind="agents"] .acpmux-crown__sub-badge',
        '.acpmux-crown__icon-badge[data-badge-kind="commands"] .acpmux-crown__sub-badge',
        ".acpmux-crown__state-slot",
      ],
      height: 420,
    },
    "New Tab card": {
      entry: "agent-pane.new-tab",
      variant: "reasoning-chip",
      card: ".nt-box",
      scope: null,
      owners: "button, [role=button], .acpmux-picker, .nt-field-slot",
      stays: [
        ".nt-split-plus",
        ".nt-foot .acpmux-access-trigger > svg:first-child",
        ".nt-foot .acpmux-model",
        ".nt-pickers .acpmux-mic",
        ".nt-pickers .acpmux-send",
      ],
      height: 640,
    },
  };

  setDefaultTimeout(300_000);
  const engines: [string, BrowserType][] = [];
  for (const [name, engine] of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as [string, BrowserType][])
    if (await probeEngineOrSkip("composer narrow no overlap", name, engine)) engines.push([name, engine]);
  if (engines.length === 0) return;

  const webviews = path.resolve(import.meta.dir, "..");
  const { createServer } = await import("vite");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  const browsers = new Map<string, Browser>();
  const stageURL = (surface: Surface) =>
    `http://127.0.0.1:${(vite!.httpServer!.address() as { port: number }).port}${galleryFrame(surface.entry, {
      variant: surface.variant,
      colorScheme: "dark",
    })}`;

  async function ready(page: Page) {
    // The first load can run Vite's dependency optimizer and reload mid-compile.
    for (;;) {
      try {
        await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1", undefined, {
          timeout: 120_000,
        });
        return;
      } catch (error) {
        if (!/context was destroyed|navigat/i.test(String(error))) throw error;
      }
    }
  }

  beforeAll(async () => {
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    // One warm-up, in Chromium as every gallery test's: the server's modules are then transformed and its optimizer
    // settled for every engine.
    const entries = Object.values(SURFACES).map((surface) => surface.entry);
    if ((await warmGalleryFrame(vite, entries)) === 0)
      throw new Error(`warmGalleryFrame: ${entries.join(", ")} loaded nothing; are they served?`);
    for (const [name, engine] of engines) browsers.set(name, await engine.launch({ headless: true }));
  });
  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
    await vite?.close();
  });

  for (const [engineName] of engines)
    for (const [surfaceName, surface] of Object.entries(SURFACES))
      describe(`${engineName}: ${surfaceName}`, () => {
        for (const scale of SCALES)
          for (const width of WIDTHS)
            test(`at ${width} px, ${scale}x: no control over another, nothing outside the card`, async () => {
              const page = await browsers.get(engineName)!.newPage({ viewport: { width, height: surface.height } });
              try {
                await page.goto(stageURL(surface));
                await ready(page);
                if (scale !== 1)
                  await page.evaluate((zoom) => {
                    // The composer's size, as Settings sets it (NewTabScreen.gallery.ts `density-*`).
                    const root = document.documentElement.style;
                    for (const key of ["composer-zoom", "density-scale", "density-text-scale"])
                      root.setProperty(`--cmux-${key}`, String(zoom));
                    root.setProperty("--cmux-interface-scale", String(Math.max(1, zoom)));
                    root.setProperty("--cmux-row-text-scale", String(zoom));
                    root.setProperty("--cmux-row-icon-scale", String(Math.round(16.5 * zoom * 2) / 2 / 16.5));
                    window.dispatchEvent(new Event("cmux-ui-scale-change"));
                  }, scale);
                // Two frames for the fits' observers to settle after the resize.
                await page.evaluate(
                  () => new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(() => done(null)))),
                );
                const report = await page.evaluate(inkProblems, [surface.card, surface.scope, surface.owners] as [
                  string,
                  string | null,
                  string,
                ]);
                const missing = await page.evaluate(
                  (selectors) =>
                    selectors.filter((selector) => {
                      const element = document.querySelector(selector);
                      if (!element) return true;
                      const box = element.getBoundingClientRect();
                      return box.width < 1 || box.height < 1 || getComputedStyle(element).visibility === "hidden";
                    }),
                  surface.stays,
                );
                // Hide and Panel, or the More menu they fold into: one of the two always draws.
                const tools =
                  surfaceName !== "composer hat" ||
                  (await page.evaluate(() =>
                    [".acpmux-crown__tool-set .acpmux-crown__tool", ".acpmux-crown__more"].some((selector) => {
                      const element = document.querySelector(selector);
                      return element !== null && element.getBoundingClientRect().width >= 1;
                    }),
                  ));
                console.log(
                  `${engineName} ${surfaceName} @${width}x${scale}: ${report.inks} inks, ${report.problems.length} problems`,
                );
                expect(report.error).toBeUndefined();
                expect(report.inks).toBeGreaterThan(3);
                expect(report.problems).toEqual([]);
                expect(missing).toEqual([]);
                expect(tools).toBe(true);
              } finally {
                await page.close();
              }
            });
      });

  for (const [engineName] of engines)
    test(`${engineName}: an open hat brings back its status after the same pane narrows and widens`, async () => {
      const surface = { ...SURFACES["composer hat"]!, variant: "swarm-open" };
      const page = await browsers.get(engineName)!.newPage({ viewport: { width: 760, height: surface.height } });
      try {
        await page.goto(stageURL(surface));
        await ready(page);
        await page.locator(".acpmux-crown__row").first().waitFor();
        const title = page.locator(".acpmux-crown__bar .acpmux-crown__name");
        await title.waitFor();
        const summary = await title.innerText();
        expect(summary).toContain("12 subagents working");
        await page.setViewportSize({ width: 220, height: surface.height });
        await title.waitFor({ state: "hidden", timeout: 3000 });
        await page.setViewportSize({ width: 760, height: surface.height });
        await title.waitFor({ state: "visible", timeout: 3000 });
        expect(await title.innerText()).toBe(summary);
        expect(await page.locator(".acpmux-crown__row").first().isVisible()).toBe(true);
      } finally {
        await page.close();
      }
    });

  test("the hat at 600 px gives nothing up; at 320 px and 1.5x it takes its steps in order", async () => {
    const browser = browsers.values().next().value!;
    const surface = SURFACES["composer hat"]!;
    const fitAt = async (width: number, zoom: number) => {
      const page = await browser.newPage({ viewport: { width, height: surface.height } });
      try {
        await page.goto(stageURL(surface));
        await ready(page);
        await page.evaluate((zoom) => {
          const root = document.documentElement.style;
          for (const key of ["composer-zoom", "density-scale", "density-text-scale"])
            root.setProperty(`--cmux-${key}`, String(zoom));
          root.setProperty("--cmux-row-text-scale", String(zoom));
          window.dispatchEvent(new Event("cmux-ui-scale-change"));
        }, zoom);
        await page.evaluate(
          () => new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(() => done(null)))),
        );
        return await page.evaluate(() => document.querySelector<HTMLElement>(".acpmux-crown__bar")?.dataset.fit ?? "");
      } finally {
        await page.close();
      }
    };
    expect(await fitAt(600, 1)).toBe("");
    const narrow = (await fitAt(320, 1.5)).split(" ");
    // Steps are taken in order: the first ones, never one past a step not taken.
    expect(narrow[0]).toBe("name");
    expect(["name", "units2", "units1", "tools", "time"].slice(0, narrow.length)).toEqual(narrow);
  });
});
