// cmux-web-test-timeout: 600
// l10n-allow-file: test fixture prompts and streamed thinking, not shipped UI.
// Leo, 2026-11-29 (ask-f2414f5c8e): "when i scroll to bottom in the condition of my messages dont auto
// scroll me to the bottom and then some messages come in and you start thinking then i scroll to the
// bottom it jolts me up a bit to make sure i am within some pixel amount from the bottom. but that's
// weird. it should just calculate my scrollable allotment initially OR just not jolt and force me up as
// a correction in the frist place"
//
// On macOS a trackpad scroll that reaches the end stretches the scroller, and WebKit reports the stretch
// in `scrollTop`, past the scroller's end. The real WKWebView run of this flow (cmux#68906, run
// 46418051856) read 8219 against an end of 8210, back at the end two frames later. A native spring back
// takes far longer than two frames. Back at the end the view follows again, and every pass a thinking
// chunk starts puts a followed view at its end (`settleFollowBottomAt`). Its write landed on the end the
// stretch was already springing back to, and a write cancels WebKit's spring, so the view snapped up the
// whole stretch in one frame. That is the jolt.
//
// Chromium never overscrolls an element, so the stretch is drawn here as WebKit reports it (as
// agent-pane-bottom-rebound-follow.test.ts does): `scrollTop` reads the stretch over the real offset, a
// scroll event fires each frame, and a write to the offset ends the stretch, as it does in WebKit.
// Thinking streams all the while. Real Chromium against the pane's dev entry (support/papercutChat.ts).
// Locally: CMUX_BROWSER_TESTS=1 bun test test/agent-pane-end-spring-back-no-snap-browser.test.ts
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import { chromium, type Browser, type Page } from "playwright";
import { COMPOSER_EDITOR } from "../src/agent-session/acpmux/composerSelectors";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { papercutPane } from "./support/papercutChat";

await requireBrowserLane("agent-pane-end-spring-back-no-snap-browser.test.ts", async () => {
  /// px past the end per frame: the stretch the trackpad's last events pulled, then the spring back.
  const STRETCH = [3, 6, 8, 9, 9, 8, 8, 7, 7, 6, 6, 5, 5, 4, 4, 3, 3, 2, 2, 1, 1, 1, 0];
  /// The largest fall the spring back itself makes in a frame.
  const SPRING_STEP = Math.max(...STRETCH.slice(1).map((px, at) => STRETCH[at]! - px));

  /// Draws the stretch as WebKit reports it; a write to the offset ends it, as WebKit's does. Returns the
  /// offset read each frame, and the transcript's own writes while stretched.
  const springBack = (page: Page) =>
    page.evaluate(async (stretch) => {
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      const real = Object.getOwnPropertyDescriptor(Element.prototype, "scrollTop")!;
      let past = 0;
      let cut = false;
      const trace: { writer: string; from: number; to: number }[] = [];
      (globalThis as { __cmuxScrollTrace?: unknown }).__cmuxScrollTrace = trace;
      Object.defineProperty(scroller, "scrollTop", {
        configurable: true,
        get: () => (real.get!.call(scroller) as number) + past,
        set: (value: number) => {
          if (past > 0) cut = true;
          past = 0;
          real.set!.call(scroller, value);
        },
      });
      const frame = () => new Promise<void>((resolve) => requestAnimationFrame(() => resolve()));
      const tops: number[] = [];
      try {
        for (const px of stretch) {
          await frame();
          if (!cut) past = px;
          scroller.dispatchEvent(new Event("scroll"));
          tops.push(scroller.scrollTop);
        }
        await frame();
      } finally {
        delete (scroller as { scrollTop?: number }).scrollTop;
        delete (globalThis as { __cmuxScrollTrace?: unknown }).__cmuxScrollTrace;
      }
      const end = scroller.scrollHeight - scroller.clientHeight;
      return { tops, cut, writes: trace.length, end, fromEnd: end - scroller.scrollTop };
    }, STRETCH);

  const fromEnd = (page: Page) =>
    page.evaluate(() => {
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      return scroller.scrollHeight - scroller.clientHeight - scroller.scrollTop;
    });

  setDefaultTimeout(240_000);
  let browser: Browser;
  beforeAll(async () => {
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
  });

  const thought = (text: string) => ({
    method: "session/update",
    params: { sessionId: "agent-1", update: { sessionUpdate: "agent_thought_chunk", content: { type: "text", text } } },
  });

  /// Leo's flow: sends don't scroll to the end, a prompt sent from scrolled up, the turn's thinking
  /// streams, the reader scrolls back to the end and on past it; the stretch springs back.
  const backToTheEnd = async (thinking: boolean) => {
    const pane = await papercutPane(() => browser, { turns: 40, running: false });
    let stream: ReturnType<typeof setInterval> | undefined;
    try {
      const page = await pane.open({ width: 900, height: 760 });
      // fixed-wait: the open's own motion settles first (agent-pane-bottom-rebound-follow does the same).
      await page.waitForTimeout(1500);
      // "my messages dont auto scroll me to the bottom" (`agentPane.scrollToBottomOnSend` off).
      await page.evaluate(() => window.cmuxAcpmuxComposer?.({ scrollToBottomOnSend: false }));
      await page.locator(COMPOSER_EDITOR).first().click();
      await page.keyboard.type("Look at the relay");
      const box = (await page.locator(".acpmux-scroll").boundingBox())!;
      await page.mouse.move(box.x + box.width * 0.6, box.y + 150);
      for (let moved = 0; moved < 1200; moved += 40) await page.mouse.wheel(0, -40);
      // fixed-wait: the wheel's input hold runs out.
      await page.waitForTimeout(400);
      expect(await fromEnd(page)).toBeGreaterThan(400);
      const before = pane.prompts.length;
      await page.locator(COMPOSER_EDITOR).first().focus();
      await page.keyboard.press("Enter");
      for (let wait = 0; wait < 200 && pane.prompts.length === before; wait++) await page.waitForTimeout(50);
      const promptId = pane.prompts[before]?._meta?.acpmux?.promptId as string;
      pane.record("user_message", { text: "Look at the relay", promptId, turnId: `turn-${promptId}` });
      pane.record("turn_started", {});
      // "and you start thinking": a chunk every 30 ms, so passes run through the whole spring back.
      let step = 0;
      if (thinking)
        stream = setInterval(() => pane.record("agent_thought_chunk", thought(`Step ${++step}. `), "in"), 30);
      // fixed-wait: past the page's arrival holds (FLOOR_HOLD_MS 1000 ms).
      await page.waitForTimeout(1200);
      await page.mouse.move(box.x + box.width * 0.6, box.y + 150);
      for (let tries = 0; tries < 200 && (await fromEnd(page)) > 0.5; tries++) await page.mouse.wheel(0, 40);
      expect(await fromEnd(page)).toBeLessThanOrEqual(0.5);
      // The trackpad's last scroll down, at the end: the browser scrolls nothing, the stretch takes it.
      await page.mouse.wheel(0, 40);
      const spring = await springBack(page);
      const falls = spring.tops.slice(1).map((top, at) => spring.tops[at]! - top);
      const fall = Math.max(0, ...falls);
      console.log(
        `end-spring-back thinking=${thinking}: largest fall ${fall.toFixed(1)} px a frame (spring's own ` +
          `${SPRING_STEP}), spring cut by a write ${spring.cut}, ${spring.writes} writes, ` +
          `${spring.fromEnd.toFixed(1)} px from the end after`,
      );
      expect({ cut: spring.cut, snapped: fall > SPRING_STEP + 0.5, atEnd: spring.fromEnd <= 1 }).toEqual({
        cut: false,
        snapped: false,
        atEnd: true,
      });
      await page.close();
    } finally {
      clearInterval(stream);
      await pane.close();
    }
  };

  test("thinking streams: the spring back from past the end plays out, no snap up", () => backToTheEnd(true));
  test("nothing streams: the spring back from past the end plays out, no snap up", () => backToTheEnd(false));
});
