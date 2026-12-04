// l10n-allow-file: test fixture prompts, not shipped UI.
// The prompt rail's count-only ("pending") ticks load what they stand for: a hover shows the prompt's
// words, and a click lands on the prompt however far back it is. Leo, 2026-11-03: "the hover previews
// ... aren't loading past the first bits", and "just showing all these doesn't mean anything if i
// can't jump to them... i need to be able to jump to them/the stuff should load after".
//
// A long chat opens with only its recent prompts held and the summary's count naming the rest. The
// prompt index (`loadPromptIndex`, the pane client's one read of every prompt's seq and words) names
// the pending ticks; the rail asks for it when the pointer reaches the rail (so a click that follows
// waits on one read, not the index and then its page) or a pending tick is hovered or clicked, at most once in
// flight however many ticks the pointer crosses, and a click then reads history straight through to
// the prompt instead of one page per older prompt.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { installPaintedFrames } from "./support/paintedFrames";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("thread-rail-pending-load.test.ts", async () => {
  setDefaultTimeout(120_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("thread-rail-pending-load: skipping (run `bunx playwright install chromium`)");
    describe.skip("thread rail pending load", () => test("chromium", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;
  beforeAll(async () => {
    vite = await createServer({
      root: webviews,
      configFile: path.join(webviews, "vite.config.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/test/browser/thread-minimap.html");
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  type Row = { id: string; kind: string; text?: string; version: number; at: number; [key: string]: unknown };
  const row = (id: string, kind: string, text?: string, extra: Record<string, unknown> = {}): Row => ({
    id,
    kind,
    text,
    version: 1,
    at: 1,
    ...extra,
  });
  const TOTAL = 60;
  const HELD = 12;
  /// Prompt n's turn (1-based): its prompt is `user-<n>`, so its seq is n.
  const turn = (n: number) => [
    row(`user-${n}`, "user", `Question number ${n} about the rail.`),
    row(`answer-${n}`, "assistant", `Answer ${n}.\n\nA second paragraph so the turn has some height.`),
    row(`summary-${n}`, "turnSummary", undefined, { status: "completed", durationMs: 1_000 }),
  ];
  const heldRows = (held: number) => Array.from({ length: held }, (_, index) => turn(TOTAL - held + 1 + index)).flat();
  const indexRows = (held: number) =>
    Array.from({ length: TOTAL - held }, (_, index) =>
      row(`user-${index + 1}`, "user", `Question number ${index + 1} about the rail.`),
    );

  /// `indexPage`: the fake index reads as direct.ts's did before the fix's client half: the first ask names only
  /// the newest `indexPage` prompts and answers true (the open's one page), each later ask names the rest.
  /// `neverNames`: the index answers true and names none (a prompt it lacks), so the tick stays pending.
  const paneStrings = {
    en: (await import("../src/agent-session/acpmux/generated/strings.json")).default.en,
  };
  async function open({ indexPage, neverNames }: { indexPage?: number; neverNames?: boolean } = {}): Promise<Page> {
    const { port } = vite!.httpServer!.address() as { port: number };
    const page = await browser!.newPage({ viewport: { width: 1280, height: 820 } });
    await page.emulateMedia({ reducedMotion: "reduce" });
    await installPaintedFrames(page);
    // The shipped pane's head installs its strings (acpmux/i18n.ts); this page has no such head, so the test
    // does, as test/preload.ts does for jsdom: the card's words are the catalog's, not its keys.
    await page.addInitScript((table) => {
      (window as unknown as { __cmuxPaneStrings?: unknown }).__cmuxPaneStrings = table;
    }, paneStrings);
    await page.goto(`http://127.0.0.1:${port}/test/browser/thread-minimap.html`);
    await page.waitForFunction(() => "__showRows" in window);
    // The pane client, as direct.ts answers the rail: the prompt index names every prompt older than
    // the held ones after a short read (counted in `__indexReads`), and a read through a seq holds
    // every prompt from it on (counted in `__loads`). Both answers reach the transcript in a later
    // task, as a snapshot does.
    await page.evaluate(
      ({ all, index, total, held, indexPage, neverNames }) => {
        const state = window as unknown as {
          __indexReads: number;
          __loads: number[];
          __extra: Record<string, unknown>;
          __rows: unknown[];
          __showRows(rows: unknown, extra: unknown): void;
          __setLoadThrough(load: (seq: number) => Promise<boolean>): void;
          __setPromptIndex(read: () => Promise<boolean>): void;
        };
        state.__indexReads = 0;
        state.__loads = [];
        state.__rows = all.slice((total - held) * 3);
        state.__extra = { promptCount: total };
        state.__setPromptIndex(() => {
          state.__indexReads += 1;
          return new Promise<boolean>((done) =>
            // fixed-wait: the fake client's index read takes a moment, as acpmux's does, so the card opens pending first.
            setTimeout(() => {
              if (!neverNames) {
                const first = state.__indexReads === 1 && indexPage !== undefined;
                state.__extra = first ? { earlier: index.slice(-indexPage), promptCount: total } : { earlier: index };
                state.__showRows(state.__rows, state.__extra);
              }
              done(true);
            }, 60),
          );
        });
        state.__setLoadThrough((seq) => {
          state.__loads.push(seq);
          return new Promise<boolean>((done) =>
            // fixed-wait: the read's rows reach the transcript in a later task, as a snapshot does.
            setTimeout(() => {
              state.__rows = all.slice((seq - 1) * 3);
              state.__extra = seq > 1 ? { earlier: index.slice(0, seq - 1) } : {};
              state.__showRows(state.__rows, state.__extra);
              done(true);
            }, 0),
          );
        });
        state.__showRows(state.__rows, state.__extra);
      },
      { all: heldRows(TOTAL), index: indexRows(HELD), total: TOTAL, held: HELD, indexPage, neverNames },
    );
    await page.waitForSelector("[data-tick]");
    await settle(page);
    return page;
  }
  const settle = (page: Page) =>
    page.evaluate(() => new Promise<void>((done) => requestAnimationFrame(() => requestAnimationFrame(() => done()))));
  /// The reader wheels the rail up to the oldest prompts. Sixty prompts overflow the rail's one height
  /// (#34666), which opens on the latest ones and draws only the ticks in its view (tickWindow.ts), so
  /// an old prompt's tick is there only once the list is scrolled to it. The wheel marks the rail as
  /// the reader's (`railBrowsing`), so it stays where they put it (as threadMinimapUnheld.gallery.ts).
  async function showOldest(page: Page) {
    await page.evaluate(() => {
      const list = document.querySelector<HTMLElement>(".acpmux-minimap__list")!;
      list.dispatchEvent(new WheelEvent("wheel", { deltaY: -1, bubbles: true }));
      list.scrollTop = 0;
    });
    await page.waitForSelector('[data-tick="0"]');
    await settle(page);
  }
  const tickAt = (page: Page, index: number) =>
    page.evaluate((at) => {
      const rect = document.querySelector<HTMLElement>(`[data-tick="${at}"]`)!.getBoundingClientRect();
      return { x: rect.left + 8, y: rect.top + rect.height / 2 };
    }, index);
  const tops = (page: Page) =>
    page.evaluate(() =>
      Array.from(document.querySelectorAll<HTMLElement>("[data-tick]")).map(
        (tick) => `${tick.dataset.tick}@${Math.round(tick.getBoundingClientRect().top * 10) / 10}`,
      ),
    );
  /// RAIL_SHOT_DIR set: a picture of the hovered tick AT, the rail around it and the card open on it, for the
  /// PR's before and after.
  const shot = async (page: Page, name: string, at: { x: number; y: number }) => {
    const dir = process.env.RAIL_SHOT_DIR;
    if (!dir) return;
    await settle(page);
    await page.screenshot({
      path: path.join(dir, `${name}.png`),
      clip: { x: 0, y: Math.max(0, at.y - 100), width: 700, height: 200 },
    });
  };
  const cardText = (page: Page) =>
    page.evaluate(() => document.querySelector(".acpmux-minimap__card .acpmux-minimap__prompt")?.textContent ?? "");

  test("hovering a far pending tick shows that prompt's words", async () => {
    const page = await open();
    try {
      // Prompt 3's tick: the chat holds prompts 49 to 60, and the count names the rest.
      await showOldest(page);
      const at = await tickAt(page, 2);
      await page.mouse.move(at.x, at.y);
      await page.waitForSelector(".acpmux-minimap__card");
      await page.waitForFunction(
        () =>
          document
            .querySelector(".acpmux-minimap__card .acpmux-minimap__prompt")
            ?.textContent?.includes("Question number 3 ") === true,
        undefined,
        { timeout: 3_000 },
      );
      expect(await cardText(page)).toContain("Question number 3 ");
      expect(
        await page.evaluate(() => document.querySelector(".acpmux-minimap__card")!.hasAttribute("data-pending")),
      ).toBe(false);
    } finally {
      await page.close();
    }
  });

  // Leo, 2026-12-04: "THESE NEVER LOAD IN THE SCROLL RAIL WHY THEY NEED TO BE ABLE TO LOAD" / "i mean previews
  // past the first page". The pointer reaching the rail asked once; that ask answered true after the index's
  // newest page, the rail kept it for the chat, and every tick past that page stayed a skeleton card.
  test("hovering a tick several index pages back shows its words after the first page answered", async () => {
    const page = await open({ indexPage: 10 });
    try {
      await page.evaluate(() =>
        document
          .querySelector(".acpmux-minimap__list")!
          .dispatchEvent(new PointerEvent("pointerover", { bubbles: true, pointerType: "mouse" })),
      );
      await page.waitForFunction(() => (window as unknown as { __indexReads: number }).__indexReads === 1);
      // The first page named prompts 39 to 48; prompt 3 is four such pages back.
      await page.waitForFunction(() => document.querySelector('[data-tick="40"]') !== null);
      await showOldest(page);
      const at = await tickAt(page, 2);
      await page.mouse.move(at.x, at.y);
      await page.waitForSelector(".acpmux-minimap__card");
      await page
        .waitForFunction(
          () =>
            document
              .querySelector(".acpmux-minimap__card .acpmux-minimap__prompt")
              ?.textContent?.includes("Question number 3 ") === true,
          undefined,
          { timeout: 5_000 },
        )
        .catch(async (error: unknown) => {
          await shot(page, "rail-far-hover", at);
          const reads = await page.evaluate(() => (window as unknown as { __indexReads: number }).__indexReads);
          throw new Error(`${String(error)}; index reads ${reads}; card ${await cardText(page)}`);
        });
      await shot(page, "rail-far-hover", at);
      expect(
        await page.evaluate(() => document.querySelector(".acpmux-minimap__card")!.hasAttribute("data-pending")),
      ).toBe(false);
    } finally {
      await page.close();
    }
  });

  test("a far tick the index never names shows an error and Retry, never a skeleton for good", async () => {
    const page = await open({ neverNames: true });
    try {
      await showOldest(page);
      const at = await tickAt(page, 2);
      await page.mouse.move(at.x, at.y);
      await page.waitForSelector(".acpmux-minimap__card[data-pending]");
      // PENDING_CARD_MS (10 s) and a little.
      await page.waitForSelector(".acpmux-minimap__card[data-failed] .acpmux-minimap__retry", { timeout: 14_000 });
      await shot(page, "rail-far-retry", at);
      expect(
        await page.evaluate(() => document.querySelector(".acpmux-minimap__card .acpmux-minimap__failed")?.textContent),
      ).toBe("Couldn't load this previewRetry");
      expect(
        await page.evaluate(() => document.querySelector(".acpmux-minimap__card")!.getAttribute("aria-busy")),
      ).toBe(null);
      const reads = await page.evaluate(() => (window as unknown as { __indexReads: number }).__indexReads);
      await page.click(".acpmux-minimap__retry");
      // Retry asks again and the card waits again.
      await page.waitForFunction((was) => (window as unknown as { __indexReads: number }).__indexReads > was, reads, {
        timeout: 5_000,
      });
      expect(await page.evaluate(() => document.querySelector(".acpmux-minimap__card[data-failed]") === null)).toBe(
        true,
      );
    } finally {
      await page.close();
    }
  }, 40_000);

  test("clicking a far pending tick lands on its prompt in one read, and no tick moves", async () => {
    const page = await open();
    try {
      await showOldest(page);
      const before = await tops(page);
      const at = await tickAt(page, 4);
      await page.mouse.click(at.x, at.y);
      const state = () =>
        page.evaluate(() => {
          const w = window as unknown as { __indexReads: number; __loads: number[] };
          return JSON.stringify({
            indexReads: w.__indexReads,
            loads: w.__loads,
            rows: Array.from(document.querySelectorAll<HTMLElement>(".acpmux-row[data-row-id^='user-']"))
              .map((row) => row.dataset.rowId)
              .slice(0, 3),
            ticks: document.querySelectorAll("[data-tick]").length,
          });
        });
      await page
        .waitForSelector('.acpmux-row[data-row-id="user-5"]', { timeout: 5_000 })
        .catch(async (error: unknown) => {
          throw new Error(`${String(error)}; state ${await state()}`);
        });
      await page.waitForFunction(() => {
        const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!.getBoundingClientRect();
        const row = document.querySelector<HTMLElement>('.acpmux-row[data-row-id="user-5"]')?.getBoundingClientRect();
        return row !== undefined && row.top - scroller.top >= 0 && row.top - scroller.top < 200;
      });
      // One index read and one read straight through prompt 5: no page per older prompt.
      expect(await page.evaluate(() => (window as unknown as { __indexReads: number }).__indexReads)).toBe(1);
      expect(await page.evaluate(() => (window as unknown as { __loads: number[] }).__loads)).toEqual([5]);
      // The rail drew every prompt's tick from the first frame: none moved while it all loaded. The
      // rail's own list scrolls to keep the lit tick in view, so compare by row.
      const after = await tops(page);
      const placed = (list: string[]) => new Map(list.map((entry) => entry.split("@") as [string, string]));
      const was = placed(before);
      const now = placed(after);
      const shared = [...was.keys()].filter((key) => now.has(key));
      expect(shared.length).toBeGreaterThan(0);
      const offsets = new Set(shared.map((key) => Math.round(Number(now.get(key)) - Number(was.get(key)))));
      expect(offsets.size).toBe(1);
    } finally {
      await page.close();
    }
  });

  test("the pointer reaching the rail asks for the index before any tick is hovered", async () => {
    const page = await open();
    try {
      expect(await page.evaluate(() => (window as unknown as { __indexReads: number }).__indexReads)).toBe(0);
      // A pointer arriving from outside (no relatedTarget), which React reads as entering the rail.
      await page.evaluate(() =>
        document
          .querySelector(".acpmux-minimap__list")!
          .dispatchEvent(new PointerEvent("pointerover", { bubbles: true, pointerType: "mouse" })),
      );
      await settle(page);
      expect(await page.evaluate(() => (window as unknown as { __indexReads: number }).__indexReads)).toBe(1);
      expect(await page.evaluate(() => (window as unknown as { __loads: number[] }).__loads)).toEqual([]);
    } finally {
      await page.close();
    }
  });
  test("a sweep across many pending ticks reads the index at most once", async () => {
    const page = await open();
    try {
      const first = await tickAt(page, 0);
      const last = await tickAt(page, 40);
      await page.mouse.move(first.x, first.y);
      await page.mouse.move(last.x, last.y, { steps: 40 });
      await page.waitForFunction(
        () =>
          document.querySelector(".acpmux-minimap__card .acpmux-minimap__prompt")?.textContent?.includes("Question") ===
          true,
        undefined,
        { timeout: 3_000 },
      );
      await page.mouse.move(first.x, first.y, { steps: 40 });
      await settle(page);
      expect(await page.evaluate(() => (window as unknown as { __indexReads: number }).__indexReads)).toBe(1);
      expect(await page.evaluate(() => (window as unknown as { __loads: number[] }).__loads)).toEqual([]);
    } finally {
      await page.close();
    }
  });
});
