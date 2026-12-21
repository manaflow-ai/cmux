// Interface Scale is page zoom, and Agent Chat Zoom is a second page-zoom multiplier. The chat
// column and the New Tab composer should keep their on-screen width and inset at the product's
// effective zoom (#22257).
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { criticalNewTabCss, prerenderNewTabHtml } from "../scripts/agent-pane/prerenderNewTab.mjs";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { requireBrowserLane } from "./support/requireBrowserLane";

// `lead`: how far the box starts in from the column's left edge. A transcript row is tucked to the
// composer's + (conversation.css --cv-lead, #50920: "The column's right edge does not move"); the
// New Tab composer is the column itself.
type Box = { left: number; width: number; lead: number };

await requireBrowserLane("ui-scale-chat-column.test.ts", async () => {
  // 80px wider than the 843 this suite used beside the old 720px column, so each scale keeps the same
  // 4-grid leftover beside Chat Text Width's 800px one.
  const PANE = 923;
  const CASES = [
    { interfaceScale: 1, chatZoom: 1 },
    { interfaceScale: 1.25, chatZoom: 1 },
    { interfaceScale: 1.5, chatZoom: 1 },
    { interfaceScale: 1, chatZoom: 1.25 },
    { interfaceScale: 1.25, chatZoom: 1.25 },
  ] as const;
  setDefaultTimeout(240_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("ui-scale-chat-column: skipping (run `bunx playwright install chromium`)");
    describe.skip("interface scale chat column", () => test("chromium", () => {}));
    return;
  }

  const webviews = path.resolve(import.meta.dir, "..");
  const { createServer } = await import("vite");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;
  const url = (entry: string, variant: string) =>
    `http://127.0.0.1:${(vite!.httpServer!.address() as { port: number }).port}${galleryFrame(entry, { variant })}`;

  // Mirrors the native host's two inputs: WKWebView/Chromium receives the product page zoom while
  // the web page receives the same effective value as the sizing token and a change notification.
  // Keeping the inputs separate makes a uiScale-only publication fail the browser assertions.
  const publishNativePageZoom = async (page: Page, uiScale: number, chatZoom: number): Promise<void> => {
    await page.evaluate(
      ({ uiScale, pageZoom }) => {
        document.documentElement.style.setProperty("--cmux-ui-scale", String(pageZoom));
        document.documentElement.style.setProperty("--cmux-interface-scale", String(uiScale));
        window.dispatchEvent(new Event("cmux-ui-scale-change"));
      },
      { uiScale, pageZoom: uiScale * chatZoom },
    );
  };

  const open = async (entry: string, variant: string, uiScale: number, chatZoom: number): Promise<Page> => {
    const effectiveScale = uiScale * chatZoom;
    const page = await browser!.newPage({
      viewport: { width: Math.round(PANE / effectiveScale), height: Math.round(900 / effectiveScale) },
      deviceScaleFactor: effectiveScale,
    });
    await page.goto(url(entry, variant));
    await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1");
    await publishNativePageZoom(page, uiScale, chatZoom);
    return page;
  };

  const measure = async (page: Page, selector: string, effectiveScale: number): Promise<Box> => {
    const target = page.locator(selector).first();
    await target.waitFor();
    const box = await target.boundingBox();
    if (!box) throw new Error(`missing ${selector}`);
    // The row's tuck, resolved where the row resolves it (a probe beside it in the same container).
    const lead = await target.evaluate((row) => {
      if (!row.classList.contains("acpmux-row") || !row.parentElement) return 0;
      const probe = document.createElement("div");
      probe.style.cssText =
        "position:absolute;visibility:hidden;height:0;width:calc(var(--cv-lead) - var(--cv-lead-outset))";
      row.parentElement.append(probe);
      const width = probe.getBoundingClientRect().width;
      probe.remove();
      return width;
    });
    return { left: box.x * effectiveScale, width: box.width * effectiveScale, lead: lead * effectiveScale };
  };

  beforeAll(async () => {
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false, watch: null },
      logLevel: "error",
    });
    await vite.listen();
    browser = await chromium.launch({ headless: true });
    await warmGalleryFrame(vite, ["agent-pane.chat-width", "agent-pane.new-tab"], { browser });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  /// The transcript's column at an effective scale, in device px: Chat Text Width's 800 (at least 720,
  /// capped by the pane; conversation.css --cv-column), with fractional insets (`--cv-inset`).
  const transcriptBox = (effectiveScale: number): Box => {
    const pane = Math.round(PANE / effectiveScale) * effectiveScale;
    return { left: (pane - 800) / 2, width: 800, lead: 0 };
  };

  test("the chat column and New Tab composer share one column across scale combinations", async () => {
    for (const { interfaceScale, chatZoom } of CASES) {
      const effectiveScale = interfaceScale * chatZoom;
      const chat = await open("agent-pane.chat-width", "standard", interfaceScale, chatZoom);
      const chatBox = await measure(chat, ".acpmux-row", effectiveScale);
      await chat.close();
      const drawn = transcriptBox(effectiveScale);
      expect(chatBox.lead, `chat lead at ${interfaceScale} x ${chatZoom}`).toBeGreaterThan(0);
      expect(chatBox.width + chatBox.lead, `chat width at ${interfaceScale} x ${chatZoom}`).toBeCloseTo(
        drawn.width,
        -0.5,
      );
      expect(chatBox.left - chatBox.lead, `chat inset at ${interfaceScale} x ${chatZoom}`).toBeCloseTo(
        drawn.left,
        -0.5,
      );

      const newTab = await open("agent-pane.new-tab", "minimal-default", interfaceScale, chatZoom);
      const newTabBox = await measure(newTab, ".nt-box", effectiveScale);
      // The interactive boot composer paints before React takes over, including in the tour.
      await newTab.addStyleTag({ content: criticalNewTabCss() });
      await newTab.evaluate((markup) => {
        document.body.insertAdjacentHTML("afterbegin", markup);
        document.getElementById("nt-boot")!.hidden = false;
      }, prerenderNewTabHtml());
      const bootBox = await measure(newTab, "#nt-boot .nt-box", effectiveScale);
      expect(bootBox.left).toBeCloseTo(newTabBox.left, 1);
      expect(bootBox.width).toBeCloseTo(newTabBox.width, 1);
      await newTab.close();
      // The New Tab composer takes the transcript's column, so Home's composer and the chat line up
      // (#34103): both keep the same fractional inset.
      expect(newTabBox.width, `New Tab width at ${interfaceScale} x ${chatZoom}`).toBeCloseTo(drawn.width, -0.5);
      expect(newTabBox.left, `New Tab inset at ${interfaceScale} x ${chatZoom}`).toBeCloseTo(drawn.left, -0.5);
    }
  });

  test("repeated native-style zoom steps keep the live chat and composer edges still", async () => {
    const steps = Array.from({ length: 16 }, (_, index) => (index + 5) / 10);
    const zooms = [...steps, ...[...steps].reverse()];
    for (const [entry, variant, selector] of [
      ["agent-pane.chat-width", "standard", ".acpmux-row"],
      ["agent-pane.new-tab", "minimal-default", ".nt-box"],
    ] as const) {
      const page = await open(entry, variant, 1, 1);
      for (const scale of zooms) {
        await page.setViewportSize({ width: Math.round(PANE / scale), height: Math.round(900 / scale) });
        await publishNativePageZoom(page, 1, scale);
        const drawn = await measure(page, selector, scale);
        expect(Math.abs(drawn.width + drawn.lead - 800), `${entry} width at ${scale}`).toBeLessThan(0.1);
        expect(
          Math.abs(drawn.left - drawn.lead - transcriptBox(scale).left),
          `${entry} inset at ${scale}`,
        ).toBeLessThan(0.1);
      }
      await page.close();
    }
  });
});
