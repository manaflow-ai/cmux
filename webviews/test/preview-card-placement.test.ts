// l10n-allow-file: browser fixture prompts and replies, not shipped UI.
// The rail's preview card places itself before paint, from its own height (#28540): a card reused for
// another kind (a prompt's card, then a reply's: the full map's assistant marks) is placed after its
// clamp changes, never from the height it had before, and a card whose content resizes is placed
// again. On both rail edges (#24131: on the right the card ends at the rail's left).
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("preview-card-placement.test.ts", async () => {
  const PROMPT =
    "Summarize the current rollout\nwhile keeping the useful failure details\nand compare it with the last release";
  const REPLY = Array.from(
    { length: 8 },
    (_, index) => `Paragraph ${index + 1} of the reply, long enough to wrap once or twice in the card.`,
  ).join("\n\n");
  setDefaultTimeout(120_000);
  const { createServer } = await import("vite");
  let vite: Awaited<ReturnType<typeof createServer>>;
  beforeAll(async () => {
    const root = path.resolve(import.meta.dir, "..");
    vite = await createServer({
      root,
      configFile: path.join(root, "vite.config.ts"),
      server: { port: 0, host: "127.0.0.1" },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/test/browser/preview-card.html");
  });
  afterAll(async () => {
    await vite?.close();
  });

  const engines: Array<[string, BrowserType]> = [
    ["chromium", chromium],
    // WebKit runs where it launches; where it cannot and the lane is not required, it skips (probeEngineOrSkip).
    ...((await probeEngineOrSkip("preview-card-placement webkit", "webkit", webkit))
      ? [["webkit", webkit] as [string, BrowserType]]
      : []),
  ];
  for (const [engine, type] of engines)
    describe(engine, () => {
      let browser: Browser | undefined;
      beforeAll(async () => {
        browser = await type.launch({ headless: true });
      });
      afterAll(async () => {
        await browser?.close();
      });
      const open = async (): Promise<Page> => {
        const page = await browser!.newPage({ viewport: { width: 1000, height: 600 } });
        const port = (vite.httpServer!.address() as { port: number }).port;
        await page.goto(`http://127.0.0.1:${port}/test/browser/preview-card.html`);
        await page.waitForFunction(() => document.documentElement.dataset.harnessReady === "true");
        return page;
      };
      const card = (page: Page, props: Record<string, unknown>) =>
        page.evaluate((p) => (window as unknown as { __card(p: unknown): Promise<void> }).__card(p), props);
      const placed = async (page: Page, side: "left" | "right") => {
        const { expected, actual } = await page.evaluate(() => {
          const w = window as unknown as {
            __expected(): { top: number; edge: number };
            __actual(): { top: number; left: number; right: number };
          };
          return { expected: w.__expected(), actual: w.__actual() };
        });
        expect(Math.abs(actual.top - expected.top)).toBeLessThanOrEqual(1);
        expect(Math.abs((side === "left" ? actual.left : actual.right) - expected.edge)).toBeLessThanOrEqual(1);
      };

      for (const side of ["left", "right"] as const) {
        test(`${side} edge: a prompt's card, then a reply's in the same card, sits where its height puts it`, async () => {
          const page = await open();
          try {
            await card(page, { side, prompt: PROMPT, reply: REPLY, center: 300, x: 52 });
            await placed(page, side);
            const promptHeight = await page.evaluate(
              () => document.querySelector<HTMLElement>(".acpmux-minimap__card")!.offsetHeight,
            );
            // The same component, now a reply's card (no prompt): its reply loses the prompt card's
            // budget, so its height changes; it is placed by the height it has now.
            await card(page, { side, reply: REPLY, center: 300, x: 52 });
            const replyHeight = await page.evaluate(
              () => document.querySelector<HTMLElement>(".acpmux-minimap__card")!.offsetHeight,
            );
            expect(replyHeight).not.toBe(promptHeight);
            await placed(page, side);
          } finally {
            await page.close();
          }
        });

        test(`${side} edge: a reply's card whose content grows is placed again`, async () => {
          const page = await open();
          try {
            await card(page, { side, reply: "One short line.", center: 300, x: 52 });
            await placed(page, side);
            const before = await page.evaluate(
              () => document.querySelector<HTMLElement>(".acpmux-minimap__card")!.offsetHeight,
            );
            // Content that grows without a render (a font or an image loading, a wrap): the card's
            // ResizeObserver places it again.
            await page.evaluate(async () => {
              const reply = document.querySelector<HTMLElement>(".acpmux-minimap__reply")!;
              reply.style.paddingBottom = "60px";
              await new Promise<void>((resolve) => requestAnimationFrame(() => requestAnimationFrame(() => resolve())));
            });
            const after = await page.evaluate(
              () => document.querySelector<HTMLElement>(".acpmux-minimap__card")!.offsetHeight,
            );
            expect(after).toBeGreaterThan(before);
            await placed(page, side);
          } finally {
            await page.close();
          }
        });

        // Under a streaming reply each frame's style and layout are dirty: a read of the rail's
        // origin or the card's height, in a frame's callbacks or the task after its paint, forced the
        // whole transcript's (49 recalcs, 32 ms of a 1000-turn run under load). The origin is kept
        // until something that moves it resizes or scrolls, and the height is the card's resize
        // notification's: the card follows the pointer to other rows, with other content, reading none.
        test(`${side} edge: a card that moves to other rows reads no layout, and still sits right`, async () => {
          const page = await open();
          try {
            await card(page, { side, prompt: PROMPT, reply: REPLY, center: 300, x: 52 });
            await placed(page, side);
            await page.evaluate(() => {
              const counts = { origin: 0, style: 0, height: 0 };
              (window as unknown as { __reads: typeof counts }).__reads = counts;
              const rect = Element.prototype.getBoundingClientRect;
              Element.prototype.getBoundingClientRect = function (this: Element) {
                if (this.classList.contains("acpmux-minimap__anchor")) counts.origin += 1;
                return rect.call(this);
              };
              const computed = window.getComputedStyle;
              window.getComputedStyle = function (element: Element, pseudo?: string | null) {
                if (element.classList.contains("acpmux-minimap")) counts.style += 1;
                return computed.call(window, element, pseudo);
              } as typeof window.getComputedStyle;
              const height = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "offsetHeight")!;
              Object.defineProperty(HTMLElement.prototype, "offsetHeight", {
                configurable: true,
                get(this: HTMLElement) {
                  if (this.classList.contains("acpmux-minimap__card")) counts.height += 1;
                  return height.get!.call(this);
                },
              });
            });
            // Another row with other content (placed before its frame paints), then the same content
            // at another row (placed after it paints).
            await card(page, { side, reply: REPLY, center: 200, x: 52 });
            await card(page, { side, reply: REPLY, center: 420, x: 52 });
            await card(page, { side, prompt: PROMPT, reply: "One short line.", center: 260, x: 52 });
            const reads = await page.evaluate(() => (window as unknown as { __reads: unknown }).__reads);
            expect(reads).toEqual({ origin: 0, style: 0, height: 0 });
            await placed(page, side);
            // A resize that moves the rail's origin drops the kept one: the card is placed from the new one.
            await page.evaluate(async () => {
              const layer = document.querySelector<HTMLElement>(".acpmux-minimap")!.parentElement!.parentElement!;
              layer.style.width = "820px";
              await new Promise<void>((resolve) => requestAnimationFrame(() => requestAnimationFrame(() => resolve())));
            });
            await placed(page, side);
          } finally {
            await page.close();
          }
        });
      }
    });
});
