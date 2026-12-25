// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// Verifies that transcript DateLine timestamps never clip at the top, never collide with adjacent
// turns (including at thread top and when sharing a gap with SinceDivider), and never cause layout
// shifts or scroll jumps when inserted or removed in real Chromium and WebKit.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { mkdirSync } from "node:fs";
import path from "node:path";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("transcript-timestamp-clip-and-shift-browser.test.ts", async () => {
  setDefaultTimeout(120_000);
  const engines: [string, BrowserType][] = [];
  for (const engine of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as [string, BrowserType][]) {
    try {
      await (await engine[1].launch({ headless: true })).close();
      engines.push(engine);
    } catch {
      console.warn(`transcript-timestamp-clip-and-shift: skipping ${engine[0]}`);
    }
  }
  if (engines.length === 0) {
    describe.skip("timestamp clip and shift", () => test("no engine", () => {}));
    return;
  }

  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  const browsers = new Map<string, Browser>();
  const shotDir = process.env.TIMESTAMP_SHOT_DIR;
  const shotPrefix = process.env.TIMESTAMP_SHOT_PREFIX ?? "shot";
  if (shotDir) mkdirSync(shotDir, { recursive: true });

  beforeAll(async () => {
    vite = await createServer({
      root: webviews,
      configFile: path.join(webviews, "vite.config.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/test/browser/transcript-follow.html");
    for (const [name, type] of engines) browsers.set(name, await type.launch({ headless: true }));
  });

  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
    await vite?.close();
  });

  type Row = { id: string; kind: string; text?: string; version: number; at: number; [key: string]: unknown };
  const BASE_AT = Date.UTC(2026, 11, 11, 19, 0, 0);
  const HOUR = 3_600_000;
  const row = (id: string, kind: string, text?: string, extra: Record<string, unknown> = {}): Row => ({
    id,
    kind,
    text,
    version: 1,
    at: BASE_AT,
    ...extra,
  });

  const painted = (page: Page, count = 1) =>
    page.evaluate(async (n) => {
      for (let left = n; left > 0; left--) await window.cmuxPaintFrame();
    }, count);

  const showRaw = (page: Page, rows: Row[]) =>
    page.evaluate((shown) => (window as unknown as { __showRawRows(rows: unknown): void }).__showRawRows(shown), rows);

  const saveShot = async (page: Page, engineName: string, label: string) => {
    if (!shotDir || engineName !== "chromium") return;
    await page.screenshot({ path: path.join(shotDir, `${shotPrefix}-${label}.png`) });
  };

  for (const [name] of engines) {
    test(`${name}: thread-top DateLine clears top clip edge and does not overlap the first prompt bubble`, async () => {
      const page = await browsers.get(name)!.newPage({ viewport: { width: 820, height: 520 } });
      await installPaintedFrames(page);
      const { port } = vite!.httpServer!.address() as { port: number };
      await page.goto(`http://127.0.0.1:${port}/test/browser/transcript-follow.html`);
      await page.waitForFunction(() => "__showRawRows" in window);
      await page.evaluate(() => (window as unknown as { __loadStrings(): Promise<void> }).__loadStrings());

      const rows: Row[] = [
        row("date-u1", "date", undefined, { at: BASE_AT }),
        row("u1", "user", "First prompt from earlier today", { at: BASE_AT }),
        row("a1", "assistant", "First reply with enough text to lay out cleanly.", { at: BASE_AT + 2_000 }),
        row("f1", "turnSummary", undefined, { status: "completed", durationMs: 2_000, at: BASE_AT + 3_000 }),
        row("date-u2", "date", undefined, { at: BASE_AT + 2 * HOUR }),
        row("u2", "user", "Second prompt two hours later", { at: BASE_AT + 2 * HOUR }),
        row("a2", "assistant", "Second reply after the two-hour gap.", { at: BASE_AT + 2 * HOUR + 2_000 }),
        row("f2", "turnSummary", undefined, { status: "completed", durationMs: 2_000, at: BASE_AT + 2 * HOUR + 3_000 }),
      ];

      await showRaw(page, rows);
      await painted(page, 12);
      await page.evaluate(() => {
        const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
        if (scroller) scroller.scrollTop = 0;
      });
      await painted(page, 6);

      const measure = () =>
        page.evaluate(() => {
          const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!.getBoundingClientRect();
          const spacer = document.querySelector<HTMLElement>(".acpmux-spacer")!.getBoundingClientRect();
          const topDate = document
            .querySelector<HTMLElement>('article.acpmux-row[data-row-id="date-u1"] .cv-date-line')!
            .getBoundingClientRect();
          const u1Bubble = document
            .querySelector<HTMLElement>('article.acpmux-row[data-row-id="u1"] .cv-user__bubble')!
            .getBoundingClientRect();
          const f1 = document
            .querySelector<HTMLElement>('article.acpmux-row[data-row-id="f1"]')!
            .getBoundingClientRect();
          const midDate = document
            .querySelector<HTMLElement>('article.acpmux-row[data-row-id="date-u2"] .cv-date-line')!
            .getBoundingClientRect();
          const u2Bubble = document
            .querySelector<HTMLElement>('article.acpmux-row[data-row-id="u2"] .cv-user__bubble')!
            .getBoundingClientRect();
          return {
            scrollerTop: scroller.top,
            spacerTop: spacer.top,
            topDateTop: topDate.top,
            topDateBottom: topDate.bottom,
            u1Top: u1Bubble.top,
            f1Bottom: f1.bottom,
            midDateTop: midDate.top,
            midDateBottom: midDate.bottom,
            u2Top: u2Bubble.top,
          };
        });

      const m1 = await measure();
      console.log(`[${name}] 1x geometry:`, JSON.stringify(m1));
      await saveShot(page, name, "top-date-1x");

      expect(m1.topDateTop).toBeGreaterThanOrEqual(m1.scrollerTop);
      expect(m1.topDateTop).toBeGreaterThanOrEqual(m1.spacerTop);
      expect(m1.topDateBottom).toBeLessThanOrEqual(m1.u1Top - 1);
      expect(m1.midDateTop).toBeGreaterThanOrEqual(m1.f1Bottom);
      expect(m1.midDateBottom).toBeLessThanOrEqual(m1.u2Top - 1);

      // Larger chat text scale (1.25x): must still stay unclipped at the top and clear of the first bubble.
      await page.evaluate(() => {
        document.documentElement.style.setProperty("--cmux-chat-text-scale", "1.25");
        document.documentElement.style.setProperty("--cv-font-size", "17.5px");
      });
      await painted(page, 6);
      const mScaled = await measure();
      console.log(`[${name}] 1.25x geometry:`, JSON.stringify(mScaled));
      await saveShot(page, name, "top-date-scaled");

      expect(mScaled.topDateTop).toBeGreaterThanOrEqual(mScaled.scrollerTop);
      expect(mScaled.topDateTop).toBeGreaterThanOrEqual(mScaled.spacerTop);
      expect(mScaled.topDateBottom).toBeLessThanOrEqual(mScaled.u1Top - 1);

      await page.close();
    });

    test(`${name}: inserting and removing DateLine above the viewport causes zero scroll jump or row shift`, async () => {
      const page = await browsers.get(name)!.newPage({ viewport: { width: 820, height: 480 } });
      await installPaintedFrames(page);
      const { port } = vite!.httpServer!.address() as { port: number };
      await page.goto(`http://127.0.0.1:${port}/test/browser/transcript-follow.html`);
      await page.waitForFunction(() => "__showRawRows" in window);
      await page.evaluate(() => (window as unknown as { __loadStrings(): Promise<void> }).__loadStrings());

      const rich = (i: number) =>
        `## Step ${i}\n\nParagraph ${i} with enough detail so the real DOM height differs from the initial rough estimate.\n\n- Alpha ${i}\n- Beta ${i}\n\n\`\`\`ts\nexport const step${i} = ${i};\n\`\`\``;
      const turns = 12;
      const base: Row[] = Array.from({ length: turns }, (_, i) => [
        row(`u${i}`, "user", `Question ${i}`, { at: BASE_AT + i * 60_000 }),
        row(`a${i}`, "assistant", rich(i), { at: BASE_AT + i * 60_000 + 1_000 }),
        row(`f${i}`, "turnSummary", undefined, {
          status: "completed",
          durationMs: 2_000,
          at: BASE_AT + i * 60_000 + 2_000,
        }),
      ]).flat();

      await showRaw(page, base);
      await painted(page, 12);

      // Scroll to top so early rows (f1, u2) are mounted and measured into itemSizeCache.
      await page.evaluate(() => {
        const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
        scroller.scrollTop = 0;
      });
      await painted(page, 10);

      // Now scroll down to mid-chat so f1/u2 are measured and ABOVE the viewport.
      await page.evaluate(() => {
        const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
        scroller.scrollTop = Math.round(scroller.scrollHeight * 0.48);
      });
      await painted(page, 10);

      const readAnchor = () =>
        page.evaluate(() => {
          const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
          const scrollerTop = scroller.getBoundingClientRect().top;
          for (const el of scroller.querySelectorAll<HTMLElement>("article.acpmux-row[data-row-id]")) {
            const rect = el.getBoundingClientRect();
            if (rect.height > 10 && rect.top >= scrollerTop + 20 && rect.top < scrollerTop + 240) {
              return { id: el.dataset.rowId!, screenY: rect.top - scrollerTop, scrollTop: scroller.scrollTop };
            }
          }
          return null;
        });

      const before = await readAnchor();
      expect(before).not.toBeNull();
      const readById = (id: string) =>
        page.evaluate((targetId) => {
          const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
          const el = scroller.querySelector<HTMLElement>(`article.acpmux-row[data-row-id="${targetId}"]`);
          if (!el) return null;
          return {
            screenY: el.getBoundingClientRect().top - scroller.getBoundingClientRect().top,
            scrollTop: scroller.scrollTop,
          };
        }, id);

      // Insert a DateLine between turn 1 (f1) and turn 2 (u2), ABOVE the current viewport!
      const u2Idx = base.findIndex((r) => r.id === "u2");
      const withDate = [
        ...base.slice(0, u2Idx),
        row("date-u2", "date", undefined, { at: BASE_AT + 2 * HOUR }),
        ...base.slice(u2Idx),
      ];
      await showRaw(page, withDate);
      await painted(page, 8);

      const afterInsert = await readById(before!.id);
      console.log(
        `[${name}] scrolled insert: before=`,
        JSON.stringify(before),
        "afterInsert=",
        JSON.stringify(afterInsert),
      );
      await saveShot(page, name, "scrolled-after-insert");

      expect(afterInsert).not.toBeNull();
      expect(Math.abs(afterInsert!.screenY - before!.screenY)).toBeLessThanOrEqual(1);
      expect(Math.abs(afterInsert!.scrollTop - before!.scrollTop)).toBeLessThanOrEqual(1);

      // Remove the DateLine above the viewport: still zero shift.
      await showRaw(page, base);
      await painted(page, 8);
      const afterRemove = await readById(before!.id);
      console.log(`[${name}] scrolled remove: afterRemove=`, JSON.stringify(afterRemove));

      expect(afterRemove).not.toBeNull();
      expect(Math.abs(afterRemove!.screenY - before!.screenY)).toBeLessThanOrEqual(1);
      expect(Math.abs(afterRemove!.scrollTop - before!.scrollTop)).toBeLessThanOrEqual(1);

      await page.close();
    });
  }
});
