// The columns menu's sign-in strip (QuickModelColumns `.acpmux-cols-auth`) with its two actions,
// Sign in and Check again. A 2026-12-01 capture right after an update: the words "Your Claude Code
// sign-in expired. Sign in to Claude Code to continue." ran one short line per syllable in the
// space the two unshrinkable buttons left. The strip grew past the menu's fixed height, the lists'
// row (minmax(0, 1fr)) collapsed to nothing, so the rail and the models disappeared, and the strip
// and Fast hung out below the menu.
//
// Measured on agent-pane.model-picker/quick-auth-expired in both lane engines:
// - the words take most of the strip's width (the buttons wrap under them when both don't fit);
// - the strip, the rail's first tab, the first model row and Fast all lie inside the menu;
// - the rail and models list keep a usable height.
// cmux-web-test-timeout: 600
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("model-picker-auth-strip.browser.test.ts", async () => {
  if (!(await probeEngineOrSkip("model picker auth strip", "chromium", chromium))) return;
  // WebKit too where it launches; where the lane is required (Actions) a missing engine fails here.
  const engines: ("chromium" | "webkit")[] = ["chromium"];
  if (await probeEngineOrSkip("model picker auth strip (webkit)", "webkit", webkit)) engines.push("webkit");
  setDefaultTimeout(600_000);
  const ENTRY = "agent-pane.model-picker";
  const VARIANT = "quick-auth-expired";
  const { createServer } = await import("vite");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  const browsers = new Map<string, Browser>();

  beforeAll(async () => {
    vite = await createServer({
      configFile: path.resolve(import.meta.dir, "../vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false, watch: { ignored: () => true } },
      logLevel: "error",
    });
    await vite.listen();
    browsers.set("chromium", await chromium.launch({ headless: true }));
    if (engines.includes("webkit")) browsers.set("webkit", await webkit.launch({ headless: true }));
    await warmGalleryFrame(vite, ENTRY, { browser: browsers.get("chromium")!, params: { variant: VARIANT } });
  });
  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
    await vite?.close();
  });

  type Box = { top: number; bottom: number; left: number; right: number; height: number; width: number };

  for (const engine of engines)
    test(`${engine}: the sign-in strip wraps its buttons and the lists stay in the menu`, async () => {
      const port = (vite!.httpServer!.address() as { port: number }).port;
      const page = await browsers.get(engine)!.newPage({ viewport: { width: 760, height: 640 } });
      try {
        await page.goto(
          `http://127.0.0.1:${port}${galleryFrame(ENTRY, { variant: VARIANT, frame: "component", width: 680 })}`,
        );
        await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1", undefined, {
          timeout: 120_000,
        });
        await page.waitForSelector(".acpmux-cols-auth", { timeout: 30_000 });
        const m = await page.evaluate(() => {
          const box = (node: Element | null): Box | null => {
            if (!node) return null;
            const { top, bottom, left, right, height, width } = node.getBoundingClientRect();
            return { top, bottom, left, right, height, width };
          };
          const strip = document.querySelector(".acpmux-cols-auth")!;
          // The words are the strip's own span; the actions sit in their group.
          const words = strip.querySelector(":scope > span")!;
          const style = getComputedStyle(strip);
          return {
            popup: box(document.querySelector(".acpmux-cols-frame"))!,
            strip: box(strip)!,
            stripInner:
              strip.getBoundingClientRect().width - parseFloat(style.paddingLeft) - parseFloat(style.paddingRight),
            words: box(words)!,
            lineHeight: parseFloat(getComputedStyle(words).lineHeight) || parseFloat(style.fontSize) * 1.4,
            buttons: [...strip.querySelectorAll("button")].map((button) => box(button)!),
            stripEnd: strip.getBoundingClientRect().right - parseFloat(style.paddingRight),
            tab: box(document.querySelector(".acpmux-cols-tab")),
            rail: box(document.querySelector(".acpmux-cols-rail")),
            model: box(document.querySelector(".acpmux-cols [role=listbox] [role=option]")),
            fast: box(document.querySelector(".acpmux-cols-tune-foot")),
          };
        });
        const wrong: string[] = [];
        if (m.buttons.length !== 2) wrong.push(`${m.buttons.length} strip buttons, expected Sign in and Check again`);
        // Both actions on the wrapped line under the words, the last one at the strip's end.
        m.buttons.forEach((button, index) => {
          if (button.top < m.words.bottom - 0.5)
            wrong.push(`button ${index} starts at ${button.top}, beside the words (they end at ${m.words.bottom})`);
        });
        const last = m.buttons.at(-1);
        if (last && Math.abs(last.right - m.stripEnd) > 0.75)
          wrong.push(`the last button ends at ${last.right}, the strip's end is ${m.stripEnd}`);
        if (m.words.width < m.stripInner * 0.6)
          wrong.push(`the words take ${m.words.width}px of the strip's ${m.stripInner}px`);
        if (m.words.height > m.lineHeight * 3.5) wrong.push(`the words run ${m.words.height / m.lineHeight} lines`);
        const inside = (name: string, b: Box | null) => {
          if (!b) return wrong.push(`no ${name}`);
          if (b.top < m.popup.top - 0.5 || b.bottom > m.popup.bottom + 0.5)
            wrong.push(`${name} ${b.top}..${b.bottom} outside the menu ${m.popup.top}..${m.popup.bottom}`);
        };
        inside("strip", m.strip);
        inside("rail tab", m.tab);
        inside("model row", m.model);
        // Fast shows only for a model that runs it; when shown it stays in the menu.
        if (m.fast) inside("Fast", m.fast);
        if (m.rail && m.tab && m.rail.height < m.tab.height * 2)
          wrong.push(`the rail is ${m.rail.height}px tall, under two tabs`);
        expect(wrong).toEqual([]);
      } finally {
        await page.close();
      }
    });
});
