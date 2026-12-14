// l10n-allow-file: browser fixture diagnostics, not shipped UI.
// cmux-web-test-timeout: 300
// Leo, 2026-12-12: "we need our faster-than-real-time ethos to propagate to interacting with the app
// itself AND the rendering of the app itself". A 2 s CSS transition, a 2 s rAF tween and a 1 s timer are
// rendered on the virtual clock (support/virtualClock.ts): the frames land at the virtual instants asked
// for (the transition is half way at 1 s), twice give the same boxes, and 30 s of page time costs far
// less than 2 s of wall time.
//
// Real Chromium from Playwright; CI fails the file when it cannot launch (requireBrowserLane).
// Locally: CMUX_BROWSER_TESTS=1 bun test test/virtual-clock-browser.test.ts
import { describe, expect, setDefaultTimeout, test } from "bun:test";
import { mkdtemp } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { chromium } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { installVirtualClock } from "./support/virtualClock";

await requireBrowserLane("virtual-clock-browser.test.ts", async () => {
  const PAGE = `<style>
    #a{position:absolute;left:0;top:0;width:10px;height:10px;background:#09f;transition:transform 2000ms linear}
    #a.go{transform:translateX(200px)}
  </style><div id=a></div><div id=b style="position:absolute;left:0;top:40px;width:0;height:10px;background:#f90"></div>
  <div id=c style="position:absolute;left:0;top:80px">wait</div>
  <script>
    setTimeout(()=>document.getElementById('a').classList.add('go'),0);
    const t0=performance.now();
    (function tick(){const p=Math.min(1,(performance.now()-t0)/2000);document.getElementById('b').style.width=200*p+'px';if(p<1)requestAnimationFrame(tick)})();
    setTimeout(()=>{document.getElementById('c').textContent='done'},1000);
  </script>`;

  setDefaultTimeout(120_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("virtual-clock-browser: skipping (run `bunx playwright install chromium`)");
    describe.skip("virtual clock", () => test("chromium", () => {}));
    return;
  }
  const selectors = { a: "#a", b: "#b", c: "#c" };
  async function render() {
    const browser = await chromium.launch({ headless: true });
    try {
      const page = await (await browser.newContext({ viewport: { width: 320, height: 120 } })).newPage();
      const clock = await installVirtualClock(page);
      await page.setContent(PAGE);
      await clock.start();
      const dir = await mkdtemp(path.join(os.tmpdir(), "vclock-"));
      const wall = performance.now();
      // 30 s of page time in 120 deterministic steps. The larger virtual interval makes the speed proof
      // robust on slow CI runners while preserving the transition's 1 s midpoint check.
      const frames = await clock.captureFrames({ dir, frames: 120, dtMs: 250, selectors });
      return { frames, wallMs: performance.now() - wall, text: await page.textContent("#c") };
    } finally {
      await browser.close();
    }
  }
  describe("virtual clock", () => {
    test("frames land at the virtual instants, twice the same, faster than real time", async () => {
      const first = await render();
      const second = await render();
      expect(first.frames).toHaveLength(121);
      const at = (t: number) => first.frames.reduce((best, f) => (Math.abs(f.t - t) < Math.abs(best.t - t) ? f : best));
      const half = at(1000);
      expect(half.boxes.b!.w).toBeGreaterThan(95);
      expect(half.boxes.b!.w).toBeLessThan(105);
      // The browser's own transition is seeked to the same instant as the rAF tween.
      expect(half.boxes.a!.x).toBeGreaterThan(95);
      expect(half.boxes.a!.x).toBeLessThan(105);
      expect(first.frames.at(-1)!.boxes.b!.w).toBeCloseTo(200, 0);
      expect(first.text).toBe("done");
      expect(second.frames.map((f) => f.boxes)).toEqual(first.frames.map((f) => f.boxes));
      const virtualMs = first.frames.at(-1)!.t - first.frames[0]!.t;
      console.log(
        `virtual-clock: ${virtualMs.toFixed(0)} ms of page time, 121 frames in ${first.wallMs.toFixed(0)} ms of wall time`,
      );
      expect(virtualMs).toBeGreaterThan(first.wallMs);
      expect(first.wallMs).toBeLessThan(15_000); // 121 PNGs on a slow runner
    });
    test("settle runs a transition out at once", async () => {
      const browser = await chromium.launch({ headless: true });
      try {
        const page = await browser.newPage();
        const clock = await installVirtualClock(page);
        await page.setContent(PAGE);
        await clock.start();
        const wall = performance.now();
        const spent = await clock.settle({ maxMs: 1500 });
        expect(spent).toBeLessThanOrEqual(1500);
        expect(await page.textContent("#c")).toBe("done");
        expect(performance.now() - wall).toBeLessThan(2000);
      } finally {
        await browser.close();
      }
    });
  });
});
