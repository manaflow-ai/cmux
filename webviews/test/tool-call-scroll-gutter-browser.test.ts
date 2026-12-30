// cmux-web-test-timeout: 180
// l10n-allow-file: test fixture tool rows and durations, not shipped UI.
// Leo 2026-12-18: "we should not have a scroll gutter when the user clicks on the thumb in tool calls!"
// Under macOS "Automatically"/"When scrolling" (`data-scrollers="overlay"`), a scrollable tool-call
// container without shared `::-webkit-scrollbar` styling fell back to native WebKit overlay scrollbars,
// which expand into a translucent bordered track/gutter right over right-aligned timestamps (`50s`,
// `22s`, `49s`) on hover or click/drag. `TOOL_SCROLLER_CSS` (scrollers.ts) draws only the thin themed
// pill thumb on a transparent, borderless track across both `overlay` and `legacy` modes while keeping
// `overflow-y: auto` so non-overflowing runs reserve zero gutter width.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import { PNG } from "pngjs";
import { NEAR_ATTRIBUTE, SCROLLING_ATTRIBUTE, TOOL_SCROLLER_ATTRIBUTE } from "../src/scrollers";
import { installPaintedFrames } from "./support/paintedFrames";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("tool-call-scroll-gutter-browser.test.ts", async () => {
  setDefaultTimeout(120_000);
  let scrollerBundle = "";
  let conversationCss = "";

  const engines: [string, BrowserType][] = [];
  if (await probeEngineOrSkip("tool-call-scroll-gutter-browser.test.ts", "webkit", webkit))
    engines.push(["webkit", webkit]);
  if (await probeEngineOrSkip("tool-call-scroll-gutter-browser.test.ts", "chromium", chromium))
    engines.push(["chromium", chromium]);
  if (engines.length === 0) return;

  const browsers = new Map<string, Browser>();

  beforeAll(async () => {
    const entry = path.join(mkdtempSync(path.join(tmpdir(), "tool-call-scroll-gutter-")), "entry.ts");
    writeFileSync(
      entry,
      `import { installScrollers } from ${JSON.stringify(path.resolve(import.meta.dir, "../src/scrollers.ts"))};
       installScrollers(document);`,
    );
    const built = await Bun.build({ entrypoints: [entry], target: "browser", format: "iife" });
    scrollerBundle = await built.outputs[0]!.text();
    conversationCss = readFileSync(
      path.resolve(import.meta.dir, "../src/agent-session/acpmux/conversation/conversation.css"),
      "utf8",
    );
    for (const [name, engine] of engines) {
      browsers.set(
        name,
        await engine.launch({
          headless: true,
          ...(name === "chromium" ? { ignoreDefaultArgs: ["--hide-scrollbars"] } : {}),
        }),
      );
    }
  });

  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
  });

  /**
   * Compare an active-drag scrollbar strip PNG against the same strip captured at rest (when the
   * thumb is hidden). Any pixel outside the thumb span that changed indicates a drawn track/gutter
   * fill or vertical border line.
   */
  function diffVerticalStrip(
    restBuf: Buffer,
    activeBuf: Buffer,
    tolerance = 10,
  ): {
    width: number;
    height: number;
    topBandInk: number;
    bottomBandInk: number;
    thumbInk: number;
  } {
    const rest = PNG.sync.read(restBuf);
    const active = PNG.sync.read(activeBuf);
    const width = Math.min(rest.width, active.width);
    const height = Math.min(rest.height, active.height);
    const rowCounts: number[] = [];
    let thumbInk = 0;
    for (let y = 0; y < height; y++) {
      let lit = 0;
      for (let x = 0; x < width; x++) {
        const i = (y * active.width + x) * 4;
        const j = (y * rest.width + x) * 4;
        const diff =
          Math.abs(active.data[i]! - rest.data[j]!) +
          Math.abs(active.data[i + 1]! - rest.data[j + 1]!) +
          Math.abs(active.data[i + 2]! - rest.data[j + 2]!);
        if (diff > tolerance) lit++;
      }
      rowCounts.push(lit);
      thumbInk += lit;
    }
    const topBandEnd = Math.max(1, Math.floor(height * 0.1));
    const bottomBandStart = Math.min(height - 1, Math.floor(height * 0.9));
    let topBandInk = 0;
    let bottomBandInk = 0;
    for (let y = 0; y < topBandEnd; y++) topBandInk += rowCounts[y]!;
    for (let y = bottomBandStart; y < height; y++) bottomBandInk += rowCounts[y]!;
    return { width, height, topBandInk, bottomBandInk, thumbInk };
  }

  async function paintFrames(page: Page, count = 2): Promise<void> {
    for (let i = 0; i < count; i++) await page.evaluate(() => window.cmuxPaintFrame());
  }

  /** Realistic `.cv-run-scroll` fixture using the shipped `conversation.css` and `scrollers.ts`. */
  function buildToolRunHtml(mode: "overlay" | "legacy", withScrollers = true): string {
    const rows = [
      ["Ran", "bun test webviews/test/scroll.test.ts", "50s"],
      ["Read", "webviews/src/scrollers.ts", "22s"],
      ["Ran", "scripts/cmux-next/check-scrollbars.sh", "49s"],
      ["Searched", "cv-run-scroll across webviews/src", "14s"],
      ["Read", "conversation/RunScroll.tsx", "31s"],
      ["Read", "conversation/ToolRow.tsx", "8s"],
      ["Ran", "bun run typecheck", "42s"],
      ["Read", "conversation/ToolOutputBody.tsx", "19s"],
      ["Ran", "vp fmt --check", "55s"],
      ["Read", "conversation/McpCallRows.tsx", "11s"],
      ["Read", "conversation/ToolDetail.tsx", "16s"],
      ["Ran", "vp lint", "27s"],
      ["Read", "conversation/FileResultCard.tsx", "9s"],
      ["Read", "conversation/DispatchCard.tsx", "13s"],
      ["Ran", "bun test webviews/test/thin-scrollers.test.ts", "38s"],
      ["Read", "conversation/EditDiff.tsx", "12s"],
    ]
      .map(
        ([verb, label, dur]) => `
        <div class="cv-step">
          <div class="cv-tool is-strong">
            <span class="cv-tool__icon">•</span>
            <span class="cv-tool__text">${verb} <code>${label}</code></span>
            <span class="cv-command__meta"><span class="cv-command__time" style="opacity:1">${dur}</span></span>
          </div>
        </div>`,
      )
      .join("");
    return `<!doctype html>
      <html data-scrollers="${mode}" data-cmux-scroller-fade style="color:#e5e5e5;background:#1c1d20">
      <head>
        <style>
          :root {
            --grid-base: 4px;
            --cv-font: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
            --cv-mono: "SF Mono", ui-monospace, Menlo, monospace;
            --cv-font-size: 13px;
            --cv-tool-gap: 6px;
            --cv-tool-row-height: 26px;
            --cv-glyph-slot: 18px;
            --cv-glyph-line: 18px;
            --cv-text: #e5e5e5;
            --cv-activity-text: #b8bdc7;
            --cv-text-muted: #8c93a0;
            --ds-space-2: 8px;
          }
          body {
            margin: 0;
            padding: 24px;
            background: #1c1d20;
            color: #e5e5e5;
            font-family: var(--cv-font);
            font-size: 13px;
          }
          .demo-card {
            width: 460px;
            background: #1c1d20;
            border-radius: 10px;
            padding: 8px 10px;
          }
          .cv-tool__text {
            flex: 1 1 auto;
            min-width: 0;
            overflow: hidden;
            text-overflow: ellipsis;
            white-space: nowrap;
          }
          .cv-tool__icon {
            flex: none;
            width: 16px;
            text-align: center;
            color: #7d8594;
          }
          ${conversationCss}
        </style>
        ${withScrollers ? `<script>${scrollerBundle}</script>` : ""}
      </head>
      <body>
        <div class="demo-card">
          <div id="run-scroll" class="cv-run-scroll" data-fade-top="" data-fade-bottom="">
            <div class="cv-tool-run">
              <div class="cv-steps">${rows}</div>
            </div>
          </div>
        </div>
      </body>
      </html>`;
  }

  for (const [engineName] of engines) {
    describe(engineName, () => {
      for (const scrollerMode of ["overlay", "legacy"] as const) {
        test(`.cv-run-scroll (${scrollerMode}): clicking/dragging thumb draws zero gutter/borders and keeps durations clear`, async () => {
          const page = await browsers.get(engineName)!.newPage({ viewport: { width: 560, height: 320 } });
          try {
            await page.setContent(buildToolRunHtml(scrollerMode, true));
            await installPaintedFrames(page);
            await paintFrames(page, 2);

            const box = page.locator("#run-scroll");
            const metrics = await box.evaluate((el) => {
              const node = el as HTMLElement;
              const rect = node.getBoundingClientRect();
              const firstRow = node.querySelector<HTMLElement>(".cv-tool")!.getBoundingClientRect();
              const firstTime = node.querySelector<HTMLElement>(".cv-command__time")!.getBoundingClientRect();
              return {
                x: rect.left,
                y: rect.top,
                width: rect.width,
                height: rect.height,
                offsetWidth: node.offsetWidth,
                clientWidth: node.clientWidth,
                lane: node.offsetWidth - node.clientWidth,
                scrollHeight: node.scrollHeight,
                clientHeight: node.clientHeight,
                rowRight: firstRow.right,
                timeRight: firstTime.right,
                contentRight: rect.left + node.clientWidth,
              };
            });

            expect(metrics.scrollHeight).toBeGreaterThan(metrics.clientHeight + 40);
            // Thin custom scrollbar lane (<= 8px, never native 15px gutter), and rows/durations end clear of it.
            expect(metrics.lane).toBeGreaterThan(0);
            expect(metrics.lane).toBeLessThanOrEqual(8);
            expect(metrics.rowRight).toBeLessThanOrEqual(metrics.contentRight + 0.5);
            expect(metrics.timeRight).toBeLessThanOrEqual(metrics.contentRight + 0.5);

            // Hovering the right edge at rest before scrolling must NOT reveal a thumb.
            const laneCenterX = metrics.x + metrics.width - metrics.lane / 2;
            await page.mouse.move(laneCenterX, metrics.y + 40);
            await paintFrames(page, 2);
            expect(await box.getAttribute(NEAR_ATTRIBUTE)).toBeNull();

            // Capture the at-rest scrollbar strip (thumb hidden) for exact pixel diffing.
            const stripClip = {
              x: Math.floor(metrics.x + metrics.clientWidth),
              y: Math.floor(metrics.y),
              width: Math.ceil(metrics.lane),
              height: Math.floor(metrics.height),
            };
            const restStripBuf = await page.screenshot({ clip: stripClip });

            // Scroll with wheel to reveal the thumb (`data-cmux-scrolling`).
            await page.mouse.move(metrics.x + 24, metrics.y + 24);
            await page.mouse.wheel(0, 80);
            await page.waitForFunction((attr) => {
              const el = document.getElementById("run-scroll");
              return Boolean(el && el.scrollTop > 5 && el.hasAttribute(attr));
            }, SCROLLING_ATTRIBUTE);
            // Place thumb cleanly in the middle so both top and bottom track bands sit clear of it.
            const thumbGeo = await box.evaluate((node) => {
              const maxScroll = node.scrollHeight - node.clientHeight;
              node.scrollTop = Math.round(maxScroll * 0.45);
              const thumbRatio = node.clientHeight / node.scrollHeight;
              const thumbHeight = Math.max(24, node.clientHeight * thumbRatio);
              const thumbTop = (node.scrollTop / maxScroll) * (node.clientHeight - thumbHeight);
              const rect = node.getBoundingClientRect();
              return {
                scrollTop: node.scrollTop,
                thumbCenterY: rect.top + thumbTop + thumbHeight / 2,
              };
            });
            await paintFrames(page, 2);

            // Move pointer onto the shown thumb (`data-cmux-near`), press mouse down, and drag down.
            await page.mouse.move(laneCenterX, thumbGeo.thumbCenterY);
            await paintFrames(page, 3);
            await page.mouse.down();
            await page.mouse.move(laneCenterX, thumbGeo.thumbCenterY + 18, { steps: 3 });
            await paintFrames(page, 2);

            const afterDragTop = await box.evaluate((node) => node.scrollTop);
            expect(afterDragTop).toBeGreaterThan(thumbGeo.scrollTop);

            // Capture the scrollbar strip while mouse button is held down on the thumb!
            const activeStripBuf = await page.screenshot({ clip: stripClip });
            const strip = diffVerticalStrip(restStripBuf, activeStripBuf);
            // Thumb itself MUST be drawn while actively dragging, and top/bottom track bands MUST
            // match the at-rest strip (zero translucent gutter fill, zero vertical border lines).
            expect(strip.thumbInk).toBeGreaterThan(0);
            expect(strip.topBandInk).toBe(0);
            expect(strip.bottomBandInk).toBe(0);

            if (process.env.CAPTURE_STDOUT === "1" && scrollerMode === "overlay") {
              const clip = {
                x: Math.max(0, Math.floor(metrics.x + metrics.width - 280)),
                y: Math.max(0, Math.floor(metrics.y - 16)),
                width: 300,
                height: Math.floor(metrics.height + 32),
              };
              const afterShot = await page.screenshot({ clip });
              console.log(`PNG_B64:${engineName}-after:${afterShot.toString("base64")}`);
              await page.mouse.up();

              // Apples-to-apples BEFORE screenshot: exact same HTML under `data-scrollers="overlay"`
              // WITHOUT `TOOL_SCROLLER_CSS` (identical to origin/feat-cmux-next).
              const beforePage = await browsers.get(engineName)!.newPage({ viewport: { width: 560, height: 320 } });
              try {
                await beforePage.setContent(buildToolRunHtml("overlay", false));
                await installPaintedFrames(beforePage);
                await beforePage.evaluate(() => {
                  const el = document.getElementById("run-scroll")!;
                  el.scrollTop = Math.round((el.scrollHeight - el.clientHeight) * 0.45);
                });
                await paintFrames(beforePage, 2);
                const beforeGeo = await beforePage.evaluate(() => {
                  const el = document.getElementById("run-scroll")!;
                  const rect = el.getBoundingClientRect();
                  const lane = el.offsetWidth - el.clientWidth;
                  const maxScroll = el.scrollHeight - el.clientHeight;
                  const thumbRatio = el.clientHeight / el.scrollHeight;
                  const thumbHeight = Math.max(24, el.clientHeight * thumbRatio);
                  const thumbTop = (el.scrollTop / maxScroll) * (el.clientHeight - thumbHeight);
                  return {
                    x: rect.left,
                    y: rect.top,
                    width: rect.width,
                    height: rect.height,
                    lane,
                    thumbCenterY: rect.top + thumbTop + thumbHeight / 2,
                  };
                });
                await beforePage.mouse.move(
                  beforeGeo.x + beforeGeo.width - Math.max(beforeGeo.lane, 8) / 2,
                  beforeGeo.thumbCenterY,
                );
                await beforePage.mouse.down();
                await paintFrames(beforePage, 2);
                const beforeShot = await beforePage.screenshot({ clip });
                console.log(`BEFORE_LANE:${engineName}:${beforeGeo.lane}`);
                console.log(`PNG_B64:${engineName}-before:${beforeShot.toString("base64")}`);
                await beforePage.mouse.up();
              } finally {
                await beforePage.close();
              }
            }

            await page.mouse.up();
          } finally {
            await page.close();
          }
        });
      }

      test("short non-overflowing .cv-run-scroll reserves zero dead gutter width, and all tool-call scrollboxes stay gutter-free under overlay", async () => {
        const page = await browsers.get(engineName)!.newPage({ viewport: { width: 520, height: 640 } });
        try {
          // Install scrollers BEFORE creating the elements, matching desktop.ts (WebKit picks a
          // scroller's kind on creation: scrollers.ts SIDEWAYS_SCROLLER_ATTRIBUTE).
          await page.setContent(`<!doctype html>
            <html data-scrollers="overlay" style="color:#e5e5e5;background:#1e1e1e">
            <head><script>${scrollerBundle}</script></head>
            <body style="margin:0;padding:12px;background:#1e1e1e;display:grid;gap:8px">
              <div id="short-run" class="cv-run-scroll" style="width:240px;max-height:224px;overflow-y:auto;overflow-x:hidden;background:#1e1e1e">
                <div style="height:80px"></div>
              </div>
              <div id="md-out" class="cv-tool-output__markdown" style="width:240px;height:120px;overflow:auto;background:#1e1e1e"><div style="height:600px"></div></div>
              <pre id="mcp-body" class="cv-mcp-call__body" style="margin:0;width:240px;height:120px;overflow:auto;background:#1e1e1e"><div style="height:600px"></div></pre>
              <div id="detail-val" class="cv-tool-detail__value" style="width:240px;height:120px;overflow:auto;background:#1e1e1e"><div style="height:600px"></div></div>
              <div id="file-peek" class="cv-filepeek__body" style="width:240px;height:120px;overflow:auto;background:#1e1e1e"><div style="height:600px"></div></div>
              <div id="custom-tool" ${TOOL_SCROLLER_ATTRIBUTE} style="width:240px;height:120px;overflow:auto;background:#1e1e1e"><div style="height:600px"></div></div>
            </body></html>`);
          await installPaintedFrames(page);
          await paintFrames(page, 2);

          const lanes = await page.evaluate(() => {
            const ids = ["short-run", "md-out", "mcp-body", "detail-val", "file-peek", "custom-tool"] as const;
            return Object.fromEntries(
              ids.map((id) => {
                const el = document.getElementById(id)!;
                return [id, el.offsetWidth - el.clientWidth];
              }),
            );
          });

          // Non-overflowing run reserves ZERO gutter width.
          expect(lanes["short-run"]).toBe(0);
          // Every overflowing tool-call scrollbox uses the thin 8px custom gutterless scroller.
          for (const id of ["md-out", "mcp-body", "detail-val", "file-peek", "custom-tool"] as const) {
            expect(lanes[id]).toBeGreaterThan(0);
            expect(lanes[id]).toBeLessThanOrEqual(8);
          }

          // Capture at-rest strip of `md-out`, then scroll to middle & hold thumb down to verify zero track/borders.
          const md = await page.evaluate(() => {
            const el = document.getElementById("md-out")!;
            const rect = el.getBoundingClientRect();
            return {
              x: rect.left,
              y: rect.top,
              width: rect.width,
              height: rect.height,
              clientWidth: el.clientWidth,
              lane: el.offsetWidth - el.clientWidth,
            };
          });
          const stripClip = {
            x: Math.floor(md.x + md.clientWidth),
            y: Math.floor(md.y),
            width: Math.ceil(md.lane),
            height: Math.floor(md.height),
          };
          const restStripBuf = await page.screenshot({ clip: stripClip });
          await page.evaluate(() => {
            document.getElementById("md-out")!.scrollTop = 240;
          });
          await paintFrames(page, 2);
          await page.mouse.move(md.x + md.width - md.lane / 2, md.y + md.height / 2);
          await page.mouse.down();
          await paintFrames(page, 2);
          const activeStripBuf = await page.screenshot({ clip: stripClip });
          await page.mouse.up();
          const strip = diffVerticalStrip(restStripBuf, activeStripBuf);
          expect(strip.thumbInk).toBeGreaterThan(0);
          expect(strip.topBandInk).toBe(0);
          expect(strip.bottomBandInk).toBe(0);
        } finally {
          await page.close();
        }
      });
    });
  }
});
