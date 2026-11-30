// cmux-web-test-timeout: 900
// l10n-allow-file: test fixture prompts, replies and commands, not shipped UI.
// Leo, 2026-11-29 (ask-f2414f5c8e): "when i scroll to bottom in the condition of my messages dont auto
// scroll me to the bottom and then some messages come in and you start thinking then i scroll to the
// bottom it jolts me up a bit to make sure i am within some pixel amount from the bottom. but that's
// weird. it should just calculate my scrollable allotment initially OR just not jolt and force me up as
// a correction in the frist place"
//
// Scrolled up, the room under the last row keeps the stack's height from when the reader left
// (VirtualTranscript `heldRoom`). A prompt sent from there does not scroll to the end, and its draft
// clears, so the stack is shorter than the room held. Back at the end by the reader's own wheel, that room
// is theirs and the turn's rows fill it (`roomUnderRows` `fresh`). The send had let the reader's mark go
// (`heldRoom.reader.left`), so the pass that followed again cut the room to the stack's and the browser
// clamped the offset up under the reader: the rows in view jumped down.
//
// One chat of 40 finished turns (support/papercutChat.ts) through the pane's dev entry and a stand-in
// acpmux; real Chromium and WebKit with real wheel events; every read is of a painted frame. Off this
// host: cmux-ci test --setup playwright -- 'cd webviews && CMUX_BROWSER_TESTS=1 bun test
// test/agent-pane-return-after-send-no-jolt-browser.test.ts'.
import { afterAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import { papercutPane } from "./support/papercutChat";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { COMPOSER_EDITOR, MAIN_DOCK } from "../src/agent-session/acpmux/composerSelectors";
import { JUMP_LATEST_SHOWN, TRANSCRIPT_ROW } from "../src/agent-session/acpmux/transcriptSelectors";

await requireBrowserLane("agent-pane-return-after-send-no-jolt-browser.test.ts", async () => {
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
      console.warn(`agent-pane-return-after-send-no-jolt: skipping ${engine[0]}`);
    }
  }
  if (engines.length === 0) {
    describe.skip("return after send", () => test("browsers", () => {}));
    return;
  }
  const browsers: Browser[] = [];
  afterAll(async () => {
    for (const browser of browsers) await browser.close();
  });

  const settle = (page: Page) =>
    page.evaluate(
      ({ MAIN_DOCK }) =>
        new Promise<void>((resolve) => {
          let last = "";
          let still = 0;
          let frames = 0;
          window.cmuxAfterPaint(() => {
            frames++;
            const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
            const dock = document.querySelector<HTMLElement>(MAIN_DOCK);
            const now = [scroller.scrollTop, scroller.scrollHeight, dock?.getBoundingClientRect().top].join(",");
            const running = document
              .getAnimations()
              .some(
                (animation) =>
                  animation.playState === "running" && animation.effect?.getComputedTiming().endTime !== Infinity,
              );
            still = now === last && !running ? still + 1 : 0;
            last = now;
            if (still < 12 && frames < 600) return true;
            resolve();
            return false;
          });
        }),
      { MAIN_DOCK },
    );
  type View = { fromEnd: number; tops: [string, number][] };
  const view = (page: Page, frames = 1) =>
    page.evaluate(
      ({ frames, TRANSCRIPT_ROW, MAIN_DOCK }) =>
        new Promise<View>((resolve) => {
          let painted = 0;
          window.cmuxAfterPaint(() => {
            if (++painted < frames) return true;
            const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
            const box = scroller.getBoundingClientRect();
            const dock = document.querySelector<HTMLElement>(MAIN_DOCK)!.getBoundingClientRect();
            const tops: [string, number][] = [];
            for (const row of scroller.querySelectorAll<HTMLElement>(TRANSCRIPT_ROW)) {
              const rect = row.getBoundingClientRect();
              if (rect.bottom > box.top && rect.top < dock.top) tops.push([row.dataset.rowId!, rect.top]);
            }
            resolve({ fromEnd: scroller.scrollHeight - scroller.clientHeight - scroller.scrollTop, tops });
            return false;
          });
        }),
      { frames, TRANSCRIPT_ROW, MAIN_DOCK },
    );
  /// The median screen move of the rows in view in both: positive is down (the view pulled up).
  const movedDown = (before: View, after: View) => {
    const was = new Map(before.tops);
    const moves = after.tops.filter(([id]) => was.has(id)).map(([id, top]) => top - was.get(id)!);
    moves.sort((a, b) => a - b);
    return moves.length ? moves[Math.floor(moves.length / 2)]! : 0;
  };
  /// The largest fall of the scroller's offset over every painted frame until `stop` resolves.
  const watchFalls = async (page: Page) => {
    await page.evaluate(() => {
      const watch = { last: -1, fall: 0, on: true };
      (window as any).__fallWatch = watch;
      window.cmuxAfterPaint(() => {
        const top = document.querySelector<HTMLElement>(".acpmux-scroll")!.scrollTop;
        if (watch.last >= 0) watch.fall = Math.max(watch.fall, watch.last - top);
        watch.last = top;
        return watch.on;
      });
    });
    return () =>
      page.evaluate(() => {
        const watch = (window as any).__fallWatch as { fall: number; on: boolean };
        watch.on = false;
        return watch.fall;
      });
  };
  const STEP = 40;
  const wheel = async (page: Page, deltaY: number) => {
    await page.mouse.move(450, 150);
    await page.mouse.wheel(0, deltaY);
  };

  // Leo's "and you start thinking": the turn's thinking streams in while the reader is up and on the way back.
  const thought = (text: string) => ({
    method: "session/update",
    params: { sessionId: "agent-1", update: { sessionUpdate: "agent_thought_chunk", content: { type: "text", text } } },
  });
  const RETURNS = ["wheel", "button"] as const;
  for (const [engine, type] of engines)
    for (const by of RETURNS) {
      test(`${engine}: a prompt sent while scrolled up, thinking streams; back at the end by the ${by}, nothing jolts up`, async () => {
        const browser = await type.launch({ headless: true });
        browsers.push(browser);
        const pane = await papercutPane(() => browser, { turns: 40, running: false });
        try {
          const page = await pane.open({ width: 900, height: 760 });
          await settle(page);
          // Leo's condition: "my messages dont auto scroll me to the bottom" (`agentPane.scrollToBottomOnSend`
          // off; on by default, composerSettings.ts).
          await page.evaluate(() => window.cmuxAcpmuxComposer?.({ scrollToBottomOnSend: false }));
          await settle(page);
          // A tall draft, so the room held when the reader scrolls up is taller than the stack after the send.
          await page.locator(COMPOSER_EDITOR).first().click();
          for (let line = 0; line < 7; line++) {
            await page.keyboard.type(`A long prompt, line ${line + 1}`);
            await page.keyboard.press("Shift+Enter");
          }
          await page.keyboard.type("and its last line");
          await settle(page);
          for (let moved = 0; moved < 1200; moved += STEP) await wheel(page, -STEP);
          await settle(page);
          expect((await view(page)).fromEnd).toBeGreaterThan(400);

          // Sent from up there: the view stays where the reader is.
          const before = pane.prompts.length;
          await page.locator(COMPOSER_EDITOR).first().focus();
          await page.keyboard.press("Enter");
          // fixed-wait: polls the node-side mock pane for the sent prompt (a condition wait, bounded at 10 s); the page has no event for it.
          for (let wait = 0; wait < 200 && pane.prompts.length === before; wait++) await page.waitForTimeout(50);
          const promptId = pane.prompts[before]?._meta?.acpmux?.promptId as string;
          pane.record("user_message", { text: "A long prompt", promptId, turnId: `turn-${promptId}` });
          pane.record("turn_started", {});
          let thoughts = 0;
          const think = () =>
            pane.record("agent_thought_chunk", thought(`Reading the relay, step ${++thoughts}. `), "in");
          think();
          await settle(page);
          // fixed-wait: past the page's arrival holds (FLOOR_HOLD_MS 1000 ms), so what is kept is what they left.
          await page.waitForTimeout(1200);
          await settle(page);
          expect((await view(page)).fromEnd).toBeGreaterThan(100);

          // Back down to the end, thinking still streaming; every frame from here is watched.
          const falls = await watchFalls(page);
          let atEnd: View | undefined;
          let pastEnd = 0;
          if (by === "button") {
            think();
            await page.locator(JUMP_LATEST_SHOWN).first().click();
            for (let wait = 0; wait < 120 && !atEnd; wait++) {
              if (wait % 4 === 0) think();
              const after = await view(page, 3);
              if (after.fromEnd <= 0.5) atEnd = after;
            }
          } else {
            for (let step = 0; step < 200 && pastEnd < 3; step++) {
              if (step % 3 === 0) think();
              await wheel(page, STEP);
              const after = await view(page, 3);
              if (after.fromEnd <= 0.5) {
                atEnd ??= after;
                pastEnd++;
              }
            }
          }
          think();
          expect(atEnd).toBeDefined();
          await settle(page);
          // fixed-wait: past FLOOR_HOLD_MS, so a room cut late would show.
          await page.waitForTimeout(1200);
          await settle(page);
          const rested = await view(page);
          const fall = await falls();
          const moved = movedDown(atEnd!, rested);
          console.log(
            `return-after-send ${engine} by ${by}: rows moved ${moved.toFixed(1)} px after reaching the end, ` +
              `largest offset fall ${fall.toFixed(1)} px, rests ${rested.fromEnd.toFixed(1)} px from the end`,
          );
          expect({
            moved: Math.abs(moved) <= 1 ? 0 : moved,
            fall: fall <= 1 ? 0 : fall,
            atEnd: rested.fromEnd <= 1,
          }).toEqual({ moved: 0, fall: 0, atEnd: true });
          await page.close();
        } finally {
          await pane.close();
        }
      });
    }
});
