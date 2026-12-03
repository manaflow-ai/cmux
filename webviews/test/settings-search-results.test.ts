// cmux-web-test-timeout: 240
// A Settings search shows its results, in real engines (headless Chromium and WebKit from
// Playwright) on the settings dev server with the in-memory mock (`?mock`):
// - the matching rows are visible. Regression: Tailwind's `collapse` utility
//   (`visibility: collapse`) matched the page's open/close class, so a search showed an empty pane;
// - the groups without a match take no space. Regression: the refined look's group margin outranked
//   the closed group's, so each hidden group left a gap above the matches;
// - nothing moves: a keystroke's results show at once (no transition runs after a search);
// - a query without a match says so;
// - a key draws the matching rows near the viewport (and the last match, for End), never every
//   match: a row that stops matching drops its editor, and the rows past the viewport wait as
//   sketches as tall as the rows, so the results do not move as they draw. Regression (Lawrence
//   2026-12-02, "search in settings feels laggy"): every row any earlier search had drawn stayed
//   drawn, so a one-letter search, which matches most of the 300+ settings, drew them all again.
//
// The engines come from `playwright install chromium webkit`. Where one is not installed, its
// cases are skipped and say so.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type BrowserType, type Page } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("settings-search-results.test.ts", async () => {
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
    await page.fill("[data-settings-search]", query);
    await page.waitForSelector("[data-search-results]");
    // The rows near the viewport draw (nearViewport.ts) within two frames.
    await page.evaluate(
      () => new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(() => done(null)))),
    );
  };

  for (const [name, engine] of engines) {
    describe(name, () => {
      test("the matching rows are visible and the groups without a match take no space", async () => {
        const browser = await engine.launch({ headless: true });
        try {
          const page = await browser.newPage({ viewport: { width: 1100, height: 800 } });
          await search(page, "font");
          const state = await page.evaluate(() => {
            const sections = [...document.querySelectorAll(".result-section[data-open]")];
            const rows = sections.flatMap((section) => [
              ...section.querySelectorAll(".search-slot[data-open] [data-row-key]"),
            ]);
            const hidden = sections.flatMap((section) => [
              ...section.querySelectorAll(".group:not([data-open])"),
            ]);
            return {
              sections: sections.length,
              rows: rows.map((row) => ({
                key: row.getAttribute("data-row-key"),
                visibility: getComputedStyle(row).visibility,
                height: row.getBoundingClientRect().height,
              })),
              hiddenGroupSpace: hidden.map((group) => {
                const style = getComputedStyle(group);
                // A group without a box (display: none) takes no room, whatever its margins say.
                return style.display === "none"
                  ? 0
                  : group.getBoundingClientRect().height + parseFloat(style.marginTop) + parseFloat(style.marginBottom);
              }),
              moving: document.getAnimations().filter((animation) => animation.playState === "running").length,
            };
          });
          expect(state.sections).toBeGreaterThan(0);
          expect(state.rows.length).toBeGreaterThan(0);
          expect(state.rows.filter((row) => row.visibility !== "visible" || row.height === 0)).toEqual([]);
          expect(state.hiddenGroupSpace.length).toBeGreaterThan(0);
          expect(state.hiddenGroupSpace.filter((space) => space > 0)).toEqual([]);
          expect(state.moving).toBe(0);
        } finally {
          await browser.close();
        }
      });

      test("a search card draws its edges like a section card", async () => {
        const browser = await engine.launch({ headless: true });
        try {
          const page = await browser.newPage({ viewport: { width: 1100, height: 800 } });
          await search(page, "font");
          const cards = await page.evaluate(() =>
            [...document.querySelectorAll(".result-section[data-open] .group[data-open] .rows")].flatMap(
              (card) => {
                const shown = [...card.querySelectorAll(":scope > .search-slot[data-open] > .row")];
                // A card far below the viewport still holds sketches (rows not drawn yet): its edges
                // are drawn with its rows.
                if (shown.length === 0 || card.querySelector(":scope > .search-slot[data-sketch]")) return [];
                const style = (row: Element) => getComputedStyle(row);
                return {
                  group: card.closest("[data-group]")?.getAttribute("data-group"),
                  shown: shown.length,
                  // The card is the rounded, outlined box (look.css); its rows are square inside it.
                  cardRadius: style(card).borderTopLeftRadius,
                  // A hairline sits on top of each shown row after the first, drawn as a background
                  // line, so none sits over the first row or under the last.
                  firstLine: shown.length > 0 && style(shown[0]!).backgroundImage !== "none",
                  lastDivider: style(shown.at(-1)!).boxShadow,
                  missingLines: shown.slice(1).filter((row) => style(row).backgroundImage === "none").length,
                };
              },
            ),
          );
          expect(cards.length).toBeGreaterThan(0);
          expect(cards.some((card) => card.shown > 1)).toBe(true);
          // The divider under the last shown row drew a second line under the card's rounded edge.
          expect(cards.filter((card) => card.lastDivider !== "none")).toEqual([]);
          expect(cards.filter((card) => card.firstLine || card.missingLines > 0)).toEqual([]);
          expect(cards.filter((card) => card.cardRadius === "0px")).toEqual([]);
        } finally {
          await browser.close();
        }
      });

      test("a broad search draws the rows near the viewport, not every match", async () => {
        const browser = await engine.launch({ headless: true });
        try {
          const page = await browser.newPage({ viewport: { width: 1100, height: 800 } });
          // The results follow the key in a deferred render; then the rows near the viewport draw
          // (nearViewport.ts, SearchSlot) within a few frames.
          const settled = async (open: string) => {
            await page.waitForFunction(open);
            await page.evaluate(
              () =>
                new Promise((done) => {
                  let frames = 6;
                  const tick = () => (--frames === 0 ? done(null) : requestAnimationFrame(tick));
                  requestAnimationFrame(tick);
                }),
            );
          };
          const OPEN = 'document.querySelectorAll("[data-search-results] .search-slot[data-open]").length';
          const measure = () =>
            page.evaluate(() => {
              const slots = [...document.querySelectorAll<HTMLElement>("[data-search-results] .search-slot")];
              const drawn = (slot: Element) => slot.querySelector("[data-row-key]") !== null;
              const open = slots.filter((slot) => slot.hasAttribute("data-open"));
              const last = open.at(-1);
              // A sketch takes about a row's room (its title, summary and key), not an empty line, and
              // holds no text: some 200 sketches' words cost a one-letter key 40 ms in the app.
              const sketch = open.find((slot) => slot.hasAttribute("data-sketch"));
              const rowHeights = open
                .filter(drawn)
                .map((slot) => slot.getBoundingClientRect().height)
                .sort((a, b) => a - b);
              return {
                open: open.length,
                drawn: open.filter(drawn).length,
                lastDrawn: last ? drawn(last) : false,
                hiddenDrawn: slots.filter((slot) => !slot.hasAttribute("data-open") && drawn(slot)).length,
                // How far below the viewport's top the lowest drawn row but the last match starts, in viewports.
                lowest:
                  Math.max(
                    0,
                    ...open.filter((slot) => slot !== last && drawn(slot)).map((slot) => slot.getBoundingClientRect().top),
                  ) / innerHeight,
                sketchHeight: sketch?.getBoundingClientRect().height ?? 0,
                rowHeight: rowHeights[Math.floor(rowHeights.length / 2)] ?? 0,
                sketchText: sketch?.textContent ?? null,
              };
            });
          await search(page, "e");
          await settled(`${OPEN} > 100`);
          const broad = await measure();
          expect(broad.open).toBeGreaterThan(100);
          expect(broad.drawn).toBeGreaterThan(0);
          expect(broad.drawn).toBeLessThan(broad.open / 2);
          expect(broad.lastDrawn).toBe(true);
          // Rows near the viewport (the observer's margin) draw; drawn rows, taller than their
          // sketches, push the lowest of them a little further.
          expect(broad.lowest).toBeLessThan(4);
          expect(broad.sketchText).toBe("");
          expect(broad.sketchHeight).toBeGreaterThan(broad.rowHeight / 2);
          expect(broad.sketchHeight).toBeLessThan(broad.rowHeight * 2);
          // Down from the last drawn row steps onto the next match, not drawn yet: it draws and
          // takes the focus (keyboard.ts, SearchSlot), never skipping to a row further down.
          const target = await page.evaluate(() => {
            const open = [...document.querySelectorAll<HTMLElement>("[data-search-results] .search-slot[data-open]")];
            const at = open.findIndex((slot) => slot.hasAttribute("data-sketch"));
            const before = open[at - 1]?.querySelector<HTMLElement>("[data-row-key]");
            before?.focus();
            open[at]!.setAttribute("data-step-target", "");
            return before ? open[at]!.getAttribute("data-sketch") : null;
          });
          expect(target).not.toBeNull();
          await page.keyboard.press("ArrowDown");
          await page.waitForFunction(() => document.activeElement?.closest("[data-step-target]") != null);
          const stepped = await page.evaluate(() => ({
            row: document.activeElement?.getAttribute("data-row-key") ?? null,
            sketch: document.querySelector("[data-step-target]")?.hasAttribute("data-sketch") ?? null,
          }));
          expect(stepped.row).not.toBeNull();
          expect(stepped.sketch).toBe(false);
          // A narrower query: the rows that stop matching drop the editors the broad one drew.
          await page.fill("[data-settings-search]", "font family");
          await settled(`${OPEN} > 0 && ${OPEN} < 20`);
          const narrow = await measure();
          expect(narrow.hiddenDrawn).toBe(0);
          expect(narrow.drawn).toBe(narrow.open);
        } finally {
          await browser.close();
        }
      });

      test("a query without a match says No Results", async () => {
        const browser = await engine.launch({ headless: true });
        try {
          const page = await browser.newPage({ viewport: { width: 1100, height: 800 } });
          await search(page, "zzqxnomatch");
          const empty = await page.evaluate(() => {
            const line = document.querySelector("[data-search-results] > .empty")!;
            return {
              open: line.hasAttribute("data-open"),
              visibility: getComputedStyle(line).visibility,
              height: line.getBoundingClientRect().height,
            };
          });
          expect(empty.open).toBe(true);
          expect(empty.visibility).toBe("visible");
          expect(empty.height).toBeGreaterThan(0);
        } finally {
          await browser.close();
        }
      });
    });
  }
});
