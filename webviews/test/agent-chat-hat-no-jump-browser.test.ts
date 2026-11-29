// cmux-web-test-timeout: 600
// l10n-allow-file: test fixture prompts, replies and commands, not shipped UI.
// While an agent works, the transcript holds still as its background commands come and go
// (https://github.com/manaflow-ai/cmux/issues/66758: "a running cmux NEXT agent chat keeps shifting up
// and down"). The chat: a long first prompt drawn collapsed, a few finished turns, then a running turn
// that thinks, starts two background shells and thinks on. The composer hat (the running tray over the
// composer, subagents/SubagentTray.tsx) shows each running command; it came with the first and went
// with the last, and the room under the last row followed it both ways, so every row in view dropped a
// hat line when a command ended and rose again when the next one ran.
//
// Each step is tracked frame by frame. The hat steps (a command ends, the next one runs, it ends) change
// no row, so no row in view may move at all: the count of row moves is 0. Every step, the ones whose
// rows grow too, is judged by the gallery's box tracker (src/gallery/shift.ts with followJudge.ts): no
// stray move. The control plants a 24 px move in a hat step and the same count must see it.
//
//   CMUX_BROWSER_TESTS=1 bun test test/agent-chat-hat-no-jump-browser.test.ts
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import type { BoxShift } from "../src/gallery/shift";
import { COMPOSER_EDITOR } from "../src/agent-session/acpmux/composerSelectors";
import { TRANSCRIPT_ROW } from "../src/agent-session/acpmux/transcriptSelectors";
import { installBoxTracker } from "./support/boxTrackerPage";
import { papercutPane } from "./support/papercutChat";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("agent-chat-hat-no-jump-browser.test.ts", async () => {
  setDefaultTimeout(300_000);
  const engines: [string, BrowserType][] = [];
  for (const engine of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as [string, BrowserType][]) {
    try {
      await (await engine[1].launch({ headless: true })).close();
      engines.push(engine);
    } catch {
      console.warn(`agent-chat-hat-no-jump: skipping ${engine[0]}`);
    }
  }
  if (engines.length === 0) {
    describe.skip("hat no jump", () => test("no engine", () => {}));
    return;
  }

  const update = (body: Record<string, unknown>) => ({
    method: "session/update",
    params: { sessionId: "agent-1", update: body },
  });
  const thought = (text: string) => update({ sessionUpdate: "agent_thought_chunk", content: { type: "text", text } });
  const words = (text: string) => text.split(/(?<= )/);
  /// The first prompt, long enough that the transcript draws it collapsed.
  const LONG_PROMPT = Array.from(
    { length: 40 },
    (_, line) => `Line ${line + 1}: the retry loops in the fetch client, the socket and the upload queue.`,
  ).join("\n");

  type Pane = Awaited<ReturnType<typeof papercutPane>>;
  type Play = (pane: Pane, page: Page) => Promise<void>;
  // fixed-wait: the stream's own cadence (deltas some tens of ms apart, as an agent sends them) is the input under test.
  const pause = (ms: number) => Bun.sleep(ms);
  const think =
    (text: string): Play =>
    async (pane) => {
      for (const part of words(text)) {
        pane.record("agent_thought_chunk", thought(part), "in");
        await pause(35);
      }
    };
  const task = (id: string, command: string) => ({
    taskId: `bg-${id}`,
    toolCallId: `call-${id}`,
    command,
    description: command,
    origin: "bash",
  });
  /// A background shell's call and its result (rows in the transcript); its task row is separate.
  const startCall = (pane: Pane, id: string, command: string) => {
    pane.record(
      "tool_call",
      update({
        sessionUpdate: "tool_call",
        toolCallId: `call-${id}`,
        title: command,
        kind: "execute",
        status: "in_progress",
        rawInput: { command, description: command, run_in_background: true },
      }),
      "in",
    );
    pane.record(
      "tool_call_update",
      update({
        sessionUpdate: "tool_call_update",
        toolCallId: `call-${id}`,
        status: "completed",
        content: [
          { type: "content", content: { type: "text", text: `Command running in background with ID: bg-${id}` } },
        ],
      }),
      "in",
    );
  };
  const taskState = (pane: Pane, id: string, command: string, state: string) =>
    pane.record(
      "background_task_update",
      update({ sessionUpdate: "background_task_update", ...task(id, command), state }),
      "in",
    );

  /// The steps; `hat`: the step only changes the hat, so no row may move.
  const steps = (turn: string): { step: string; hat: boolean; play: Play }[] => [
    {
      step: "send",
      hat: false,
      play: async (pane, page) => {
        const text = `Build the tagged dev build and run the checks (${turn})`;
        await page.locator(COMPOSER_EDITOR).first().click();
        await page.keyboard.type(text);
        const before = pane.prompts.length;
        const asked = pane.sent("session/prompt", pane.methods.filter((method) => method === "session/prompt").length);
        await page.keyboard.press("Enter");
        await asked;
        const promptId = pane.prompts[before]?._meta?.acpmux?.promptId as string;
        pane.record("user_message", { text, promptId, turnId: `t-${turn}` });
        pane.record("turn_started", {});
      },
    },
    {
      step: "thinking",
      hat: false,
      play: think("The build and the checks are independent, so both can run in the background. "),
    },
    {
      step: "commands start",
      hat: false,
      play: async (pane) => {
        startCall(pane, `${turn}-build`, "./scripts/reload.sh --tag dev");
        startCall(pane, `${turn}-checks`, "bun run check");
        await pause(150);
        taskState(pane, `${turn}-build`, "./scripts/reload.sh --tag dev", "running");
      },
    },
    { step: "thinking on", hat: false, play: think("While the build runs I will read the retry loops once more. ") },
    {
      step: "build ends",
      hat: true,
      play: async (pane) => taskState(pane, `${turn}-build`, "./scripts/reload.sh --tag dev", "completed"),
    },
    {
      step: "checks run",
      hat: true,
      play: async (pane) => taskState(pane, `${turn}-checks`, "bun run check", "running"),
    },
    {
      step: "checks end",
      hat: true,
      play: async (pane) => taskState(pane, `${turn}-checks`, "bun run check", "completed"),
    },
    { step: "thinking after", hat: false, play: think("Both finished; the build is tagged and the checks pass. ") },
  ];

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
        await window.cmuxPaintFrame();
        const now = `${scroller.scrollTop}:${scroller.scrollHeight}`;
        held = now === last && !moving() ? held + 1 : 0;
        last = now;
      }
    });

  /// After each painted frame, every transcript row in view by its id and drawn top; a move is a row in two
  /// frames in a row whose top changed by more than half a pixel.
  const startRowMoves = (page: Page) =>
    page.evaluate((rowSelector) => {
      const w = window as unknown as { cmuxRowMoves?: { stop: () => string[] } };
      let tops = new Map<string, number>();
      const moves: string[] = [];
      let on = true;
      let frame = 0;
      const read = () => {
        if (!on) return;
        frame += 1;
        const view = document.querySelector<HTMLElement>(".acpmux-scroll")?.getBoundingClientRect();
        const next = new Map<string, number>();
        for (const row of document.querySelectorAll<HTMLElement>(rowSelector)) {
          const box = row.getBoundingClientRect();
          if (box.height <= 0 || !view || box.bottom <= view.top || box.top >= view.bottom) continue;
          next.set(row.dataset.rowId!, box.top);
        }
        for (const [id, top] of next) {
          const was = tops.get(id);
          if (was !== undefined && Math.abs(top - was) > 0.5)
            moves.push(`frame ${frame}: ${id} ${Math.round((top - was) * 10) / 10}px`);
        }
        tops = next;
      };
      void (async () => {
        while (on) {
          await window.cmuxPaintFrame();
          read();
        }
      })();
      w.cmuxRowMoves = {
        stop: () => {
          on = false;
          return moves;
        },
      };
    }, TRANSCRIPT_ROW);
  const stopRowMoves = (page: Page) =>
    page.evaluate(() => (window as unknown as { cmuxRowMoves: { stop: () => string[] } }).cmuxRowMoves.stop());
  /// The planted move: a rested row in view moves 24 px after a few frames, nothing else moving.
  const plant = (rowSelector: string) => {
    void (async () => {
      const paint = () => new Promise<void>((done) => requestAnimationFrame(() => done()));
      for (let frame = 0; frame < 4; frame += 1) await paint();
      const rows = [...document.querySelectorAll<HTMLElement>(rowSelector)].filter(
        (row) => row.getBoundingClientRect().height > 0,
      );
      const row = rows.at(-2) ?? rows.at(-1);
      if (row) row.style.translate = "0 24px";
    })();
  };

  const browsers = new Map<string, Browser>();
  let pane: Pane | undefined;
  let current: Browser | undefined;
  let serial = 0;
  beforeAll(async () => {
    for (const [name, engine] of engines) browsers.set(name, await engine.launch({ headless: true }));
    const first = browsers.values().next().value!;
    pane = await papercutPane(() => current ?? first, {
      turns: 3,
      running: false,
      lead: [
        ["mux", "user_message", { text: LONG_PROMPT }],
        ["mux", "turn_started", {}],
        [
          "in",
          "agent_message_chunk",
          update({ sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Answer 0: read them all." } }),
        ],
        ["mux", "turn_result", { status: "completed" }],
      ],
    });
  });
  afterAll(async () => {
    await pane?.close();
    for (const browser of browsers.values()) await browser.close();
  });

  type Report = { step: string; hat: boolean; moves: string[]; stray: number; strays: string[] };
  const run = async (engine: string, seeded: boolean): Promise<Report[]> => {
    current = browsers.get(engine)!;
    const turn = `${engine}-${++serial}`;
    const page = await pane!.open({ width: 900, height: 760 });
    try {
      await installBoxTracker(page);
      await settle(page);
      const reports: Report[] = [];
      let planted = false;
      for (const { step, hat, play } of steps(turn)) {
        await page.evaluate(() => window.cmuxBoxTracker!.start());
        await startRowMoves(page);
        if (seeded && hat && !planted) {
          planted = true;
          await page.evaluate(plant, TRANSCRIPT_ROW);
        }
        await play(pane!, page);
        await settle(page);
        const moves = await stopRowMoves(page);
        const shift: BoxShift = await page.evaluate(() => window.cmuxBoxTracker!.stop());
        const follow = shift.follow!;
        reports.push({
          step,
          hat,
          moves,
          stray: follow.worst,
          strays: follow.stray.slice(0, 3).map(({ label, dy }) => `${label} ${dy}px`),
        });
        // The hat is drawn while a command runs: a fixture whose commands never reach it would pass.
        if (step === "commands start" || step === "checks run")
          expect(await page.locator(".acpmux-running-tray").count()).toBeGreaterThan(0);
      }
      for (const report of reports)
        console.log(
          `hat-no-jump ${engine}${seeded ? " (seeded)" : ""} ${report.step}: ${report.moves.length} row moves, stray ${report.stray}px ${report.moves.slice(0, 2).join("; ")} ${report.strays.join("; ")}`.slice(
            0,
            400,
          ),
        );
      // The turn drew what it plays: the two commands' rows and its live Thinking line.
      const text = await page.locator(".acpmux-scroll").innerText();
      expect(text).toContain("bun run check");
      expect(text).toMatch(/Thinking/);
      return reports;
    } finally {
      await page.close();
    }
  };

  for (const [engine] of engines)
    describe(engine, () => {
      test("a background command coming and going moves no row while the turn runs", async () => {
        const reports = await run(engine, false);
        const hatMoves = reports
          .filter((report) => report.hat)
          .flatMap((report) => report.moves.map((move) => `${report.step}: ${move}`));
        expect(hatMoves).toEqual([]);
        const strays = reports
          .filter((report) => report.stray > 1)
          .map((report) => `${report.step}: ${report.strays.join("; ")}`);
        expect(strays).toEqual([]);
      });
      if (engine === engines[0]![0])
        test("control: a planted 24px move in a hat step is counted", async () => {
          const reports = await run(engine, true);
          expect(reports.filter((report) => report.hat).flatMap((report) => report.moves).length).toBeGreaterThan(0);
        });
    });
});
