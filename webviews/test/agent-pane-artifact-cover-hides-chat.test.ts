// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// Lawrence 2026-12-07, on a reply's table opened in a narrow chat pane: "markdown table preview is
// bad?" The side panel covers the whole pane under 720 px (conversation.css), but its fill is the
// page background, which is clear whenever the window or the pane paints its own ground (a picture,
// glass, a surface background: AgentPaneTheme.pageColor). The chat under it read through the table,
// line over line. A panel that covers the pane now hides what it covers, as the Inspector does
// (Inspector.css); beside a wide chat it hides nothing. The page here keeps the clear page background
// of the base layer (shared/styles.css), as the app's pane does over a picture.
// Locally: CMUX_BROWSER_TESTS=1 bun test test/agent-pane-artifact-cover-hides-chat.test.ts
// Stills for the PR: set ARTIFACT_COVER_MEDIA_DIR.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import { mkdir } from "node:fs/promises";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import { papercutPane } from "./support/papercutChat";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("agent-pane-artifact-cover-hides-chat.test.ts", async () => {
  setDefaultTimeout(240_000);
  const TABLE = [
    "| Job type | Queue p50 | Queue p90 |",
    "| --- | ---: | ---: |",
    "| macOS debug | 0.5s | 44.8s |",
    "| macOS release | 15.0s | 2m24s |",
    "| Web debug | 0.5s | 1.2s |",
  ].join("\n");
  const engines: [string, BrowserType][] = [];
  for (const engine of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as [string, BrowserType][]) {
    try {
      await (await engine[1].launch({ headless: true })).close();
      engines.push(engine);
    } catch {
      console.warn(`agent-pane-artifact-cover-hides-chat: skipping ${engine[0]}`);
    }
  }
  // Both engines when they launch: WebKit is the app's, Chromium the browser pane's.
  const browsers = new Map<string, Browser>();
  let current: Browser | undefined;
  let pane: Awaited<ReturnType<typeof papercutPane>> | undefined;
  beforeAll(async () => {
    for (const [name, type] of engines) browsers.set(name, await type.launch({ headless: true }));
    current = browsers.values().next().value;
    pane = await papercutPane(() => current!, {
      turns: 4,
      running: false,
      answer: (n) =>
        n === 4
          ? `Answer 4: the queue has a heavy tail. Most jobs start at once, a few wait for capacity.\n\n${TABLE}\n\nThe p90 is release builds.`
          : `Answer ${n}: the checks on the merged head are green, and the long line wraps under the panel.`,
    });
  });
  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
    await pane?.close();
  });

  const capture = async (page: Page, name: string) => {
    const directory = process.env.ARTIFACT_COVER_MEDIA_DIR;
    if (!directory) return;
    await mkdir(directory, { recursive: true });
    // The panel slides in (ui/presence.ts): the still shows where it rests.
    await page.evaluate(() =>
      Promise.all(
        (document.querySelector(".acpmux-artifact")?.getAnimations({ subtree: true }) ?? [])
          .filter((animation) => animation.effect?.getTiming().iterations !== Infinity)
          .map((animation) => animation.finished.catch(() => undefined)),
      ),
    );
    await page.screenshot({ path: `${directory}/${name}.png` });
  };

  const openTable = async (page: Page) => {
    const block = page.locator(".acpmux-scroll .cv-table-block").last();
    await block.scrollIntoViewIfNeeded();
    await block.hover();
    await block.getByRole("button", { name: "Open table" }).click();
    await page.locator(".acpmux-artifact .cv-table").waitFor();
  };

  /// What of the chat still paints inside the panel's box: every element before the panel in the pane
  /// (the chat column and its header, composer, labels and icons; not the pane's toasts, which draw over
  /// the panel by design) that draws text, an icon or a picture there and is visible.
  const chatUnderPanel = (page: Page) =>
    page.evaluate(() => {
      const panelElement = document.querySelector(".acpmux-artifact")!;
      const panel = panelElement.getBoundingClientRect();
      const shown: string[] = [];
      for (const part of document.querySelectorAll<HTMLElement>(".acpmux-shell > *")) {
        if (part === panelElement) break;
        for (const element of [part, ...part.querySelectorAll<Element>("*")]) {
          if (element.closest(".acpmux-toasts, .acpmux-toasts-top")) continue;
          const draws =
            ["svg", "img", "canvas", "video"].includes(element.localName) ||
            [...element.childNodes].some((node) => node.nodeType === 3 && node.textContent!.trim() !== "");
          if (!draws) continue;
          const box = element.getBoundingClientRect();
          if (box.width === 0 || box.height === 0) continue;
          const overlaps =
            box.left < panel.right && box.right > panel.left && box.top < panel.bottom && box.bottom > panel.top;
          if (overlaps && element.checkVisibility({ visibilityProperty: true, opacityProperty: true }))
            shown.push(`${element.localName}.${element.className}: ${(element.textContent ?? "").trim().slice(0, 30)}`);
        }
      }
      return shown;
    });

  for (const [engine] of engines) {
    for (const colorScheme of ["dark", "light"] as const) {
      test(`${engine} ${colorScheme}: a table opened in a narrow pane covers the chat, which does not read through`, async () => {
        current = browsers.get(engine);
        const page = await pane!.open({ width: 560, height: 760, scale: 2, colorScheme });
        try {
          await openTable(page);
          // It covers the pane: the panel is the pane's width.
          const widths = await page.evaluate(() => ({
            panel: document.querySelector(".acpmux-artifact")!.getBoundingClientRect().width,
            pane: document.querySelector(".acpmux-shell")!.getBoundingClientRect().width,
          }));
          expect(widths.panel).toBe(widths.pane);
          // The page background is clear, as the app's is over a picture or glass.
          expect(
            await page.evaluate(() => getComputedStyle(document.querySelector(".acpmux-artifact")!).backgroundColor),
          ).toBe("rgba(0, 0, 0, 0)");
          await capture(page, `${engine}-narrow-${colorScheme}`);
          expect(await chatUnderPanel(page)).toEqual([]);
          // The panel names what it shows, and its own table opens nothing again.
          expect(await page.locator(".acpmux-artifact-title").textContent()).toBe("Table");
          const nestedOpen = page.locator(".acpmux-artifact .cv-table-tools button[aria-label='Open table']");
          expect(await nestedOpen.count()).toBe(0);
          // The Open button it hid had focus: focus is in the panel now, so its keys work.
          expect(await page.evaluate(() => !!document.activeElement?.closest(".acpmux-artifact"))).toBe(true);
          // Closed, the chat is back.
          await page.keyboard.press("Escape");
          await page.locator(".acpmux-artifact").waitFor({ state: "detached" });
          expect(
            await page.locator(".acpmux-main").evaluate((main) => main.checkVisibility({ visibilityProperty: true })),
          ).toBe(true);
        } finally {
          await page.close();
        }
      });
    }

    test(`${engine}: beside a wide chat the panel hides nothing`, async () => {
      current = browsers.get(engine);
      const page = await pane!.open({ width: 1200, height: 760 });
      try {
        await openTable(page);
        expect(
          await page.locator(".acpmux-main").evaluate((main) => main.checkVisibility({ visibilityProperty: true })),
        ).toBe(true);
        // Side by side: no chat text under the panel either.
        expect(await chatUnderPanel(page)).toEqual([]);
        // The pane narrows under the open panel: it covers the chat now, hides it, and takes focus.
        await page.setViewportSize({ width: 560, height: 760 });
        await page.waitForFunction(() => !!document.activeElement?.closest(".acpmux-artifact"));
        expect(await chatUnderPanel(page)).toEqual([]);
      } finally {
        await page.close();
      }
    });
  }
});
