// The live line's leaving words fade out through its top edge, never a hard cut (Leo, 2026-11-29: "on
// the thinking to tool call swapover thing, you need to be fading the top edge as the thing gets traded
// out so that it's not a weird jarring cut at the top"). On the scripted `arrive-tool` turn
// (thinking-tool-swap-frames.test.ts's page and gate) every 120 Hz frame of the hand-over reads where
// the leaving words (`.cv-roll-out`) are clipped and how much ink the line's soft edge (motion.css
// `data-text-roll`, its mask on `.cv-worked--live`) leaves them at that clip: the cut's ink. A clip that
// sits inside the mask's fade, not at its transparent end, draws the words' tops sliced off at that ink.
// Before this change the words' own row (20 px) clipped them 4 px under the line's top (a 28 px row),
// where the fade was about half way: a cut at ~0.5 ink every roll. Bound: the cut's ink stays under 0.35.
// CMUX_SWAP_LOOK=<arm> reads another hand-over look, CMUX_EDGE_LOOK=row the clip before this (red); CMUX_EDGE_PRINT=1 prints each frame.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { recordSwap, SWAP_ARM_QUERY, SWAP_PAGE, swapFrameGate } from "./support/thinkingToolSwap";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("thinking-swap-top-edge.test.ts", async () => {
  /// One frame's top edge: where the leaving words are clipped, how far their glyphs reach over it, and
  /// the soft edge's ink there (runs in the page).
  function readTopEdge() {
    const line = document.querySelector<HTMLElement>('.acpmux-row[data-row-id="thinking-live"] .cv-worked--live');
    const out = line?.querySelector<HTMLElement>(".cv-roll-out");
    if (!line || !out) return undefined;
    const host = line.getBoundingClientRect();
    // The highest clip over the words: each ancestor up to the line that clips its block axis.
    let clipTop = Number.NEGATIVE_INFINITY;
    for (let at: HTMLElement | null = out.parentElement; at; at = at.parentElement) {
      const style = getComputedStyle(at);
      if (style.overflowY !== "visible") clipTop = Math.max(clipTop, at.getBoundingClientRect().top);
      if (at === line) break;
    }
    // The glyphs' own top: the pseudo text has no range, so the text's ascent is the font's, read from
    // the words' box (their line box is the row's, the glyphs sit centred in it).
    const words = out.getBoundingClientRect();
    const style = getComputedStyle(out);
    const font = Number.parseFloat(style.fontSize);
    const lineHeight = Number.parseFloat(style.lineHeight) || words.height;
    const glyphTop = words.top + (lineHeight - font) / 2;
    const glyphBottom = glyphTop + font;
    const edge = Number.parseFloat(getComputedStyle(line).getPropertyValue("--ui-text-roll-edge")) || 0;
    // The line's soft edge (motion.css `data-text-roll`): a mask from transparent at the line's top to
    // full ink `edge`% down it. Read from the roll's state, not the computed mask: the page strips the
    // scroller's masks so its edge fade never covers the line (thinkingToolSwap.ts `recordSwap`).
    const masked = line.hasAttribute("data-text-roll");
    const fadePx = (edge / 100) * host.height;
    const inkAt = (y: number) => {
      if (!masked) return 1;
      if (y <= host.top) return 0;
      if (fadePx <= 0) return 1;
      return Math.min(1, (y - host.top) / fadePx);
    };
    const crossing = glyphTop < clipTop && glyphBottom > clipTop;
    const opacity = Number.parseFloat(getComputedStyle(out).opacity);
    return {
      clipTop: Math.round((clipTop - host.top) * 100) / 100,
      glyphTop: Math.round((glyphTop - host.top) * 100) / 100,
      edge,
      crossing,
      opacity,
      // The ink of the first whole pixel row under the clip: how hard the cut reads.
      cutInk: crossing ? Math.round(inkAt(clipTop + 1) * opacity * 1000) / 1000 : 0,
    };
  }

  setDefaultTimeout(180_000);
  const look = process.env.CMUX_SWAP_LOOK ?? "";
  const edgeLook = process.env.CMUX_EDGE_LOOK ?? "";
  let vite: Awaited<ReturnType<typeof import("vite").createServer>> | undefined;
  beforeAll(async () => {
    const { createServer } = await import("vite");
    const webviews = path.resolve(import.meta.dir, "..");
    vite = await createServer({
      root: webviews,
      configFile: path.join(webviews, "vite.config.ts"),
      mode: "production",
      define: { "process.env.NODE_ENV": JSON.stringify("production") },
      cacheDir: path.join(webviews, "node_modules/.vite-thinking-swap-top-edge"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, SWAP_PAGE);
  });
  afterAll(async () => {
    await vite?.close();
  });

  test(`the leaving words fade out through the line's top edge, no hard cut (${look || "shipped"}${edgeLook ? `, edge ${edgeLook}` : ""})`, async () => {
    const { port } = vite!.httpServer!.address() as { port: number };
    const browser = await chromium.launch({
      headless: true,
      ...(process.env.CMUX_BROWSER_EXECUTABLE && { executablePath: process.env.CMUX_BROWSER_EXECUTABLE }),
    });
    try {
      const page = await browser.newPage({ viewport: { width: 760, height: 640 } });
      await page.addInitScript(swapFrameGate);
      await page.goto(
        `http://127.0.0.1:${port}${SWAP_PAGE}?clock=frames&rows=1${SWAP_ARM_QUERY}${look ? `&liveSwap=${look}` : ""}${edgeLook ? `&liveEdge=${edgeLook}` : ""}`,
      );
      const edges: NonNullable<ReturnType<typeof readTopEdge>>[] = [];
      await recordSwap(page, async () => {
        const edge = await page.evaluate(readTopEdge);
        if (edge) edges.push(edge);
      });
      const crossing = edges.filter((edge) => edge.crossing);
      const worst = Math.max(0, ...crossing.map((edge) => edge.cutInk));
      if (process.env.CMUX_EDGE_PRINT) for (const edge of edges) console.log(JSON.stringify(edge));
      console.log(
        `top edge (${look || "shipped"}${edgeLook ? `, edge ${edgeLook}` : ""}): ${crossing.length} frames cross the clip at ${crossing[0]?.clipTop ?? "-"} px; cut ink max ${worst}`,
      );
      // The leaving words do cross the line's top (the roll is drawn at all).
      expect(crossing.length).toBeGreaterThan(0);
      expect(worst).toBeLessThan(0.35);
    } finally {
      await browser.close();
    }
  });
});
