// cmux-web-test-timeout: 240
// A Settings search shows its results, in real engines (headless Chromium and WebKit from
// Playwright) on the settings dev server with the in-memory mock (`?mock`):
// - the matching rows are visible. Regression: Tailwind's `collapse` utility
//   (`visibility: collapse`) matched the page's open/close class, so a search showed an empty pane;
// - the groups without a match are not drawn, so they take no space. Regression: the refined look's
//   group margin outranked the closed group's, so each hidden group left a gap above the matches;
// - nothing moves: a keystroke's results show at once (no transition runs after a search), and the
//   key that ends it shows the category page at once. Regression: the sidebar link of the page shown
//   faded its color out as a search started and back in as it ended (a 120 ms transition), frames of
//   work for each such key;
// - a query without a match says so;
// - a key draws the matching groups and rows near the viewport (and the last match, for End), never
//   every match: a category or group past the viewport waits as one box as tall as its rows, so the
//   results do not move as they draw, and Up and Down step onto it. Regressions (Lawrence 2026-12-02, "search
//   in settings feels laggy"): every row any earlier search had drawn stayed drawn, so a one-letter
//   search, which matches most of the 300+ settings, drew them all again; then a slot per row (and
//   per non-matching row, hidden) still cost the first letter 25 ms in the app.
//
// The engines come from `playwright install chromium webkit`. Where one is not installed, its
// cases are skipped and say so.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type BrowserType, type Page } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("ssl-diag.test.ts", async () => {
  setDefaultTimeout(120_000);
  const webviews = path.resolve(import.meta.dir, "..");
  const engines: [string, BrowserType][] = [];
  for (const engine of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as [string, BrowserType][]) {
    try {
      await (await engine[1].launch({ headless: true, timeout: 30_000 })).close();
      engines.push(engine);
    } catch {
      console.warn(`settings-search-results: skipping ${engine[0]} (run \`bunx playwright install ${engine[0]}\`)`);
    }
  }

  const { createServer } = await import("vite");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let base = "";
  // The page's utility classes, compiled as the app build does (the settings dev server compiles none).
  let utilities = "";

  beforeAll(async () => {
    if (engines.length === 0) return;
    const { compileTailwind } = await import("../scripts/agent-pane/tailwindCompile.mjs");
    utilities = await compileTailwind(path.join(webviews, "src/pages/settings/tailwind.css"));
    // The settings dev server, in this process: `listen()` resolves once it takes requests.
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.settings-page.mjs"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    base = `http://127.0.0.1:${(vite.httpServer!.address() as { port: number }).port}`;
    await warmViteServer(vite, "/");
  }, 180_000);

  afterAll(async () => {
    await vite?.close();
  });

  /** Types `query` into the search field and waits until the results have settled. */
  const search = async (page: Page, query: string) => {
    await page.goto(`${base}/?mock`);
    await page.addStyleTag({ content: utilities });
    await page.waitForSelector("[data-settings-search]");
    // The loaded page settles first: a sidebar badge pops in (120 ms) when the page's data arrives,
    // and a search typed under it would be charged with its motion.
    await page.waitForFunction(() => document.getAnimations().every((animation) => animation.playState !== "running"));
    await page.fill("[data-settings-search]", query);
    await page.waitForSelector("[data-search-results]");
    // The rows near the viewport draw (nearViewport.ts) within two frames.
    await page.evaluate(
      () => new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(() => done(null)))),
    );
  };

  test("diag", async () => {
    const browser = await chromium.launch({ headless: true });
    try {
      const page = await browser.newPage({ viewport: { width: 1100, height: 800 } });
      page.on("console", (m) => console.log("CONSOLE", m.type(), m.text().slice(0, 300)));
      page.on("pageerror", (e) => console.log("PAGEERROR", String(e).slice(0, 500)));
      await page.goto(`${base}/?mock`);
      await page.addStyleTag({ content: utilities });
      await page.waitForSelector("[data-settings-search]");
      await page.focus("[data-settings-search]");
      await page.evaluate(() => {
        const frames: unknown[] = [];
        (window as any).diag = frames;
        let left = 400;
        const tick = () => {
          const results = document.querySelector("[data-search-results]");
          if (results) {
            const main = document.querySelector("main.content");
            const r = (e: Element | null) => (e ? [...Object.values(e.getBoundingClientRect().toJSON())].map((n) => Math.round(n as number)).join(",") : "none");
            frames.push({
              main: r(main),
              results: r(results),
              swap: r(document.querySelector(".search-swap")),
              scrollTop: main?.scrollTop,
              sections: [...results.querySelectorAll(".result-section")].slice(0, 6).map((s) => `${s.getAttribute("data-section")}:${s.querySelector("[data-category-sketch]") ? "S" : "D"}:${r(s)}`),
              rows: results.querySelectorAll("[data-row-key]").length,
              slotSketch: results.querySelectorAll(".search-slot[data-sketch]").length,
              groupSketch: results.querySelectorAll("[data-group-sketch]").length,
            });
          }
          if (--left > 0 && frames.length < 8) requestAnimationFrame(tick);
        };
        requestAnimationFrame(tick);
      });
      await page.keyboard.type("cursor");
      await page.waitForFunction(() => (window as any).diag.length >= 8);
      console.log("DIAG " + JSON.stringify(await page.evaluate(() => (window as any).diag), null, 1));
    } finally {
      await browser.close();
    }
  });
});
