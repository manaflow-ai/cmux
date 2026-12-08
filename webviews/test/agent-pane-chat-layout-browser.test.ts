// The chat layout settings (chatLayout.ts: Settings > Agent Chat > Display and Layout > Message Layout,
// Message Box Shape and Chat Header) change the drawn chat, not only the page's attributes: each arm's
// rule in chatLayout.css wins over the pane's own stylesheets on the real composer and header, and the
// default arm draws as before. test/chat-layout.test.tsx checks the attributes and that the rules exist;
// this file checks what a reader sees. The gallery's agent-pane.chat-layout frames apply each arm
// through the host's display event (setChatDisplay), as a changed setting does.
// User, 2026-12-08, of Settings > Display and Layout: "I feel like this doesn't work? not sure."
//
// Real Chromium from Playwright; CI fails the file when it cannot launch (requireBrowserLane).
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { requireBrowserLane } from "./support/requireBrowserLane";

type Drawn = {
  composerRadius: string;
  headerTools: string;
  bubbleRadius: string;
  bubbleRule: string;
  userAlign: string;
};

await requireBrowserLane("agent-pane-chat-layout-browser.test.ts", async () => {
  /** Runs in the page: what the three slots draw. */
  function measure(): Drawn {
    const style = (selector: string) => getComputedStyle(document.querySelector(selector)!);
    return {
      composerRadius: style(".acpmux-composer-box").borderTopLeftRadius,
      headerTools: style(".acpmux-header .acpmux-header-tools").opacity,
      bubbleRadius: style(".cv-user__bubble").borderTopLeftRadius,
      bubbleRule: style(".cv-user__bubble").boxShadow,
      userAlign: style(".cv-user").alignItems,
    };
  }

  setDefaultTimeout(240_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("agent-pane-chat-layout-browser: skipping (run `bunx playwright install chromium`)");
    describe.skip("chat layout", () => test("chromium", () => {}));
    return;
  }
  const webviews = path.resolve(import.meta.dir, "..");
  const { createServer } = await import("vite");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;
  const url = (variant: string) =>
    `http://127.0.0.1:${(vite!.httpServer!.address() as { port: number }).port}${galleryFrame("agent-pane.chat-layout", { variant, width: "normal", reducedMotion: 1 })}`;

  beforeAll(async () => {
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    browser = await chromium.launch({ headless: true });
    await warmGalleryFrame(vite, "agent-pane.chat-layout", { browser });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  const drawn = async (variant: string): Promise<Drawn> => {
    const page = await browser!.newPage({ viewport: { width: 900, height: 700 } });
    try {
      for (;;) {
        try {
          await page.goto(url(variant));
          await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1", undefined, {
            timeout: 90_000,
          });
          break;
        } catch (error) {
          if (!/context was destroyed|navigat/i.test(String(error))) throw error;
        }
      }
      await page.locator(".acpmux-composer-box").first().waitFor();
      await page.locator(".cv-user__bubble").first().waitFor();
      // The pointer rests off the header, where the quiet header's tools fade.
      await page.mouse.move(450, 400);
      const measured = await page.evaluate(measure);
      console.log(`chat-layout ${variant}: ${JSON.stringify(measured)}`);
      return measured;
    } finally {
      await page.close();
    }
  };

  let base: Drawn;
  beforeAll(async () => {
    base = await drawn("default");
  });

  test("the default draws a rounded box, a full header and bubbles on the trailing side", () => {
    expect(parseFloat(base.composerRadius)).toBeGreaterThan(8);
    expect(base.headerTools).toBe("1");
    expect(base.userAlign).not.toBe("flex-start");
  });

  test("Message Box Shape: Square draws a square corner, Pill a rounder one", async () => {
    expect(parseFloat((await drawn("square")).composerRadius)).toBe(4);
    expect(parseFloat((await drawn("pill")).composerRadius)).toBeGreaterThan(parseFloat(base.composerRadius));
  });

  test("Chat Header: Quiet hides the header's tools until the pointer is over it", async () => {
    expect((await drawn("quiet")).headerTools).toBe("0");
  });

  test("Message Layout: Flat Rows and Cards move the prompt to the leading edge", async () => {
    const flat = await drawn("flat");
    expect(flat.userAlign).toBe("flex-start");
    expect(flat.bubbleRadius).toBe("0px");
    expect(flat.bubbleRule).toContain("inset");
    const card = await drawn("card");
    expect(card.userAlign).toBe("flex-start");
    expect(card.bubbleRadius).not.toBe("0px");
  });
});
