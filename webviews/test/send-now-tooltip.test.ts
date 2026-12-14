// The Send now explanation must remain readable in a narrow chat, with expanded
// translations, and while its button is disabled during delivery.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";

await requireBrowserLane("send-now-tooltip.test.ts", async () => {
  setDefaultTimeout(300_000);
  const entry = "agent-pane.queued-user-footer";
  const { createServer } = await import("vite");
  let vite: Awaited<ReturnType<typeof createServer>>;
  let browser: Browser;
  beforeAll(async () => {
    const root = path.resolve(import.meta.dir, "..");
    vite = await createServer({
      root,
      configFile: path.join(root, "vite.config.ts"),
      server: { port: 0, host: "127.0.0.1" },
      logLevel: "error",
    });
    await vite.listen();
    await warmGalleryFrame(vite, entry);
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  for (const width of [300, 900])
    for (const locale of ["en", "en-XA"])
      for (const disabled of [false, true])
        test(`Send now explanation: ${width}px, ${locale}, disabled=${disabled}`, async () => {
          const page = await browser.newPage({ viewport: { width, height: 700 } });
          try {
            const port = (vite.httpServer!.address() as { port: number }).port;
            const frame = galleryFrame(entry, {
              variant: "rest",
              locale,
              width: String(width),
            });
            await page.goto(`http://127.0.0.1:${port}${frame}`);
            const button = page.locator(".cv-user__send-now").last();
            await button.waitFor({ state: "visible" });
            // Native disabled buttons suppress some mouse events. Exercise the real
            // trigger with that browser behavior, without invoking a send action.
            if (disabled) await button.evaluate((element: HTMLButtonElement) => (element.disabled = true));
            await button.hover();
            const card = page.locator('[role="tooltip"]').last();
            await card.waitFor({ state: "visible", timeout: 5_000 });
            const detail = card.locator(".ui-tooltip-detail");
            const geometry = await detail.evaluate((element) => {
              const style = getComputedStyle(element);
              const range = document.createRange();
              range.selectNodeContents(element);
              const lines = [...range.getClientRects()];
              const box = element.getBoundingClientRect();
              return {
                text: element.textContent,
                whiteSpace: style.whiteSpace,
                textOverflow: style.textOverflow,
                lines: lines.length,
                overflow: element.scrollWidth - element.clientWidth,
                left: box.left,
                right: box.right,
              };
            });
            expect(geometry.text!.length).toBeGreaterThan(50);
            if (locale === "en-XA") expect(geometry.text).toMatch(/^\[.*·\]$/);
            expect(geometry.whiteSpace).not.toBe("nowrap");
            expect(geometry.textOverflow).not.toBe("ellipsis");
            expect(geometry.lines).toBeGreaterThan(1);
            expect(geometry.overflow).toBeLessThanOrEqual(1);
            expect(geometry.left).toBeGreaterThanOrEqual(0);
            expect(geometry.right).toBeLessThanOrEqual(width);
          } finally {
            await page.close();
          }
        });
});
