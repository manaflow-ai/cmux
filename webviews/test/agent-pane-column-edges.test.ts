// Every block in the agent chat column starts on the column's left edge (Leo 2026-10-14: a
// recurring left indent on the queue and other blocks inserted over the composer), and the
// transcript's rows on the composer's + glyph (ask-2351b8cf41). The column edge is the composer card's left; each block's visible left is its own box when it paints (fill,
// background image, border or shadow), else where its first text or icon starts. Real gallery frames at a wide and
// a narrow pane; the failure lists every offender with its offset from the edge in px. A user
// bubble stands at the right, so the transcript reads the other rows.
//
// Real Chromium from Playwright; CI fails the file when it cannot launch (requireBrowserLane).
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { requireBrowserLane } from "./support/requireBrowserLane";

type Frame = { entry: string; variant: string; edge: string; blocks: Record<string, string> };

await requireBrowserLane("agent-pane-column-edges.test.ts", async () => {
  /** The frames and, in each, the blocks that sit in the column, by selector. A chat that has sent
   *  shows no location strip (#20869). The New Tab draws its strip as text over its card, its folder
   *  icon on the field's text edge (#21133), so its frame names no block: it is here for the narrow
   *  pane's card edge (below). */
  const FRAMES: Frame[] = [
    {
      entry: "agent-pane.bottom-stack",
      variant: "trusted-permission-queue",
      edge: ".acpmux-composer-box",
      blocks: {
        permission: ".acpmux-asks-stack > *",
      },
    },
    // The transcript's rows start where the composer's + glyph does, one column inside the card as
    // Claude Code draws it (conversation.css --cv-lead; ask-2351b8cf41, Leo 2026-11-22: "should we
    // tuck it in a bit more like claude code?").
    {
      entry: "agent-pane.bottom-stack",
      variant: "trusted-permission-queue",
      edge: ".acpmux-composer-box .acpmux-picker-button svg",
      blocks: {
        transcript: ".acpmux-row:not(.acpmux-user)",
      },
    },
    {
      entry: "agent-pane.bottom-stack",
      variant: "trust-declined-queue",
      edge: ".acpmux-composer-box",
      blocks: {
        "trust ask": ".acpmux-trust-ask",
      },
    },
    {
      entry: "agent-pane.new-tab",
      variant: "empty",
      edge: ".nt-box",
      blocks: {},
    },
  ];
  const WIDTHS = [1100, 420];
  setDefaultTimeout(240_000);
  const webviews = path.resolve(import.meta.dir, "..");
  const { createServer } = await import("vite");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;

  beforeAll(async () => {
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    browser = await chromium.launch({ headless: true });
    await warmGalleryFrame(vite, ["agent-pane.bottom-stack", "agent-pane.new-tab", "agent-pane.composer"], { browser });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  /** Runs in the page: each block's visible left minus the edge's left, and the edge's left. */
  function offsets({ edge, blocks }: { edge: string; blocks: Record<string, string> }) {
    const painted = (el: Element) => {
      const s = getComputedStyle(el);
      const fill = s.backgroundColor !== "rgba(0, 0, 0, 0)" && s.backgroundColor !== "transparent";
      // A mark drawn only as a gradient paints too (a background image, no fill).
      const image = s.backgroundImage !== "none";
      return fill || image || parseFloat(s.borderLeftWidth) > 0 || s.boxShadow !== "none";
    };
    const shown = (el: Element) => {
      const s = getComputedStyle(el);
      return s.display !== "none" && s.visibility !== "hidden" && el.getBoundingClientRect().width > 0;
    };
    const visibleLeft = (el: Element) => {
      if (painted(el)) return el.getBoundingClientRect().left;
      let best = Infinity;
      const walker = document.createTreeWalker(el, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT);
      for (let node = walker.nextNode(); node; node = walker.nextNode()) {
        if (node.nodeType === Node.TEXT_NODE) {
          if (!node.textContent?.trim()) continue;
          const range = document.createRange();
          range.selectNodeContents(node);
          const rect = range.getBoundingClientRect();
          if (rect.width) best = Math.min(best, rect.left);
        } else if (shown(node as Element) && (painted(node as Element) || (node as Element).matches("svg, img"))) {
          best = Math.min(best, (node as Element).getBoundingClientRect().left);
        }
      }
      return best;
    };
    const edgeLeft = document.querySelector(edge)!.getBoundingClientRect().left;
    const found: Record<string, number | null> = {};
    // Which element each block is, for the failure: its row id, its classes and its first words.
    const what: Record<string, string> = {};
    for (const [name, selector] of Object.entries(blocks)) {
      const el = [...document.querySelectorAll(selector)].find(shown);
      found[name] = el ? Math.round(visibleLeft(el) - edgeLeft) : null;
      if (el) {
        const words = (el.textContent ?? "").trim().replace(/\s+/g, " ").slice(0, 40);
        what[name] = `${el.getAttribute("data-row-id") ?? ""} .${[...el.classList].join(".")} "${words}"`;
      }
    }
    return { edgeLeft, found, what };
  }

  test("every block in the chat column starts on the column's left edge", async () => {
    const port = (vite!.httpServer!.address() as { port: number }).port;
    const offenders: string[] = [];
    const missing: string[] = [];
    const edges: Record<string, number> = {};
    for (const width of WIDTHS) {
      for (const frame of FRAMES) {
        const page = await browser!.newPage({ viewport: { width, height: 760 } });
        await page.goto(`http://127.0.0.1:${port}${galleryFrame(frame.entry, { variant: frame.variant })}`);
        // The first page waits on a cold Vite compiling the gallery, past 30 s on a busy runner.
        await page.locator(frame.edge).first().waitFor({ timeout: 90_000 });
        await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1", undefined, {
          timeout: 30_000,
        });
        const { edgeLeft, found, what } = await page.evaluate(offsets, frame);
        await page.close();
        const label = `${frame.entry}:${frame.variant} @${width}`;
        // The card's edge, not the + glyph the transcript frame measures from.
        edges[label] ??= Math.round(edgeLeft);
        for (const [name, offset] of Object.entries(found)) {
          if (offset === null) missing.push(`${label} ${name}`);
          else if (Math.abs(offset) > 1) {
            offenders.push(`${label} ${name} ${offset > 0 ? "+" : ""}${offset}px`);
            console.log(`COLUMN_EDGES_OFFENDER ${label} ${name} ${offset}px: ${what[name]}`);
          }
        }
      }
      // In a narrow pane the New Tab card and the chat's composer card stand at the same page edge.
      if (width > 600) continue;
      const chat = edges[`agent-pane.bottom-stack:trusted-permission-queue @${width}`]!;
      const newTab = edges[`agent-pane.new-tab:empty @${width}`]!;
      if (Math.abs(newTab - chat) > 1) {
        offenders.push(`agent-pane.new-tab:empty @${width} card ${newTab - chat}px from the chat's`);
      }
    }
    expect({ missing, offenders }).toEqual({ missing: [], offenders: [] });
  });

  test("pending prompts share the transcript and line up at both pane widths", async () => {
    const port = (vite!.httpServer!.address() as { port: number }).port;
    for (const width of WIDTHS) {
      for (const variant of ["queued-paused", "queued-steering"]) {
        const page = await browser!.newPage({ viewport: { width, height: 760 } });
        try {
          await page.goto(`http://127.0.0.1:${port}${galleryFrame("agent-pane.composer", { variant })}`);
          const list = page.locator(".acpmux-scroll .acpmux-transcript-queue");
          await list.waitFor({ timeout: 90_000 });
          await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1", undefined, {
            timeout: 30_000,
          });
          const { textStarts, cardRows, scrolls } = await list.evaluate((queue) => {
            const left = queue.getBoundingClientRect().left;
            return {
              textStarts: [...queue.querySelectorAll(".acpmux-queued-text")].map((text) =>
                Math.round(text.getBoundingClientRect().left - left),
              ),
              cardRows: document.querySelectorAll(".acpmux-composer .acpmux-queued").length,
              scrolls: queue.scrollHeight > queue.clientHeight + 1,
            };
          });
          const label = `${variant} @${width}`;
          expect(textStarts.length, label).toBeGreaterThan(1);
          expect(textStarts, label).toEqual(textStarts.map(() => 0));
          expect({ cardRows, scrolls }, label).toEqual({ cardRows: 0, scrolls: false });
        } finally {
          await page.close();
        }
      }
    }
  });
});
