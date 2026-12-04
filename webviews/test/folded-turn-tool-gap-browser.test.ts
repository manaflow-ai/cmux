// l10n-allow-file: test fixture rows, not shipped UI.
// An ENDED turn with a tool row between two replies leaves no blank band, folded or opened (Leo,
// 2026-11-22, ask-733d96d1c0: "see this is a weird case where there's like... a tool call in between.
// but it looks like there's \"extra\" spacing here."). His capture: "Worked for 30s" closed, the reply
// "Nothing has changed for you yet.", a band about two gaps tall, then "Will do. ..."; opened, a
// "Sent to <lane> ... Queued" row sat in that band. steer-mid-tool-gap-browser.test.ts covers the
// running turn; this file draws each scene at rest after the turn ended, reads the drawn distance
// between each two neighbouring rows that draw (a row with a box but no text, icon or image draws
// nothing, so an empty row cannot hide a band), then opens the turn's "Worked for" and reads again.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { installPaintedFrames } from "./support/paintedFrames";
import { TRANSCRIPT_ROW } from "../src/agent-session/acpmux/transcriptSelectors";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";
import { playTurn, type GapEvent } from "./support/thinkingGapScenes";

type Reading = { worst: number; between: string; order: string };

await requireBrowserLane("folded-turn-tool-gap-browser.test.ts", async () => {
  const PAGE = "/test/browser/thinking-gap.html";
  // The largest block gap the grid puts between two rows (32 under a prompt), plus rounding.
  const MAX_GAP = 32.5;
  setDefaultTimeout(240_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    describe.skip("folded turn tool gap", () => test("chromium", () => {}));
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
    await warmViteServer(vite, PAGE);
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  const atRest = (page: Page) =>
    page.evaluate(
      () =>
        new Promise<void>((resolve) => {
          let still = 0;
          window.cmuxAfterPaint(() => {
            const moving = document
              .getAnimations()
              .some(
                (animation) =>
                  animation.playState === "running" && animation.effect?.getComputedTiming().endTime !== Infinity,
              );
            still = moving ? 0 : still + 1;
            if (still < 6) return true;
            resolve();
            return false;
          });
        }),
    );

  const read = (page: Page) =>
    page.evaluate((ROW): Reading => {
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      // Whether a row draws anything: some text, an icon or an image with a size.
      const inks = (row: HTMLElement) => {
        const range = document.createRange();
        range.selectNodeContents(row);
        const walker = document.createTreeWalker(row, NodeFilter.SHOW_TEXT);
        for (let node = walker.nextNode(); node; node = walker.nextNode()) {
          if (!node.textContent?.trim()) continue;
          range.selectNodeContents(node);
          if ([...range.getClientRects()].some((rect) => rect.width > 0 && rect.height > 0)) return true;
        }
        return [...row.querySelectorAll("svg, img, canvas")].some((el) => {
          const box = el.getBoundingClientRect();
          return box.width > 0 && box.height > 0 && getComputedStyle(el).visibility !== "hidden";
        });
      };
      const rows = [...scroller.querySelectorAll<HTMLElement>(ROW)]
        .map((row) => ({ row, box: row.getBoundingClientRect() }))
        .filter(({ row, box }) => box.height > 0 && inks(row))
        .sort((a, b) => a.box.top - b.box.top);
      const from = rows.findIndex(({ row }) => row.dataset.rowId === "prompt");
      const turn = from < 0 ? [] : rows.slice(from);
      let worst = 0;
      let between = "";
      const pairs: string[] = [];
      for (let i = 1; i < turn.length; i += 1) {
        const gapPx = turn[i]!.box.top - turn[i - 1]!.box.bottom;
        const above = turn[i - 1]!.row.dataset.rowId ?? "";
        const below = turn[i]!.row.dataset.rowId ?? "";
        pairs.push(`${above}>${below}=${Math.round(gapPx * 10) / 10}`);
        if (gapPx > worst) {
          worst = gapPx;
          between = `${above} -> ${below}`;
        }
      }
      return { worst: Math.round(worst * 10) / 10, between, order: pairs.join(" ") };
    }, TRANSCRIPT_ROW);

  async function scene(events: GapEvent[]): Promise<{ folded: Reading; opened: Reading; texts: string[] }> {
    const steps = playTurn([...events, { kind: "end" }]);
    const { port } = vite!.httpServer!.address() as { port: number };
    const page = await browser!.newPage({ viewport: { width: 900, height: 1200 } });
    try {
      await installPaintedFrames(page);
      await page.goto(`http://127.0.0.1:${port}${PAGE}`);
      await page.waitForFunction(() => "__gap" in window);
      await page.evaluate(() => (window as unknown as { __gap: { loadStrings(): Promise<void> } }).__gap.loadStrings());
      // The turn as it ran, then at rest once it ended: the turn-end fold plays as in the pane.
      for (const step of steps) {
        await page.evaluate(
          ({ rows, working }) =>
            (window as unknown as { __gap: { show(rows: unknown[], o: { working: boolean }): void } }).__gap.show(
              rows,
              { working },
            ),
          { rows: step.rows, working: step.working !== false },
        );
        await atRest(page);
      }
      await page.mouse.move(0, 0);
      await atRest(page);
      const folded = await read(page);
      const toggle = page.locator("button.cv-worked.is-toggle[aria-expanded='false']").last();
      expect(await toggle.count()).toBe(1);
      await toggle.click();
      await page.mouse.move(0, 0);
      await atRest(page);
      const opened = await read(page);
      const texts = await page.$$eval(TRANSCRIPT_ROW, (rows) =>
        rows.map((row) => `${(row as HTMLElement).dataset.rowId}: ${row.textContent?.trim().slice(0, 50)}`),
      );
      return { folded, opened, texts };
    } finally {
      await page.close();
    }
  }

  const sendMessage: GapEvent = {
    kind: "tool",
    title: "SendMessage",
    tool: "other",
    status: "completed",
    input: { to: "extrapolate-lane", message: "Ship the palette with your recommendation." },
  };
  const acpmuxSend: GapEvent = {
    kind: "tool",
    title: "mcp__cmux__acpmux_send",
    tool: "other",
    status: "completed",
    input: { to: "extrapolate-lane", text: "Ship the palette with your recommendation." },
  };
  const first: GapEvent = { kind: "reply", text: "Nothing has changed for you yet.", streaming: false };
  const second: GapEvent = {
    kind: "reply",
    text: "Will do. The palette, folder and composer each ship your recommendation.",
    streaming: false,
  };
  const SCENES: Record<string, GapEvent[]> = {
    "reply, Sent to (SendMessage), reply": [first, sendMessage, second],
    "reply, Sent to (acpmux send), reply": [first, acpmuxSend, second],
    "reply, shell call, reply": [first, { kind: "tool" }, { kind: "finish" }, second],
    "reply, steer, Sent to, reply": [first, { kind: "steer" }, sendMessage, second],
    "reply, Sent to, steer, reply": [first, sendMessage, { kind: "steer" }, second],
    "steer, reply, Sent to, reply": [{ kind: "steer" }, first, sendMessage, second],
  };
  for (const [name, events] of Object.entries(SCENES))
    test(`ended turn, ${name}: no blank band folded or opened`, async () => {
      const { folded, opened, texts } = await scene(events);
      console.log(
        `folded-turn-tool-gap ${name}: folded max=${folded.worst} (${folded.between}) opened max=${opened.worst} (${opened.between})\n  folded [${folded.order}]\n  opened [${opened.order}]`,
      );
      expect({ state: "folded", over: folded.worst > MAX_GAP ? folded : undefined, texts }).toEqual({
        state: "folded",
        over: undefined,
        texts,
      });
      expect({ state: "opened", over: opened.worst > MAX_GAP ? opened : undefined, texts }).toEqual({
        state: "opened",
        over: undefined,
        texts,
      });
    });
});
