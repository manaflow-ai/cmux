// cmux-web-test-timeout: 600
// l10n-allow-file: test fixture prompts, replies and commands, not shipped UI.
// While an agent works, nothing above the newest content moves down
// (https://github.com/manaflow-ai/cmux/issues/66758: "a running cmux NEXT agent chat keeps shifting up and
// down"; the transcript sat at the bottom with a loading spinner above it, Working for, Thinking, and a
// background command over the composer). The chat as it was: its first page is short and its older history
// is still loading (the spinner), so the page sits at the view's foot; the running turn opened on a long
// prompt drawn collapsed, thinks, starts background shells (the composer hat lists them), thinks on, runs
// commands and answers.
//
// Each step is tracked frame by frame. New content may grow at the bottom, and the view may follow it up;
// no row in view may ever move down while the turn runs (an up-and-down is a move down then up). The count
// of rows moving down must be 0. Every step is also judged by the gallery's box tracker (src/gallery/shift.ts
// with followJudge.ts): no stray move. The control plants a 24 px drop in a step and the same count sees it.
//
//   CMUX_BROWSER_TESTS=1 bun test test/agent-chat-hat-no-jump-browser.test.ts
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import type { BoxShift } from "../src/gallery/shift";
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
  const chunk = (text: string) => update({ sessionUpdate: "agent_message_chunk", content: { type: "text", text } });
  const words = (text: string) => text.split(/(?<= )/);
  /// The turn's prompt, long enough that the transcript draws it collapsed.
  const LONG_PROMPT = Array.from(
    { length: 40 },
    (_, line) => `Line ${line + 1}: drop the New Tab chip and keep the retry loops in the fetch client as they are.`,
  ).join("\n");

  type Pane = Awaited<ReturnType<typeof papercutPane>>;
  type Play = (pane: Pane, page: Page) => Promise<void>;
  // fixed-wait: the stream's own cadence (deltas some tens of ms apart, as an agent sends them) is the input under test.
  const pause = (ms: number) => Bun.sleep(ms);
  const stream =
    (make: (text: string) => Record<string, unknown>, kind: string, text: string): Play =>
    async (pane) => {
      for (const part of words(text)) {
        pane.record(kind, make(part), "in");
        await pause(35);
      }
    };
  const think = (text: string) => stream(thought, "agent_thought_chunk", text);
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
  /// A command that runs and ends in the turn.
  const runCall = async (pane: Pane, id: string, command: string) => {
    pane.record(
      "tool_call",
      update({
        sessionUpdate: "tool_call",
        toolCallId: `call-${id}`,
        title: command,
        kind: "execute",
        status: "in_progress",
        rawInput: { command },
      }),
      "in",
    );
    await pause(300);
    pane.record(
      "tool_call_update",
      update({
        sessionUpdate: "tool_call_update",
        toolCallId: `call-${id}`,
        status: "completed",
        content: [{ type: "content", content: { type: "text", text: "ok" } }],
        rawOutput: { exit_code: 0 },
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

  /// The running turn, step by step.
  const steps = (turn: string): [string, Play][] => [
    [
      "long prompt",
      async (pane) => {
        pane.record("user_message", { text: LONG_PROMPT, turnId: `t-${turn}` });
        pane.record("turn_started", {});
      },
    ],
    ["thinking", think("The chip is drawn in two places, so both need to go, and the gallery stage too. ")],
    ["command", async (pane) => runCall(pane, `${turn}-grep`, "rg -n NewTabChip webviews/src")],
    ["thinking again", think("Two call sites and one gallery stage. I will edit them and build a tagged dev build. ")],
    [
      "background starts",
      async (pane) => {
        startCall(pane, `${turn}-build`, "./scripts/reload.sh --tag 66268-drop-chip");
        await pause(150);
        taskState(pane, `${turn}-build`, "./scripts/reload.sh --tag 66268-drop-chip", "running");
      },
    ],
    ["thinking while it builds", think("While the build runs I will read the omnibar once more. ")],
    ["second command", async (pane) => runCall(pane, `${turn}-read`, "sed -n 1,80p DebugOmnibar.swift")],
    [
      "build ends",
      async (pane) => taskState(pane, `${turn}-build`, "./scripts/reload.sh --tag 66268-drop-chip", "completed"),
    ],
    ["thinking after", think("The build is tagged; the chip is gone from both places. ")],
    ["answer", stream(chunk, "agent_message_chunk", "The New Tab chip is gone from the omnibar and the gallery.")],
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

  /// After each painted frame, every transcript row in view by its id and drawn top; a drop is a row in two
  /// frames in a row whose top went down by more than half a pixel.
  const startDrops = (page: Page) =>
    page.evaluate((rowSelector) => {
      const w = window as unknown as { cmuxRowDrops?: { stop: () => { drops: string[]; moves: number } } };
      let tops = new Map<string, number>();
      const drops: string[] = [];
      let moves = 0;
      let on = true;
      let frame = 0;
      const read = () => {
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
          if (was === undefined || Math.abs(top - was) <= 0.5) continue;
          moves += 1;
          if (top > was) drops.push(`frame ${frame}: ${id} +${Math.round((top - was) * 10) / 10}px`);
        }
        tops = next;
      };
      void (async () => {
        while (on) {
          await window.cmuxPaintFrame();
          read();
        }
      })();
      w.cmuxRowDrops = {
        stop: () => {
          on = false;
          return { drops, moves };
        },
      };
    }, TRANSCRIPT_ROW);
  const stopDrops = (page: Page) =>
    page.evaluate(() =>
      (window as unknown as { cmuxRowDrops: { stop: () => { drops: string[]; moves: number } } }).cmuxRowDrops.stop(),
    );
  /// The planted drop: a rested row in view moves 24 px down after a few frames, nothing else moving.
  const plant = (rowSelector: string) => {
    void (async () => {
      for (let frame = 0; frame < 4; frame += 1) await window.cmuxPaintFrame();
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
    // Thirty finished turns, of which attach sends only the newest records: a short first page with
    // older history to load. Each read is answered 45 s late, so the older page's spinner stays for the turn.
    pane = await papercutPane(() => current ?? first, {
      turns: 30,
      running: false,
      attachPage: 4,
      eventsLatencyMs: 45_000,
      ready: ".acpmux-row",
    });
  });
  afterAll(async () => {
    await pane?.close();
    for (const browser of browsers.values()) await browser.close();
  });

  type Report = { step: string; drops: string[]; moves: number; stray: number; strays: string[]; state: string };
  /// The scroller and the older history's spinner (it stands in the room above the rows), for the log.
  const viewState = (page: Page) =>
    page.evaluate((rowSelector) => {
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      const spinner = document.querySelector<HTMLElement>(
        ".acpmux-spacer > :not(.acpmux-thread):not(.acpmux-stand-ins)",
      );
      const rows = [...document.querySelectorAll<HTMLElement>(rowSelector)];
      const first = rows[0]?.getBoundingClientRect().top ?? Number.NaN;
      return `top ${Math.round(scroller.scrollTop)} height ${scroller.scrollHeight} spinner ${spinner ? Math.round(parseFloat(spinner.style.top)) : "-"} first row ${Math.round(first)} rows ${rows.length}`;
    }, TRANSCRIPT_ROW);
  const run = async (engine: string, seeded: boolean): Promise<Report[]> => {
    current = browsers.get(engine)!;
    const turn = `${engine}-${++serial}`;
    const page = await pane!.open({ width: 900, height: 760 });
    try {
      await installBoxTracker(page);
      await settle(page);
      // The state the issue shows: the page sits at the view's foot while its older history loads.
      const foot = await page.evaluate(() => {
        const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
        return { scrollable: scroller.scrollHeight - scroller.clientHeight, height: scroller.clientHeight };
      });
      const reports: Report[] = [];
      for (const [index, [step, play]] of steps(turn).entries()) {
        await page.evaluate(() => window.cmuxBoxTracker!.start());
        await startDrops(page);
        if (seeded && index === 3) await page.evaluate(plant, TRANSCRIPT_ROW);
        await play(pane!, page);
        await settle(page);
        const { drops, moves } = await stopDrops(page);
        const shift: BoxShift = await page.evaluate(() => window.cmuxBoxTracker!.stop());
        const follow = shift.follow!;
        reports.push({
          step,
          drops,
          moves,
          stray: follow.worst,
          strays: follow.stray.slice(0, 3).map(({ label, dy }) => `${label} ${dy}px`),
          state: await viewState(page),
        });
        if (step === "background starts") expect(await page.locator(".acpmux-running-tray").count()).toBeGreaterThan(0);
      }
      console.log(
        `hat-no-jump ${engine}${seeded ? " (seeded)" : ""}: view ${foot.height}px, scrollable ${foot.scrollable}px`,
      );
      for (const report of reports)
        console.log(
          `hat-no-jump ${engine}${seeded ? " (seeded)" : ""} ${report.step}: ${report.drops.length} drops of ${report.moves} row moves, stray ${report.stray}px [${report.state}] ${report.drops.slice(0, 2).join("; ")} ${report.strays.join("; ")}`.slice(
            0,
            480,
          ),
        );
      expect(await page.locator(".acpmux-scroll").innerText()).toContain("The New Tab chip is gone");
      return reports;
    } finally {
      await page.close();
    }
  };

  for (const [engine] of engines)
    describe(engine, () => {
      test("nothing in view moves down while the turn runs over a page still loading its history", async () => {
        const reports = await run(engine, false);
        const drops = reports.flatMap((report) => report.drops.map((drop) => `${report.step}: ${drop}`));
        expect(drops).toEqual([]);
        const strays = reports
          .filter((report) => report.stray > 1)
          .map((report) => `${report.step}: ${report.strays.join("; ")}`);
        expect(strays).toEqual([]);
      });
      if (engine === engines[0]![0])
        test("control: a planted 24px drop is counted", async () => {
          const reports = await run(engine, true);
          expect(reports.flatMap((report) => report.drops).length).toBeGreaterThan(0);
        });
    });
});
