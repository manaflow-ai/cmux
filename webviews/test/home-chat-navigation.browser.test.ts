// Product-boundary proof for Home's chat history controls (pages/home-channels/Timeline.tsx).
// The compact viewport forces the fixture timeline to overflow, then verifies the shown scrollbar,
// the floating control and its unread count, a click, and both keyboard routes back to the newest message.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import { mkdir, writeFile } from "node:fs/promises";
import path from "node:path";
import { chromium, type Browser } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("home-chat-navigation.browser.test.ts", async () => {
  setDefaultTimeout(180_000);
  const entry = "pages.home-channels";
  const variant = "chat-navigation";
  const { createServer } = await import("vite");
  let vite: Awaited<ReturnType<typeof createServer>>;
  let browser: Browser;

  beforeAll(async () => {
    vite = await createServer({
      configFile: path.resolve(import.meta.dir, "../vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    browser = await chromium.launch({ headless: true });
    await warmGalleryFrame(vite, entry, { browser, params: { variant } });
  });

  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  for (const width of [720, 1200]) {
    for (const colorScheme of ["light", "dark"] as const) {
      test(`${width}px ${colorScheme}: Home keeps history controls available`, async () => {
        const height = 180;
        const page = await browser.newPage({ viewport: { width, height }, colorScheme });
        try {
          const port = (vite.httpServer!.address() as { port: number }).port;
          await page.goto(
            `http://127.0.0.1:${port}${galleryFrame(entry, { variant, colorScheme, frame: "component", width, height })}`,
          );
          await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1");
          const timeline = page.locator(".lg-main .hc-timeline");
          const jump = page.locator(".lg-main .hc-jump-latest");
          expect(await timeline.getAttribute("data-cmux-shown-scroller")).toBe("");
          await timeline.evaluate((element) => {
            element.scrollTop = 0;
            element.dispatchEvent(new Event("scroll", { bubbles: true }));
          });
          await page.waitForFunction(() =>
            document.querySelector(".lg-main .hc-jump-latest")?.hasAttribute("data-shown"),
          );
          expect(await jump.getAttribute("data-shown")).toBe("");
          expect(await page.locator(".lg-main .hc-jump-latest-count").count()).toBe(0);

          // Chief posts while the reader is scrolled up: the button counts it; a click clears it.
          await page.evaluate(() =>
            (window as Window & { cmuxGalleryHomeArrive?: (body: string) => void }).cmuxGalleryHomeArrive!(
              "A new reply arrived while you were reading older messages.",
            ),
          );
          await page.waitForFunction(
            () => document.querySelector(".lg-main .hc-jump-latest-count")?.textContent === "1",
          );
          expect(await jump.getAttribute("data-shown")).toBe("");
          if (process.env.CHAT_NAVIGATION_CAPTURE) {
            const output = path.resolve(process.env.CHAT_NAVIGATION_CAPTURE);
            await mkdir(output, { recursive: true });
            await page.screenshot({ path: path.join(output, `${width}-${colorScheme}-unread.png`), fullPage: true });
          }
          await jump.click();
          await page.waitForFunction(
            () => !document.querySelector(".lg-main .hc-jump-latest")?.hasAttribute("data-shown"),
          );
          expect(await page.locator(".lg-main .hc-jump-latest-count").count()).toBe(0);
          await timeline.evaluate((element) => {
            element.scrollTop = 0;
            element.dispatchEvent(new Event("scroll", { bubbles: true }));
          });
          await page.waitForFunction(() =>
            document.querySelector(".lg-main .hc-jump-latest")?.hasAttribute("data-shown"),
          );
          await page.keyboard.press("End");
          await page.waitForFunction(
            () => !document.querySelector(".lg-main .hc-jump-latest")?.hasAttribute("data-shown"),
          );
          await timeline.evaluate((element) => {
            element.scrollTop = 0;
            element.dispatchEvent(new Event("scroll", { bubbles: true }));
          });
          await page.waitForFunction(() =>
            document.querySelector(".lg-main .hc-jump-latest")?.hasAttribute("data-shown"),
          );
          expect(await jump.getAttribute("data-shown")).toBe("");
          if (process.env.CHAT_NAVIGATION_CAPTURE) {
            const output = path.resolve(process.env.CHAT_NAVIGATION_CAPTURE);
            await mkdir(output, { recursive: true });
            await page.screenshot({
              path: path.join(output, `${width}-${colorScheme}-scrolled-up.png`),
              fullPage: true,
            });
          }
          await page.keyboard.press("Meta+ArrowDown");
          await page.waitForFunction(
            () => !document.querySelector(".lg-main .hc-jump-latest")?.hasAttribute("data-shown"),
          );

          if (process.env.CHAT_NAVIGATION_CAPTURE) {
            const output = path.resolve(process.env.CHAT_NAVIGATION_CAPTURE);
            await mkdir(output, { recursive: true });
            await page.screenshot({ path: path.join(output, `${width}-${colorScheme}.png`), fullPage: true });
            await writeFile(
              path.join(output, `${width}-${colorScheme}.json`),
              JSON.stringify(
                {
                  width,
                  height,
                  colorScheme,
                  shownScroller: true,
                  unreadCount: 1,
                  click: true,
                  keyboard: ["End", "Meta+ArrowDown"],
                },
                null,
                2,
              ),
            );
          }
        } finally {
          await page.close();
        }
      });
    }
  }
});
