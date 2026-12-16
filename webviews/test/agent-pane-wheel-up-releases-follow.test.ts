// cmux-web-test-timeout: 900
// l10n-allow-file: test fixture prompts, replies and commands, not shipped UI.
// Any upward scroll lets go of the latest row, however gentle, while the agent streams (#85425: "sometimes i
// scroll and it doesnt let me go up unless i scroll very hard"). A running turn streams its reply; the
// reader at the end wheels up in small trackpad steps. The view must leave the end and stay where the reader
// put it while the reply keeps streaming below.
//
// One chat of 30 finished turns and a running one (support/papercutChat.ts) through the pane's dev entry and
// a stand-in acpmux. Real Chromium and WebKit (the app's engine) with real wheel events. Locally:
//   CMUX_BROWSER_TESTS=1 bun test test/agent-pane-wheel-up-releases-follow.test.ts
import { afterAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import { papercutPane, type PapercutStep } from "./support/papercutChat";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("agent-pane-wheel-up-releases-follow.test.ts", async () => {
  setDefaultTimeout(600_000);
  const engines: [string, BrowserType][] = [];
  for (const engine of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as [string, BrowserType][]) {
    try {
      await (await engine[1].launch({ headless: true })).close();
      engines.push(engine);
    } catch {
      console.warn(`agent-pane-wheel-up-releases-follow: skipping ${engine[0]}`);
    }
  }
  if (engines.length === 0) {
    describe.skip("wheel up releases follow", () => test("browsers", () => {}));
    return;
  }
  const browsers: Browser[] = [];
  afterAll(async () => {
    for (const browser of browsers) await browser.close();
  });

  const chunk = (text: string): PapercutStep => [
    "in",
    "agent_message_chunk",
    {
      method: "session/update",
      params: {
        sessionId: "agent-1",
        update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text } },
      },
    },
  ];
  const fromEnd = (page: Page) =>
    page.evaluate(() => {
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      return scroller.scrollHeight - scroller.clientHeight - scroller.scrollTop;
    });

  /// `lag`: frames between the scroller moving and its wheel event reaching the page. WebKit scrolls a
  /// passive-wheel scroller on its scrolling thread and hands the page the wheel later (the more so while a
  /// streaming render keeps the main thread busy), so the scroll event can come first. `undefined`: a real
  /// Playwright wheel (event first, then the scroll).
  const cases: { name: string; step: number; steps: number; stream: boolean; lag?: number }[] = [
    { name: "real wheel, 2 px steps while streaming", step: -2, steps: 30, stream: true },
    { name: "scroll first, wheel 1 frame late, 2 px steps while streaming", step: -2, steps: 30, stream: true, lag: 1 },
    { name: "scroll first, wheel 3 frames late, 2 px steps while streaming", step: -2, steps: 30, stream: true, lag: 3 },
    { name: "scroll first, wheel 3 frames late, 8 px steps while streaming", step: -8, steps: 10, stream: true, lag: 3 },
    { name: "scroll first, no wheel event, 2 px steps while streaming", step: -2, steps: 30, stream: true, lag: -1 },
    { name: "scroll first, wheel 3 frames late, 2 px steps, nothing streaming", step: -2, steps: 30, stream: false, lag: 3 },
  ];

  for (const [engine, type] of engines) {
    for (const each of cases) {
      test(`${engine}: ${each.name}: a gentle wheel up leaves the end and stays`, async () => {
        const browser = await type.launch({ headless: true });
        browsers.push(browser);
        const pane = await papercutPane(() => browser, { turns: 30, running: true });
        let streaming = each.stream;
        try {
          const page = await pane.open({ width: 900, height: 700 });
          {
            const [dir, kind, msg] = chunk("Streaming the reply. ");
            pane.record(kind, msg, dir);
          }
          // fixed-wait: let the first chunk land and the view follow it.
          await page.waitForTimeout(400);
          expect(await fromEnd(page)).toBeLessThanOrEqual(1);
          await page.evaluate(() => {
            (globalThis as { __cmuxScrollTrace?: unknown[] }).__cmuxScrollTrace = [];
          });
          let n = 0;
          const streamer = (async () => {
            while (streaming) {
              const [dir, kind, msg] = chunk(`word${n++} `.repeat(n % 7 === 0 ? 30 : 3));
              pane.record(kind, msg, dir);
              // fixed-wait: an agent's pacing between streamed chunks is the behavior under test.
              await new Promise((resolve) => setTimeout(resolve, 50));
            }
          })();
          await page.mouse.move(450, 300);
          if (each.lag === undefined) {
            for (let i = 0; i < each.steps; i++) {
              await page.mouse.wheel(0, each.step);
              // fixed-wait: a trackpad sends a wheel event about every frame.
              await page.waitForTimeout(16);
            }
          } else {
            await page.evaluate(
              ({ step, steps, lag }) =>
                new Promise<void>((resolve) => {
                  const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
                  const target =
                    document.elementFromPoint(450, 300) ?? scroller.querySelector(".acpmux-row") ?? scroller;
                  const wheels: number[] = [];
                  let frame = 0;
                  const tick = () => {
                    if (frame < steps) {
                      // The scrolling thread moves the view this frame.
                      scroller.scrollTop += step;
                      if (lag >= 0) wheels.push(frame + lag);
                    }
                    while (wheels.length && wheels[0]! <= frame) {
                      wheels.shift();
                      target.dispatchEvent(new WheelEvent("wheel", { deltaY: step, bubbles: true, cancelable: false }));
                    }
                    frame++;
                    if (frame < steps + Math.max(0, lag) + 2) requestAnimationFrame(tick);
                    else resolve();
                  };
                  requestAnimationFrame(tick);
                }),
              { step: each.step, steps: each.steps, lag: each.lag },
            );
          }
          const wanted = -each.step * each.steps;
          const justAfter = await fromEnd(page);
          // fixed-wait: the reply keeps streaming below the parked reader.
          await page.waitForTimeout(1200);
          const later = await fromEnd(page);
          streaming = false;
          await streamer;
          const trace = await page.evaluate(() =>
            ((globalThis as { __cmuxScrollTrace?: { writer: string; from: number; to: number }[] }).__cmuxScrollTrace ?? [])
              .slice(-25)
              .map((w) => `${w.writer}:${Math.round(w.from)}->${Math.round(w.to)}`),
          );
          console.log(
            `wheel-up ${engine} "${each.name}": asked ${wanted}px, from end just after ${justAfter.toFixed(1)}, ` +
              `after 1.2 s ${later.toFixed(1)}; writes ${JSON.stringify(trace)}`,
          );
          expect(justAfter).toBeGreaterThanOrEqual(wanted * 0.5);
          expect(later).toBeGreaterThanOrEqual(wanted * 0.5);
          await page.close();
        } finally {
          streaming = false;
          await pane.close();
        }
      });
    }
  }
});
