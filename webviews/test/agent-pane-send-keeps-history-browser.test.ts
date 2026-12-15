// cmux-web-test-timeout: 420
// l10n-allow-file: test fixture prompts, not shipped UI.
// Rows already drawn above a send stay drawn (https://github.com/manaflow-ai/cmux/issues/73317: "i pasted
// a chat and then i lost some of my chat trajectory above that and then it loaded later afterwards").
//
// A long chat with a turn running, through the pane's dev entry and a stand-in acpmux
// (support/papercutChat.ts), real Chromium. The reader is at the latest row; a screenshot and a long
// prompt are pasted (the composer grows tall), then sent while the turn runs. Every painted frame from the
// paste on reads how much of the transcript's view no drawn row covers: the view above the newest rows must
// never go bare.
//
//   CMUX_BROWSER_TESTS=1 bun test test/agent-pane-send-keeps-history-browser.test.ts
// SEND_HISTORY_TRACE=1 prints each frame with a bare band.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { chromium, type Browser, type Page } from "playwright";
import { papercutPane, type PapercutStep } from "./support/papercutChat";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { COMPOSER_EDITOR, MAIN_DOCK } from "../src/agent-session/acpmux/composerSelectors";

type Frame = { t: number; bare: number; bareTop: number; rows: number; scrollTop: number; fromEnd: number };

await requireBrowserLane("agent-pane-send-keeps-history-browser.test.ts", async () => {
  setDefaultTimeout(400_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    describe.skip("send keeps history", () => test("chromium", () => {}));
    return;
  }
  const TRACE = process.env.SEND_HISTORY_TRACE === "1";
  /// Commands the running turn ran, four records each.
  const STEPS = 350;
  let browser: Browser | undefined;
  let pane: Awaited<ReturnType<typeof papercutPane>> | undefined;
  beforeAll(async () => {
    browser = await chromium.launch({ headless: true });
    // The running turn has run long: past HELD_RECORDS (direct/heldRecords.ts) of commands, each streaming
    // its output, as a 20-minute turn's are. Its steps fill the view, every older turn above them.
    const extra: PapercutStep[] = [];
    for (let n = 0; n < STEPS; n++) {
      const id = `s${n}`;
      const step = (body: Record<string, unknown>) =>
        extra.push([
          "in",
          body.sessionUpdate as string,
          { method: "session/update", params: { sessionId: "agent-1", update: body } },
        ]);
      step({
        sessionUpdate: "tool_call",
        toolCallId: id,
        title: `bun test step ${n}`,
        kind: "execute",
        status: "in_progress",
        rawInput: { command: `bun test step ${n}` },
      });
      for (let line = 0; line < 2; line++)
        step({
          sessionUpdate: "tool_call_update",
          toolCallId: id,
          _meta: { terminal_output: { data: `ok ${n}.${line}\n` } },
        });
      step({
        sessionUpdate: "tool_call_update",
        toolCallId: id,
        status: "completed",
        content: [{ type: "content", content: { type: "text", text: `ok ${n}` } }],
      });
    }
    pane = await papercutPane(() => browser!, {
      turns: 60,
      running: true,
      extra,
      attachPage: 600,
      eventsLatencyMs: 300,
      ready: "[data-row-id]",
      readyNewest: true,
      session: { steering: true, queuePaused: false, queued: 0, queue: [] },
    });
  });
  afterAll(async () => {
    await pane?.close();
    await browser?.close();
  });

  /// Pastes a PNG of `width` by `height` into the prompt.
  const pasteImage = (page: Page, width: number, height: number) =>
    page.evaluate(
      async ({ COMPOSER_EDITOR, width, height }) => {
        const canvas = document.createElement("canvas");
        canvas.width = width;
        canvas.height = height;
        const context = canvas.getContext("2d")!;
        context.fillStyle = "#3a7bd5";
        context.fillRect(0, 0, width, height);
        const blob = await new Promise<Blob>((resolve) => canvas.toBlob((png) => resolve(png!), "image/png"));
        const data = new DataTransfer();
        data.items.add(new File([blob], "Screenshot.png", { type: "image/png" }));
        document
          .querySelector(COMPOSER_EDITOR)!
          .dispatchEvent(new ClipboardEvent("paste", { clipboardData: data, bubbles: true, cancelable: true }));
      },
      { COMPOSER_EDITOR, width, height },
    );

  /// Records, in every painted frame, the tallest band of the view (scroller top to the dock's top) that no
  /// drawn row (a mounted row with content, not a stand-in) covers.
  const record = (page: Page) =>
    page.evaluate((MAIN_DOCK) => {
      const w = window as any;
      w.__frames = [] as Frame[];
      w.__recording = true;
      window.cmuxAfterPaint(() => {
        if (!w.__recording) return false;
        const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
        const box = scroller.getBoundingClientRect();
        const dock = document.querySelector<HTMLElement>(MAIN_DOCK)?.getBoundingClientRect();
        const top = box.top;
        const bottom = Math.min(box.bottom, dock?.top ?? box.bottom);
        const spans = [...document.querySelectorAll<HTMLElement>(".acpmux-thread .acpmux-row")]
          .filter((row) => row.childElementCount > 0)
          .map((row) => row.getBoundingClientRect())
          .filter((rect) => rect.height > 0 && rect.bottom > top && rect.top < bottom)
          .map((rect) => [Math.max(top, rect.top), Math.min(bottom, rect.bottom)] as const)
          .sort((a, b) => a[0] - b[0]);
        let bare = 0;
        let bareTop = 0;
        let at = top;
        for (const [from, to] of spans) {
          if (from - at > bare) {
            bare = from - at;
            bareTop = at - top;
          }
          at = Math.max(at, to);
        }
        // Below the last drawn row is the chat's end (the room over the stack), not a hole.
        w.__frames.push({
          t: performance.now(),
          bare: Math.round(bare),
          bareTop: Math.round(bareTop),
          rows: spans.length,
          scrollTop: Math.round(scroller.scrollTop),
          fromEnd: Math.round(scroller.scrollHeight - scroller.scrollTop - scroller.clientHeight),
        });
      });
    }, MAIN_DOCK);
  const stop = (page: Page) =>
    page.evaluate(() => {
      const w = window as any;
      w.__recording = false;
      return w.__frames as Frame[];
    });

  /// Gaps between rows (and a turn's heading over its rows) are under this (33 px at most here); a band taller is
  /// history gone from the view: 80 to 152 px at the view's top over the long turn's fold before the fix.
  const BARE_PX = 48;

  /// A live record of the running turn, as acpmux streams one.
  const live = (body: Record<string, unknown>) =>
    pane!.record(
      String(body.sessionUpdate),
      { method: "session/update", params: { sessionId: "agent-1", update: body } },
      "in",
    );
  let liveStep = 0;
  /// One more command of the running turn (four records).
  const liveCommand = () => {
    const id = `live${liveStep++}`;
    live({
      sessionUpdate: "tool_call",
      toolCallId: id,
      title: `bun test ${id}`,
      kind: "execute",
      status: "in_progress",
      rawInput: { command: `bun test ${id}` },
    });
    live({ sessionUpdate: "tool_call_update", toolCallId: id, _meta: { terminal_output: { data: `ok ${id}\n` } } });
    live({
      sessionUpdate: "tool_call_update",
      toolCallId: id,
      status: "completed",
      content: [{ type: "content", content: { type: "text", text: `ok ${id}` } }],
    });
  };

  /// Prints every frame with its phase when tracing, or when one went bare.
  const report = (frames: Frame[], marks: [string, number][]) => {
    const bad = frames.filter((frame) => frame.bare > BARE_PX);
    if (TRACE || bad.length)
      for (const frame of frames) {
        const mark = [...marks].reverse().find(([, at]) => frame.t >= at) ?? marks[0]!;
        console.log(
          `  ${mark[0]} +${Math.round(frame.t - mark[1])}ms bare ${frame.bare}px at ${frame.bareTop} rows ${frame.rows} top ${frame.scrollTop} fromEnd ${frame.fromEnd}`,
        );
      }
    return bad.map((frame) => frame.bare);
  };

  test("a pasted screenshot and long prompt sent while a long turn runs leaves every row above drawn", async () => {
    const page = await pane!.open({ width: 1000, height: 900 });
    const prompt = page.locator(COMPOSER_EDITOR);
    // The open's older pages have come back: history fills screens above the view.
    await page.waitForFunction(
      () => (document.querySelector<HTMLElement>(".acpmux-scroll")?.scrollTop ?? 0) > 5_000,
      undefined,
      {
        timeout: 60_000,
      },
    );
    await record(page);
    const marks: [string, number][] = [["open", await page.evaluate(() => performance.now())]];
    const now = () => page.evaluate(() => performance.now());
    // The turn goes on streaming: the client holds past HELD_RECORDS and lets its oldest go.
    for (let n = 0; n < 20; n++) liveCommand();
    // fixed-wait: the streamed commands draw.
    await page.waitForTimeout(800);
    marks.push(["paste", await now()]);
    await prompt.click();
    await pasteImage(page, 1432, 198);
    await page.locator(".acpmux-attachment-image").first().waitFor();
    await page.keyboard.type(
      "we didn't handle all of the cases of the different densities. we should follow all of the density rules as well. let's get these fixes, update the pr and launch the dev build. see the picture as an example of what we have in the omnibar and then the compact omnibar",
    );
    // fixed-wait: the composer's growth settles before the send.
    await page.waitForTimeout(400);
    marks.push(["send", await now()]);
    await page.keyboard.press("Enter");
    // fixed-wait: the send's motion and the queue's card play in this window.
    await page.waitForTimeout(1_500);
    marks.push(["more", await now()]);
    for (let n = 0; n < 5; n++) liveCommand();
    live({
      sessionUpdate: "agent_message_chunk",
      content: { type: "text", text: "Pushing, then sending the build again:" },
    });
    // fixed-wait: the reply and the commands under it draw.
    await page.waitForTimeout(1_500);
    marks.push(["end", await now()]);
    pane!.record("turn_result", { status: "completed" });
    // fixed-wait: the turn's fold and the queued prompt's start play in this window.
    await page.waitForTimeout(2_500);
    const frames = await stop(page);
    await page.close();
    expect(frames.length).toBeGreaterThan(10);
    expect(report(frames, marks)).toEqual([]);
  });
});
