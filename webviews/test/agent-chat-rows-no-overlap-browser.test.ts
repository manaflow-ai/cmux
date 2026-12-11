// cmux-web-test-timeout: 900
// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// No transcript row draws over the row after it once a turn has streamed and the page rests (the
// person, 2026-12-10, with a screenshot: "text on top of other text, no line breaks, text going
// inside other text"). A reply kept the height of its first paragraph after its list arrived, and
// the replies after it were placed inside it.
//
// The page is the pane's dev entry and a stand-in acpmux (support/papercutChat.ts), real Chromium
// and WebKit. Each arm sends a prompt and streams a turn of several replies with no rest between
// its steps, from a place where a send starts a scroll command: at the latest row, scrolled up a
// little (the latest rows stay mounted), and scrolled far up. One arm wheels while the turn streams.
// After the turn the page rests, and every mounted row's box must end at or above the next row's top.
//
// The row size guard's own lines (list/useRowSizeGuard.ts, `chat.row.stale`) are printed: each one is
// a row the guard corrected, so a run with the guard says what a run without it would have drawn.
//
//   CMUX_BROWSER_TESTS=1 bun test test/agent-chat-rows-no-overlap-browser.test.ts
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import { TRANSCRIPT_ROW } from "../src/agent-session/acpmux/transcriptSelectors";
import { papercutPane } from "./support/papercutChat";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("agent-chat-rows-no-overlap-browser.test.ts", async () => {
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
      console.warn(`agent-chat-rows-no-overlap: skipping ${engine[0]}`);
    }
  }
  if (engines.length === 0) {
    describe.skip("rows no overlap", () => test("no engine", () => {}));
    return;
  }

  type Pane = Awaited<ReturnType<typeof papercutPane>>;
  const update = (body: Record<string, unknown>) => ({
    method: "session/update",
    params: { sessionId: "agent-1", update: body },
  });
  const chunk = (text: string) => update({ sessionUpdate: "agent_message_chunk", content: { type: "text", text } });
  const call = (id: string, command: string, status: string) =>
    update({
      sessionUpdate: status === "in_progress" ? "tool_call" : "tool_call_update",
      toolCallId: id,
      title: command,
      kind: "execute",
      status,
      rawInput: { command },
      ...(status === "completed" ? { rawOutput: { exit_code: 0 } } : {}),
    });
  // fixed-wait: the stream's own cadence (deltas some tens of ms apart, as an agent sends them) is the input under test.
  const pause = (ms: number) => Bun.sleep(ms);

  /// The replies of the turn, as in the screenshot: a paragraph and then a list in one reply, then
  /// short status replies, each after a command.
  const REPLIES = [
    "Implemented the approved settings window behind a debug switch in its own worktree and started the " +
      "local build for it.\n\n" +
      "- Added the presentation case and its switch in the settings presentation file.\n" +
      "- Added the window controller, the root view, the sidebar, the row view, the model, the category " +
      "and the host, and wired live host state and actions in the window service.\n" +
      "- Passed the scroll edge check with 0 findings. Waiting for the build to finish.",
    "Build is still running (submodules filled, daemon check passed, exports before the app compiles). I " +
      "will update you when it finishes.",
    "Exports, web bundles and package resolution finished; the compiler runs now. I will report as soon " +
      "as it completes.",
    "Fixed the two visibility errors in the host and the model (a public import and an explicit type in a " +
      "stored property default). Rebuilding now.",
    "The window compiled cleanly; the earlier build hit a base error that was just fixed, so I rebased and " +
      "started a warm rebuild.",
  ];

  const send = async (pane: Pane, page: Page, turn: string) => {
    const text = `Read the spec and match it (${turn})`;
    await page.locator(".acpmux-composer-box [contenteditable=true]").first().click();
    await page.keyboard.type(text);
    const before = pane.prompts.length;
    const asked = pane.sent("session/prompt", pane.methods.filter((method) => method === "session/prompt").length);
    await page.keyboard.press("Enter");
    await asked;
    const promptId = pane.prompts[before]?._meta?.acpmux?.promptId as string;
    pane.record("user_message", { text, promptId, turnId: `t-${turn}` });
    pane.record("turn_started", {});
  };

  /// The whole turn with no rest between its steps. `during` runs beside it (the reader's wheel).
  const streamTurn = async (pane: Pane, turn: string, during?: () => Promise<void>) => {
    const reader = during?.();
    for (const [index, reply] of REPLIES.entries()) {
      for (const text of reply.split(/(?<= )/)) {
        pane.record("agent_message_chunk", chunk(text), "in");
        await pause(12);
      }
      pane.record("tool_call", call(`${turn}-${index}`, `build step ${index + 1}`, "in_progress"), "in");
      await pause(40);
      pane.record("tool_call_update", call(`${turn}-${index}`, `build step ${index + 1}`, "completed"), "in");
      await pause(20);
    }
    pane.record("turn_result", { status: "completed" });
    await reader;
  };

  /// Every finite animation over, then the transcript's offset and height the same over 12 painted frames.
  const settle = (page: Page) =>
    page.evaluate(async () => {
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      const moving = () =>
        document
          .getAnimations()
          .some(
            (animation) =>
              animation.playState === "running" && Number.isFinite(animation.effect?.getComputedTiming().endTime),
          );
      let last = "";
      for (let held = 0, frames = 0; held < 12 && frames < 600; frames += 1) {
        await new Promise((done) => requestAnimationFrame(() => done(undefined)));
        const now = `${scroller.scrollTop}:${scroller.scrollHeight}`;
        held = now === last && !moving() ? held + 1 : 0;
        last = now;
      }
    });

  /// Each mounted row that ends below the next row's top, with the px it draws over it.
  const overlaps = (page: Page) =>
    page.evaluate((rowSelector) => {
      const rows = [...document.querySelectorAll<HTMLElement>(`.acpmux-scroll ${rowSelector}`)]
        .map((row) => ({ row, box: row.getBoundingClientRect() }))
        .filter(({ box }) => box.height > 0)
        .sort((a, b) => Number(a.row.dataset.index) - Number(b.row.dataset.index));
      const found: string[] = [];
      for (let at = 0; at + 1 < rows.length; at += 1) {
        const over = rows[at]!.box.bottom - rows[at + 1]!.box.top;
        if (over > 1)
          found.push(
            `row ${rows[at]!.row.dataset.index} (${(rows[at]!.row.textContent ?? "").slice(0, 28)}) is ${Math.round(over)}px over the next row`,
          );
      }
      return { rows: rows.length, found };
    }, TRANSCRIPT_ROW);

  const wheel = async (page: Page, total: number, step: number, gap = 0) => {
    await page.mouse.move(450, 300);
    for (let moved = 0; moved < Math.abs(total); moved += Math.abs(step)) {
      await page.mouse.wheel(0, Math.sign(total) * Math.abs(step));
      if (gap > 0) await pause(gap);
    }
  };

  type Arm = { name: string; before?: (page: Page) => Promise<void>; during?: (page: Page) => Promise<void> };
  const ARMS: Arm[] = [
    { name: "sent at the latest row" },
    { name: "sent a little above the latest row", before: (page) => wheel(page, -400, 40) },
    { name: "sent far above the latest row", before: (page) => wheel(page, -6000, 120) },
    {
      name: "the reader wheels while the turn streams",
      during: async (page) => {
        for (let round = 0; round < 4; round += 1) {
          await wheel(page, -600, 60, 16);
          await pause(200);
          await wheel(page, 900, 90, 16);
          await pause(200);
        }
      },
    },
  ];

  const browsers = new Map<string, Browser>();
  let pane: Pane | undefined;
  let current: Browser | undefined;
  let serial = 0;
  beforeAll(async () => {
    for (const [name, engine] of engines) browsers.set(name, await engine.launch({ headless: true }));
    const first = browsers.values().next().value!;
    pane = await papercutPane(() => current ?? first, { turns: 14, running: false });
  });
  afterAll(async () => {
    await pane?.close();
    for (const browser of browsers.values()) await browser.close();
  });

  for (const [engine] of engines)
    describe(engine, () => {
      for (const arm of ARMS)
        test(`${arm.name}: no row draws over the next once the turn rests`, async () => {
          current = browsers.get(engine)!;
          const turn = `${engine}-${++serial}`;
          const page = await pane!.open({ width: 900, height: 760 });
          const stale: string[] = [];
          page.on("console", (message) => {
            if (message.text().startsWith("chat.row.stale")) stale.push(message.text());
          });
          try {
            await settle(page);
            if (arm.before) {
              await arm.before(page);
              await settle(page);
            }
            await send(pane!, page, turn);
            await streamTurn(pane!, turn, arm.during ? () => arm.during!(page) : undefined);
            // What the reader sees right after the turn, before any rest, then at rest.
            const early = await overlaps(page);
            await settle(page);
            const rested = await overlaps(page);
            // Back at the latest row, where the turn's rows are (an arm can end scrolled up).
            await wheel(page, 20000, 2000);
            await settle(page);
            const latest = await overlaps(page);
            console.log(
              `rows-overlap ${engine} | ${arm.name} | early ${early.found.length}/${early.rows} rested ${rested.found.length}/${rested.rows} latest ${latest.found.length}/${latest.rows} | guard lines ${stale.length}`,
            );
            for (const line of [...early.found.map((each) => `early: ${each}`), ...stale]) {
              console.log(`rows-overlap ${engine} | ${arm.name} | ${line}`.slice(0, 300));
            }
            expect(rested.found).toEqual([]);
            expect(latest.found).toEqual([]);
          } finally {
            await page.close();
          }
        });
    });
});
