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

  for (const [name, engine] of engines) {
    describe(name, () => {
      test("the matching rows are visible and the groups without a match are not drawn", async () => {
        const browser = await engine.launch({ headless: true });
        try {
          const page = await browser.newPage({ viewport: { width: 1100, height: 800 } });
          await search(page, "font");
          const state = await page.evaluate(() => {
            const sections = [...document.querySelectorAll(".result-section[data-open]")];
            const rows = sections.flatMap((section) => [
              ...section.querySelectorAll(".search-slot[data-open] [data-row-key]"),
            ]);
            // Groups and categories without a match draw nothing (SearchResults, GroupList).
            const hidden = [
              ...document.querySelectorAll(
                "[data-search-results] .group[data-group]:not([data-open]), [data-search-results] .result-section:not([data-open])",
              ),
            ];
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
          expect(state.hiddenGroupSpace).toEqual([]);
          expect(state.moving).toBe(0);
          // The key that ends the search: the category page shows, and nothing moves either.
          await page.fill("[data-settings-search]", "");
          await page.waitForSelector("[data-category-page][data-shown]");
          const moving = await page.evaluate(
            () => document.getAnimations().filter((animation) => animation.playState === "running").length,
          );
          expect(moving).toBe(0);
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
            [...document.querySelectorAll(".result-section[data-open] .group[data-open] .rows")].flatMap((card) => {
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
            }),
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

      test("a broad search draws the groups and rows near the viewport, not every match", async () => {
        const browser = await engine.launch({ headless: true });
        try {
          const page = await browser.newPage({ viewport: { width: 1100, height: 800 } });
          // The results follow the key in a deferred render; then the groups and rows near the
          // viewport draw (nearViewport.ts, SearchGroup, SearchSlot) within a few frames.
          const settled = async (ready: string) => {
            await page.waitForFunction(ready);
            await page.evaluate(
              () =>
                new Promise((done) => {
                  let frames = 6;
                  // raf-read: only waits for the rows near the viewport to draw; the reads come after.
                  const tick = () => (--frames === 0 ? done(null) : requestAnimationFrame(tick));
                  requestAnimationFrame(tick);
                }),
            );
          };
          const MATCHES = 'Number(document.querySelector("[data-search-results]")?.getAttribute("data-matches") ?? 0)';
          const measure = () =>
            page.evaluate(() => {
              const results = document.querySelector<HTMLElement>("[data-search-results]")!;
              const slots = [...results.querySelectorAll<HTMLElement>(".search-slot")];
              const drawn = (slot: Element) => slot.querySelector("[data-row-key]") !== null;
              const boxes = [...results.querySelectorAll<HTMLElement>("[data-group-sketch]")];
              const last = slots.at(-1);
              // A sketch takes about its rows' room (their titles, summaries and keys), not an empty
              // line, and holds no text: some 200 sketches' words cost a one-letter key 40 ms in the app.
              const rowHeights = slots
                .filter(drawn)
                .map((slot) => slot.getBoundingClientRect().height)
                .sort((a, b) => a - b);
              const perRow = boxes.map(
                (box) => box.getBoundingClientRect().height / Number(box.style.getPropertyValue("--sketch-rows")),
              );
              return {
                matches: Number(results.getAttribute("data-matches")),
                slots: slots.length,
                drawn: slots.filter(drawn).length,
                boxes: boxes.length,
                categoryBoxes: results.querySelectorAll("[data-category-sketch]").length,
                lastDrawn: last ? drawn(last) && !last.closest(".group")?.nextElementSibling : false,
                // How far below the viewport's top the lowest drawn row but the last group's starts, in viewports.
                lowest:
                  Math.max(
                    0,
                    ...slots
                      .filter((slot) => slot.closest(".group") !== last?.closest(".group") && drawn(slot))
                      .map((slot) => slot.getBoundingClientRect().top),
                  ) / innerHeight,
                boxRowHeights: [Math.min(...perRow), Math.max(...perRow)],
                rowHeight: rowHeights[Math.floor(rowHeights.length / 2)] ?? 0,
                sketchText: [...boxes, ...slots.filter((slot) => !drawn(slot))].map((box) => box.textContent).join(""),
              };
            });
          await search(page, "e");
          await settled(`${MATCHES} > 100`);
          const broad = await measure();
          expect(broad.matches).toBeGreaterThan(100);
          // The far groups are one box each; the near ones hold a slot per matching row.
          expect(broad.boxes).toBeGreaterThan(5);
          expect(broad.slots).toBeLessThan(broad.matches / 2);
          expect(broad.drawn).toBeGreaterThan(0);
          expect(broad.lastDrawn).toBe(true);
          // Groups near the viewport (the observer's margin) draw; drawn rows, taller than their
          // sketches, push the lowest of them a little further.
          expect(broad.lowest).toBeLessThan(4);
          expect(broad.sketchText).toBe("");
          expect(broad.boxRowHeights[0]).toBeGreaterThan(broad.rowHeight / 2);
          expect(broad.boxRowHeights[1]).toBeLessThan(broad.rowHeight * 2);
          // The far categories are one box each (SearchCategory), not a box per group.
          expect(broad.categoryBoxes).toBeGreaterThan(0);
          const STOPS =
            "[data-search-results] [data-row-key], [data-search-results] .search-slot[data-sketch], [data-search-results] [data-group-sketch]";
          // Down from the last drawn row before a box (a group's or a category's) steps onto that
          // box: it draws and its first row takes the focus (keyboard.ts, SearchGroup or
          // SearchCategory, whose first group's box hands it on), never a row further down.
          // The page links a one-letter search names fill a short window, so its rows start below the
          // screen: scroll them in, as a person would, and let them draw.
          await page.evaluate(() =>
            document.querySelector("[data-search-results] .result-section")!.scrollIntoView({ block: "start" }),
          );
          await settled(`${MATCHES} > 100`);
          const down = await page.evaluate(async (selector) => {
            const stops = () => [...document.querySelectorAll<HTMLElement>(selector)];
            // The first box after a row (the page links above the results can push every row below
            // the screen, where whole categories still wait as boxes).
            const firstBox = () =>
              stops().findIndex(
                (stop, index, all) =>
                  index > 0 &&
                  stop.hasAttribute("data-group-sketch") &&
                  !all[index - 1]!.hasAttribute("data-group-sketch"),
              );
            // The rows before the first box draw on screen or near it; a row still a sketch there
            // draws as it takes the focus (SearchSlot, in React's next microtask; a frame here), so
            // the stop before the box is a drawn row.
            for (let guard = 0; guard < 50; guard += 1) {
              const at = firstBox();
              const before = stops()[at - 1];
              if (at < 1 || !before?.matches(".search-slot[data-sketch]")) break;
              before.focus({ preventScroll: true });
              // raf-read: only waits for the row a focused sketch draws (React's next microtask); nothing is read here.
              await new Promise((done) => requestAnimationFrame(done));
            }
            const at = firstBox();
            const all = stops();
            if (at < 1 || !all[at - 1]!.hasAttribute("data-row-key"))
              return {
                at,
                stops: all
                  .slice(0, 40)
                  .map((stop) =>
                    stop.hasAttribute("data-category-sketch")
                      ? "C"
                      : stop.hasAttribute("data-group-sketch")
                        ? "G"
                        : stop.hasAttribute("data-row-key")
                          ? "R"
                          : "S",
                  )
                  .join(""),
              };
            all[at - 1]!.focus({ preventScroll: true });
            (all[at]!.closest(".group") ?? all[at]!.closest(".result-section"))!.setAttribute("data-step-target", "");
            all[at]!.setAttribute("data-step-box", "");
            return all[at - 1]!.getAttribute("data-row-key");
          }, STOPS);
          expect(down).toEqual(expect.any(String));
          await page.keyboard.press("ArrowDown");
          await page.waitForFunction(() => document.activeElement?.closest("[data-step-target]") != null);
          const stepped = await page.evaluate(() => {
            const target = document.querySelector("[data-step-target]")!;
            target.removeAttribute("data-step-target");
            return {
              row: document.activeElement?.getAttribute("data-row-key") ?? null,
              first: target.querySelector("[data-row-key]") === document.activeElement,
              box: document.querySelector("[data-step-box]") !== null,
            };
          });
          expect(stepped.row).not.toBeNull();
          expect(stepped.first).toBe(true);
          expect(stepped.box).toBe(false);
          // Up from the last group's first row onto the box above it (a group's or a category's): it
          // draws and its last row takes the focus.
          const up = await page.evaluate((selector) => {
            const stops = [...document.querySelectorAll<HTMLElement>(selector)];
            const groups = [...document.querySelectorAll<HTMLElement>("[data-search-results] .group")];
            const first = groups.at(-1)!.querySelector<HTMLElement>("[data-row-key]")!;
            const box = stops[stops.indexOf(first) - 1];
            if (!box?.hasAttribute("data-group-sketch")) return null;
            (box.closest(".group") ?? box.closest(".result-section"))!.setAttribute("data-step-target", "");
            first.focus({ preventScroll: true });
            return box.hasAttribute("data-category-sketch") ? "category" : "group";
          }, STOPS);
          expect(up).not.toBeNull();
          await page.keyboard.press("ArrowUp");
          await page.waitForFunction(() => document.activeElement?.closest("[data-step-target]") != null);
          const climbed = await page.evaluate(() => {
            const target = document.querySelector("[data-step-target]")!;
            const rows = [...target.querySelectorAll("[data-row-key]")];
            return { last: rows.at(-1) === document.activeElement, rows: rows.length };
          });
          expect(climbed.rows).toBeGreaterThan(0);
          expect(climbed.last).toBe(true);
          // A category's box that takes the focus draws its groups and hands the focus on to its first
          // row, through its first group's box when that group is not drawn yet.
          const entered = await page.evaluate(() => {
            const box = document.querySelector<HTMLElement>("[data-search-results] [data-category-sketch]");
            if (!box) return null;
            const section = box.closest(".result-section")!;
            // From nowhere: a box takes the focus from its top unless the focus came from below.
            (document.activeElement as HTMLElement | null)?.blur();
            box.focus({ preventScroll: true });
            return { section: section.getAttribute("data-section") };
          });
          expect(entered).not.toBeNull();
          await page.waitForFunction(
            (id) =>
              document.activeElement?.matches("[data-row-key]") === true &&
              document.activeElement.closest(`[data-search-results] .result-section[data-section="${id}"]`) != null,
            entered!.section,
          );
          const handed = await page.evaluate((id) => {
            const section = document.querySelector(`[data-search-results] .result-section[data-section="${id}"]`)!;
            return {
              first: section.querySelector("[data-row-key]") === document.activeElement,
              box: section.querySelector("[data-category-sketch]") !== null,
            };
          }, entered!.section);
          expect(handed).toEqual({ first: true, box: false });
          // A narrower query: only its matching rows have slots, and they all draw.
          await page.fill("[data-settings-search]", "font family");
          await settled(`${MATCHES} > 0 && ${MATCHES} < 20`);
          const narrow = await measure();
          expect(narrow.slots).toBeLessThanOrEqual(narrow.matches);
          expect(narrow.boxes).toBe(0);
          expect(narrow.drawn).toBe(narrow.slots);
          // A group's box is as tall as its rows' sketches together, also in a look whose rows are
          // taller than one line's sketch (review, 2026-12-03: the two summed the lines differently,
          // so a box drawing above the viewport moved what it shows).
          const parity = await page.evaluate(() => {
            const rows = document.querySelector("[data-search-results] .rows")!;
            return ["0px", "120px"].map((tall) => {
              const probe = document.createElement("div");
              probe.className = "rows";
              probe.style.setProperty("--look-row-min-h", tall);
              probe.innerHTML =
                [1, 3, 4].map((lines) => `<div class="search-slot" data-sketch="${lines}"></div>`).join("") +
                '<div class="group-sketch" style="--sketch-rows: 3; --sketch-more-lines: 5"></div>';
              rows.after(probe);
              const height = (element: Element) => parseFloat(getComputedStyle(element).height);
              const slots = [...probe.querySelectorAll(".search-slot")].reduce((sum, slot) => sum + height(slot), 0);
              const box = height(probe.querySelector(".group-sketch")!);
              probe.remove();
              return Math.round(Math.abs(box - slots));
            });
          });
          expect(parity).toEqual([0, 0]);
          // A category's box is as tall as its groups would be as boxes, in the page's look: a titled
          // group not drawn yet (its title, its card's border, its box and its spacing below) against
          // a category box of that one group (review, 2026-12-03: the box took the base look's spacing).
          await page.fill("[data-settings-search]", "e");
          await settled(`${MATCHES} > 100`);
          const categoryParity = await page.evaluate(() => {
            const box = [...document.querySelectorAll<HTMLElement>("[data-search-results] .group .group-sketch")].find(
              (sketch) => sketch.closest(".group")!.querySelector(".group-title") !== null,
            );
            if (!box) return null;
            const group = box.closest<HTMLElement>(".group")!;
            const probe = document.createElement("div");
            probe.className = "category-sketch";
            probe.style.setProperty("--sketch-groups", "1");
            probe.style.setProperty("--sketch-titled", "1");
            probe.style.setProperty("--sketch-rows", box.style.getPropertyValue("--sketch-rows"));
            probe.style.setProperty("--sketch-more-lines", box.style.getPropertyValue("--sketch-more-lines") || "0");
            group.after(probe);
            const drawn = group.getBoundingClientRect().height + parseFloat(getComputedStyle(group).marginBottom);
            const sketched = probe.getBoundingClientRect().height;
            probe.remove();
            return Math.round(Math.abs(drawn - sketched));
          });
          expect(categoryParity).not.toBeNull();
          expect(categoryParity!).toBeLessThanOrEqual(2);
        } finally {
          await browser.close();
        }
      });

      test("a key paints its on-screen rows in its first frame, and nothing on screen moves after it", async () => {
        const browser = await engine.launch({ headless: true });
        try {
          // A tall window shows more rows than a fixed count of first rows would draw.
          const page = await browser.newPage({ viewport: { width: 1100, height: 1600 } });
          await page.goto(`${base}/?mock`);
          await page.addStyleTag({ content: utilities });
          await page.waitForSelector("[data-settings-search]");
          await page.waitForFunction(() =>
            document.getAnimations().every((animation) => animation.playState !== "running"),
          );
          await page.focus("[data-settings-search]");
          type Frame = { query: string; sketches: number; rows: string[] };
          // Each frame, before it paints (requestAnimationFrame), once the results show `query`: the
          // sketches on screen in the results and the rows on screen with their places. The observer
          // reports only after a paint, so a row it alone drew showed an empty box for a frame.
          const record = (query: string) =>
            page.evaluate((query) => {
              const frames: Frame[] = [];
              (window as unknown as { searchFrames: Frame[] }).searchFrames = frames;
              let left = 300;
              const tick = () => {
                const results = document.querySelector("[data-search-results]");
                const field = document.querySelector<HTMLInputElement>("[data-settings-search]")!;
                // The results of `query`: their marked texts read it (the results follow the field in a
                // deferred render).
                const mark = results?.querySelector("[data-row-key] mark");
                if (results && field.value === query && mark?.textContent?.toLowerCase() === query) {
                  const view = document.querySelector("main.content")!.getBoundingClientRect();
                  const onScreen = (element: Element) => {
                    const box = element.getBoundingClientRect();
                    return box.height > 0 && box.bottom > view.top && box.top < view.bottom;
                  };
                  frames.push({
                    query,
                    sketches: [...results.querySelectorAll(".search-slot[data-sketch], [data-group-sketch]")].filter(
                      onScreen,
                    ).length,
                    rows: [...results.querySelectorAll("[data-row-key]")]
                      .filter(onScreen)
                      .map(
                        (row) => `${row.getAttribute("data-row-key")}@${Math.round(row.getBoundingClientRect().top)}`,
                      ),
                  });
                }
                // raf-read: the sampler reads what each frame is about to paint, before the paint, by design: a box on screen then is a box the person sees.
                if (--left > 0 && frames.length < 8) requestAnimationFrame(tick);
              };
              requestAnimationFrame(tick);
            }, query);
          const frames = async () => {
            await page.waitForFunction(
              () => (window as unknown as { searchFrames: unknown[] }).searchFrames.length >= 8,
            );
            return page.evaluate(() => (window as unknown as { searchFrames: Frame[] }).searchFrames);
          };
          // A first letter, then a key that narrows the search (the boxes below the matches it takes
          // out move up into view).
          for (const [typed, query] of [
            ["f", "f"],
            ["t", "font"],
          ] as const) {
            if (query === "font") {
              await page.keyboard.type("on");
              await page.waitForFunction(
                () => document.querySelector<HTMLInputElement>("[data-settings-search]")!.value === "fon",
              );
              // The results follow the field in a deferred render: a few frames for "fon" to settle.
              await page.evaluate(
                () =>
                  new Promise((done) => {
                    let frames = 6;
                    // raf-read: only waits a few frames for the deferred results of "fon" to settle; nothing is read here.
                    const tick = () => (--frames === 0 ? done(null) : requestAnimationFrame(tick));
                    requestAnimationFrame(tick);
                  }),
              );
            }
            await record(query);
            await page.keyboard.type(typed);
            const seen = await frames();
            const [first] = seen;
            expect(first!.rows.length).toBeGreaterThan(0);
            expect(seen.map((frame) => `${frame.query}: ${frame.sketches}`)).toEqual(seen.map(() => `${query}: 0`));
            expect(seen.filter((frame) => frame.rows.join() !== first!.rows.join())).toEqual([]);
          }
          // Down from the field selects the first result, a drawn row.
          await page.focus("[data-settings-search]");
          await page.keyboard.press("ArrowDown");
          const selected = await page.evaluate(() => ({
            focused: document.activeElement?.closest("[data-row-key]")?.getAttribute("data-row-key") ?? null,
            first: document.querySelector("[data-search-results] [data-row-key]")?.getAttribute("data-row-key"),
          }));
          expect(selected.focused).toBe(selected.first!);
        } finally {
          await browser.close();
        }
      });

      test("a search result's switch and menu look the same before and after they draw", async () => {
        const browser = await engine.launch({ headless: true });
        try {
          // Tall enough that both rows show on screen, where a search draws its rows.
          const page = await browser.newPage({ viewport: { width: 1100, height: 1600 } });
          await search(page, "cursor");
          // Each control's boxes and paint, from the row's control slot down (editors/EditorFace.tsx).
          const look = (key: string) =>
            page.evaluate((key) => {
              const row = document.querySelector(`[data-search-results] [data-row-key="${key}"]`)!;
              const slot = row.querySelector(".row-control")!;
              const origin = slot.getBoundingClientRect();
              // What draws: a box wider and taller than a pixel (the switch's form input is a
              // visually hidden 1 px box, and the menu's native mirror is hidden).
              const shown = [...slot.querySelectorAll<HTMLElement>("*")].filter((node) => {
                const box = node.getBoundingClientRect();
                return box.width > 1 && box.height > 1 && getComputedStyle(node).visibility === "visible";
              });
              return {
                face: row.querySelector("[data-face]") !== null,
                slot: [origin.width, origin.height],
                parts: shown.map((node) => {
                  const box = node.getBoundingClientRect();
                  const style = getComputedStyle(node);
                  return {
                    name: node.className,
                    box: [box.left - origin.left, box.top - origin.top, box.width, box.height].map((n) =>
                      Math.round(n),
                    ),
                    paint: [
                      style.backgroundColor,
                      style.color,
                      style.borderRadius,
                      style.boxShadow,
                      style.translate,
                    ].join(" "),
                    text: node.childElementCount === 0 ? node.textContent : "",
                  };
                }),
              };
            }, key);
          for (const key of ["browser.showAgentCursor", "editor.cursorStyle"]) {
            const before = await look(key);
            expect(before.face).toBe(true);
            await page.hover(`[data-search-results] [data-row-key="${key}"] .row-title`);
            await page.waitForFunction(
              (key) => !document.querySelector(`[data-search-results] [data-row-key="${key}"] [data-face]`),
              key,
            );
            // The hover's own paint (a row's hover fill) is not the face's: move away first.
            await page.mouse.move(0, 0);
            await page.evaluate(
              () => new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(() => done(null)))),
            );
            const after = await look(key);
            expect(after.face).toBe(false);
            expect(after.slot).toEqual(before.slot);
            expect(after.parts).toEqual(before.parts);
          }
        } finally {
          await browser.close();
        }
      });

      test("the category page a search hides takes no room, no focus and no Tab stop, and shows again as it was", async () => {
        const browser = await engine.launch({ headless: true });
        try {
          const page = await browser.newPage({ viewport: { width: 1100, height: 800 } });
          await search(page, "font");
          const hidden = await page.evaluate(() => {
            const swap = document.querySelector<HTMLElement>("[data-category-page]")!;
            const control = swap.querySelector<HTMLElement>("button, input, [tabindex='0']");
            control?.focus();
            return {
              height: swap.getBoundingClientRect().height,
              hasControl: control !== null,
              focused: control !== null && document.activeElement === control,
            };
          });
          // Kept laid out but skipped (layout.css content-visibility): no room, no focus.
          expect(hidden.height).toBe(0);
          expect(hidden.hasControl).toBe(true);
          expect(hidden.focused).toBe(false);
          // Tab from the field never lands on the hidden page.
          await page.focus("[data-settings-search]");
          for (let step = 0; step < 6; step += 1) {
            await page.keyboard.press("Tab");
            const onPage = await page.evaluate(
              () => document.activeElement?.closest("[data-category-page]:not([data-shown])") != null,
            );
            expect(onPage).toBe(false);
          }
          await page.fill("[data-settings-search]", "");
          await page.waitForSelector("[data-category-page][data-shown]");
          const shown = await page.evaluate(
            () => document.querySelector("[data-category-page]")!.getBoundingClientRect().height,
          );
          expect(shown).toBeGreaterThan(0);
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
