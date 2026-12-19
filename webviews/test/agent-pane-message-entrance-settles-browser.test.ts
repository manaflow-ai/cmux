// cmux-web-test-timeout: 300
// l10n-allow-file: test labels, not shipped UI.
// Leo, on a long chat whose replies drew as empty bands between the tool rows that stayed (ask-d6ce8760ec):
// "this chat your messages unloaded for some reason even though your tool calls were kept".
//
// A prompt or reply that arrives live fades in on its presentation wrapper (conversation.css
// `cv-message-enter`, `backwards`: opacity 0 until its clock runs). Tool rows have no wrapper. The
// wrapper stays for the row's life, and so did the declared fade: an engine that never advanced it
// (skipped content, a suspended page) or started it again (the row's wrapper hidden and shown) drew
// the reply's text at opacity 0 in a row that kept its height. The entrance now settles
// (conversation/messageEntranceSettle.ts): once it has had its time the row is marked entered and no
// entrance stays declared on it.
//
// Real gallery frames (agent-pane.message-entrance), Chromium and WebKit: a reply whose fade is held at
// its first keyframe (a clock that never runs) draws at full ink once its entrance's time is up, and a
// settled reply whose wrapper is hidden and shown again draws at full ink in the first style read.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("agent-pane-message-entrance-settles-browser.test.ts", async () => {
  setDefaultTimeout(280_000);
  const ENTRY = "agent-pane.message-entrance";
  const engines: [string, BrowserType][] = [];
  for (const engine of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as [string, BrowserType][])
    if (await probeEngineOrSkip("agent-pane-message-entrance-settles", engine[0], engine[1])) engines.push(engine);
  if (engines.length === 0) return;

  const webviews = path.resolve(import.meta.dir, "..");
  const { createServer } = await import("vite");
  let vite: Awaited<ReturnType<typeof createServer>>;
  const browsers = new Map<string, Browser>();
  beforeAll(async () => {
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", watch: { ignored: () => true } },
      logLevel: "error",
    });
    await vite.listen();
    for (const [name, engine] of engines) browsers.set(name, await engine.launch({ headless: true }));
    const browser = browsers.get("chromium") ?? browsers.get("webkit");
    await warmGalleryFrame(vite, ENTRY, { browser, params: { variant: "fade" }, timeoutMs: 200_000 });
  });
  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
    await vite?.close();
  });

  const open = async (engine: string): Promise<Page> => {
    const page = await browsers.get(engine)!.newPage({
      viewport: { width: 720, height: 560 },
      deviceScaleFactor: 1,
      reducedMotion: "no-preference",
    });
    const port = (vite.httpServer!.address() as { port: number }).port;
    await page.goto(`http://127.0.0.1:${port}${galleryFrame(ENTRY, { variant: "fade" })}`);
    await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1", undefined, {
      timeout: 90_000,
    });
    await page.locator('[data-row-id="entrance-history-answer"]').waitFor({
      state: "attached",
      timeout: 60_000,
    });
    return page;
  };

  const REPLY = '[data-row-id="entrance-answer-1"]';
  /** The reply's drawn ink: the opacity of its presentation wrapper (or the row when it has none). */
  const ink = (page: Page) =>
    page.evaluate((selector) => {
      const row = document.querySelector(selector)!;
      const drawn = row.querySelector(".acpmux-row__message-presentation") ?? row;
      return Number(getComputedStyle(drawn).opacity);
    }, REPLY);

  for (const [engine] of engines) {
    test(`${engine}: a reply whose entrance clock never runs still draws its text`, async () => {
      const page = await open(engine);
      try {
        // The click's commit mounts the reply; its fade is held at the first keyframe at once, as an
        // engine that never advances it would leave it.
        await page.evaluate((selector) => {
          const held = new MutationObserver(() => {
            const row = document.querySelector(selector);
            if (!row) return;
            held.disconnect();
            for (const animation of row.getAnimations({ subtree: true })) {
              animation.pause();
              animation.currentTime = 0;
            }
          });
          held.observe(document.body, { childList: true, subtree: true });
        }, REPLY);
        await page.getByRole("button", { name: "Add prompt + reply" }).click();
        await page.locator(REPLY).waitFor({ timeout: 30_000 });
        const marked = await page.locator(`${REPLY} .acpmux-row__message-presentation`).count();
        expect(marked, "the arriving reply enters as a message").toBe(1);
        expect(await ink(page), "held at its first keyframe, the reply starts at no ink").toBeLessThan(0.05);
        await page.waitForFunction(
          (selector) => document.querySelector(selector)?.hasAttribute("data-message-entered"),
          REPLY,
          {
            timeout: 5_000,
          },
        );
        expect(await ink(page), "a stalled entrance never leaves the reply blank").toBe(1);
      } finally {
        await page.close();
      }
    });

    test(`${engine}: a settled reply drawn again does not fade in from blank`, async () => {
      const page = await open(engine);
      try {
        await page.getByRole("button", { name: "Add prompt + reply" }).click();
        await page.waitForFunction(
          (selector) => document.querySelector(selector)?.hasAttribute("data-message-entered"),
          REPLY,
          {
            timeout: 5_000,
          },
        );
        // Hidden and shown again, a declared animation starts over from its first keyframe.
        const first = await page.evaluate((selector) => {
          const wrapper = document.querySelector<HTMLElement>(`${selector} .acpmux-row__message-presentation`)!;
          wrapper.style.display = "none";
          getComputedStyle(wrapper).opacity;
          wrapper.style.display = "";
          return Number(getComputedStyle(wrapper).opacity);
        }, REPLY);
        expect(first, "the settled reply draws at full ink in its first frame back").toBe(1);
      } finally {
        await page.close();
      }
    });
  }
});
