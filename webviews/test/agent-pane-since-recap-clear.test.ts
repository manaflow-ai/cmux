// The unread mark over a recap card (look B, unread.css "B over a recap"). Leo, 2026-12-03: "the
// recap thing and what's new line conflict": the mark lay on the card's top edge and "N new messages"
// hung inside the card's top end, printed over its × and its first point. Now the card's ring is lit
// in the accent while the line shows and the words sit just above the card, clear of the × and the
// text; read, the card is plain again.
//
// Real Chromium from Playwright on the gallery stage `agent-pane.since-divider`.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("agent-pane-since-recap-clear.test.ts", async () => {
  setDefaultTimeout(120_000);
  const { createServer } = await import("vite");
  let vite: Awaited<ReturnType<typeof createServer>>;
  let browser: Browser;
  const entry = "agent-pane.since-divider";
  const url = (variant: string) =>
    `http://127.0.0.1:${(vite.httpServer!.address() as { port: number }).port}${galleryFrame(entry, { variant })}`;
  beforeAll(async () => {
    vite = await createServer({
      configFile: path.resolve(import.meta.dir, "../vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    browser = await chromium.launch({ headless: true });
    await warmGalleryFrame(vite, entry, { browser, params: { variant: "line-recap" } });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  type Box = { top: number; bottom: number; left: number; right: number };
  type Shot = {
    card: Box;
    close: Box;
    text: Box;
    tag?: Box;
    /// The tag is painted (the point at its centre hits the mark), not hidden under anything.
    tagHit: boolean;
    /// Every rule the mark paints that shows.
    rules: number;
    ring: string;
    accent: string;
  };

  async function measure(page: Page, variant: string): Promise<Shot> {
    await page.goto(url(variant));
    await page.locator(".cv-since .cv-recap").waitFor();
    return await page.evaluate(() => {
      const box = (node: Element): Box => {
        const r = node.getBoundingClientRect();
        return { top: r.top, bottom: r.bottom, left: r.left, right: r.right };
      };
      const card = document.querySelector(".cv-since .cv-recap")!;
      const probe = document.createElement("span");
      probe.style.color = "var(--unread-accent)";
      document.querySelector(".cv-since")!.appendChild(probe);
      const accent = getComputedStyle(probe).color;
      probe.remove();
      const tagNode = document.querySelector(".cv-since[data-shown] .cv-since__tag");
      const tag = tagNode?.getBoundingClientRect();
      const hit = tag && document.elementFromPoint(tag.left + tag.width / 2, tag.top + tag.height / 2);
      return {
        card: box(card),
        close: box(card.querySelector(".cv-recap__close")!),
        text: box(card.querySelector(".cv-recap__points")!),
        tag: tag && { top: tag.top, bottom: tag.bottom, left: tag.left, right: tag.right },
        tagHit: !!hit && !!hit.closest(".cv-since__tag"),
        rules: [...document.querySelectorAll<HTMLElement>(".cv-since[data-shown] .cv-since__rule")].filter(
          (rule) => getComputedStyle(rule).visibility !== "hidden" && getComputedStyle(rule).opacity !== "0",
        ).length,
        ring: getComputedStyle(card).boxShadow,
        accent,
      };
    });
  }

  const overlaps = (a: Box, b: Box) => a.left < b.right && b.left < a.right && a.top < b.bottom && b.top < a.bottom;

  for (const [variant, width] of [
    ["line-recap", 640],
    ["line-recap-points", 640],
    ["line-recap", 420],
  ] as const)
    test(`${variant} at ${width}: the words sit above the card, clear of its × and text`, async () => {
      const page = await browser.newPage({ viewport: { width, height: 400 }, reducedMotion: "reduce" });
      try {
        const shot = await measure(page, variant);
        expect(shot.tag).toBeDefined();
        expect(shot.tag!.bottom).toBeLessThanOrEqual(shot.card.top);
        expect(overlaps(shot.tag!, shot.close)).toBe(false);
        expect(overlaps(shot.tag!, shot.text)).toBe(false);
        expect(shot.tagHit).toBe(true);
        // One mark: the card's ring is lit, no straight rule drawn over its rounded corners.
        expect(shot.rules).toBe(0);
        expect(shot.ring).toContain(shot.accent);
      } finally {
        await page.close();
      }
    });

  test("the old look still collides (the gallery's before variant), so the check has teeth", async () => {
    const page = await browser.newPage({ viewport: { width: 640, height: 400 }, reducedMotion: "reduce" });
    try {
      const shot = await measure(page, "line-recap-before");
      expect(shot.tag).toBeDefined();
      expect(shot.tag!.bottom).toBeGreaterThan(shot.card.top);
    } finally {
      await page.close();
    }
  });
});
