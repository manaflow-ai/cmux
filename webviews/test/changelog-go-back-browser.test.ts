// cmux-web-test-timeout: 240
// Chromium hides scrollbars in headless mode by default. Exercise the real thumb in the
// overflowing Updated card, including the part of a build row outside the Go back label.
import { expect, test } from "bun:test";
import path from "node:path";
import { chromium } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { galleryStageServer } from "./support/galleryStageServer";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("changelog-go-back-browser.test.ts", async () => {
  if (!(await probeEngineOrSkip("changelog-go-back-browser.test.ts", "chromium", chromium))) return;

  test("Other builds has full-row targets clear of a draggable scrollbar", async () => {
    const entry = "pages.changelog.go-back";
    const params = { variant: "footer-open-scrolling" };
    const browser = await chromium.launch({ ignoreDefaultArgs: ["--hide-scrollbars"] });
    try {
      const server = await galleryStageServer({
        configFile: path.resolve(import.meta.dir, "../vite.config.gallery-dev.ts"),
        warm: (vite) => warmGalleryFrame(vite, entry, { browser, params }),
      });
      try {
        const page = await browser.newPage({ viewport: { width: 380, height: 500 } });
        const url = new URL(galleryFrame(entry, params), server.origin);
        url.pathname = server.framePath;
        await page.goto(url.href);
        await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1");
        const list = page.locator(".wn-goback-builds");
        const button = list.getByRole("button").first();
        await button.hover();
        const target = await button.evaluate((el) => {
          const rect = el.getBoundingClientRect();
          const row = el.closest("li")!.getBoundingClientRect();
          const hits = (x: number, y: number) => el.contains(document.elementFromPoint(x, y));
          // Sample the padding on all four sides, clear of the rounded corners.
          const centerX = row.left + row.width / 2;
          const centerY = row.top + row.height / 2;
          return {
            height: rect.height,
            right: rect.right,
            leftEdge: hits(row.left + 2, centerY),
            rightEdge: hits(row.right - 2, centerY),
            topEdge: hits(centerX, row.top + 2),
            bottomEdge: hits(centerX, row.bottom - 2),
          };
        });
        const bar = await list.evaluate((el) => {
          if (!(el instanceof HTMLElement)) throw new Error("expected HTMLElement");
          const rect = el.getBoundingClientRect();
          const width = el.offsetWidth - el.clientWidth;
          return { width, left: rect.right - width, y: rect.top + el.clientHeight / 4 };
        });
        expect(target.height).toBeGreaterThanOrEqual(48);
        expect(target).toMatchObject({ leftEdge: true, rightEdge: true, topEdge: true, bottomEdge: true });
        expect(bar.width).toBeGreaterThanOrEqual(8);
        expect(target.right).toBeLessThan(bar.left);

        // Reveal the thumb without moving the list. A track click cannot follow the pointer back up.
        await page.mouse.wheel(0, -100);
        await page.mouse.move(bar.left + 2, bar.y);
        const scrollTop = () => list.evaluate((el) => el.scrollTop);
        expect(await scrollTop()).toBe(0);
        await page.mouse.down();
        await page.mouse.move(bar.left + 2, bar.y + 40, { steps: 5 });
        const down = await scrollTop();
        await page.mouse.move(bar.left + 2, bar.y + 10, { steps: 5 });
        await page.mouse.up();
        expect(down).toBeGreaterThan(0);
        expect(await scrollTop()).toBeLessThan(down);
      } finally {
        await server.close();
      }
    } finally {
      await browser.close();
    }
  }, 180_000);
});
