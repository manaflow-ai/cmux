// The scroll-up duress gate (support/scrollUpDuress.ts runs it). Leo, 2026-12-15: "as i scroll up there's this
// hitch some kind of pagination doesn't feel smooth it snaps back a tiny bit as i scroll".
// On every painted frame of a trackpad scroll up a long chat that pages older history in, with a reply streaming and
// other work on the main thread, the row in view moves exactly with the wheel: no frame moves it more than 1 px
// otherwise, against the wheel or in a quiet frame. Zero allowed. The gate runs WebKit, the engine NIGHTLY ships (a
// WKWebView, which has no scroll anchoring of its own); DURESS_ENGINES=webkit,chromium adds Chromium, which still moves
// one frame 22.75 px as a 5 kpx older page lands (8 rounds, 7438 frames), and the perf cron's run reports both.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";
import { ROUNDS, runDuress, SWIPES } from "./support/scrollUpDuress";

await requireBrowserLane("transcript-scroll-up-duress.test.ts", async () => {
  setDefaultTimeout(600_000);
  const { chromium, webkit } = await import("playwright");
  const only = (process.env.DURESS_ENGINES ?? "webkit").split(",");
  for (const [name, engine] of [
    ["webkit", webkit],
    ["chromium", chromium],
  ] as const) {
    if (!only.includes(name)) continue;
    if (!(await probeEngineOrSkip("transcript-scroll-up-duress.test.ts", name, engine))) continue;
    describe(`scroll-up duress (${name})`, () => {
      let result: Awaited<ReturnType<typeof runDuress>> | undefined;
      beforeAll(async () => {
        result = await runDuress(engine, name);
      });
      afterAll(() => {
        result = undefined;
      });
      test("streams a reply and pages older history while the reader swipes up", () => {
        expect(result!.streaming).toBe(true);
        expect(result!.compared).toBeGreaterThan(SWIPES * ROUNDS * 30);
      });
      test("the row in view never moves against the reader, or more than 1 px past the wheel", () => {
        expect(result!.reversals).toEqual([]);
        expect(result!.jumps).toEqual([]);
      });
    });
  }
});
