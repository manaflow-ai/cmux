// cmux-web-test-timeout: 600
// l10n-allow-file: test fixture prompts, replies and thoughts, not shipped UI.
// A turn's completion moves nothing on screen, for every way a turn completes, frame by frame. Leo,
// 2026-12-09: "thinking.. then you stream your text response. and it completes. then your thinking
// disappears. then your response's icons appear. ok. There's layout shift. we need to prevent layout
// shifts on all manner of completions."
//
// turn-end-no-shift.browser.test.ts gates one completion (a reply after tool calls) and reads the view
// only once it has settled: the turn's own fold and the reply's in-row changes (the thought leaving, the
// footer's icons arriving) are allowed to play. This file reads every painted frame from the end's
// commit until the view rests, for the reader following the end (the view at the content's end), and
// counts every move of anything that was on screen before the end and still is: every transcript row,
// the ending reply's body, its thought block and its footer (action icons) row. The fold counts.
//
// It drives the pane's own pipeline, not the follow harness's: thoughts shaped by the chat's detail
// level (thoughts.ts `shapeThoughts`, Normal hides them), the folds that level opens (viewFolds.ts),
// `turnView` with `working` while the turn runs, and VirtualTranscript with `working`, as App.tsx and
// pane/useTurnActions.ts do. The page is served by this file's own Vite plugin, so the file needs no
// harness of its own on disk.
//
// Kinds: a text reply; thinking then a reply (Leo's case); tool calls then a reply; a subagent call
// then a reply; an error end; a cancelled end (a tool call still running); an interrupt while the
// reply streams; an empty response. Each in Normal (the default) and Thinking detail, in Chromium and
// WebKit. Per case it logs `COMPLETION-NO-SHIFT {...}`: the largest |dy| (and what moved), the reply
// body's dy, the content's height change, Chromium's layout-shift sum (CLS) during the end, and whether
// the footer's icons arrived in a later frame than the thought left (the two steps Leo saw). It asserts
// no move beyond the motion contract's slack (motionContract.ts `SLACK_PX`).
//
// Rerun: cmux-ci test --include-untracked webviews/test/completion-no-shift.browser.test.ts -- \
//   'cd webviews && CMUX_BROWSER_TESTS=1 bun test test/completion-no-shift.browser.test.ts'
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import type { Plugin } from "vite";
import { SLACK_PX } from "../src/layout/motionContract";
import { TRANSCRIPT_ROW } from "../src/agent-session/acpmux/transcriptSelectors";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

const PAGE = "/__completion-no-shift.html";
const HARNESS = "/__completion-no-shift.harness.js";

/// The pane's transcript as App.tsx draws it for a chat at a detail level. Plain JS (no JSX), so Vite
/// serves it from memory with no React transform. `window.__completion.show(rows, working, sync)`.
const HARNESS_SOURCE = `
import { createElement as h } from "react";
import { flushSync } from "react-dom";
import { createRoot } from "react-dom/client";
import { VirtualTranscript } from "/src/agent-session/acpmux/App.tsx";
import { turnViewFrom } from "/src/agent-session/acpmux/conversation/turns.ts";
import { viewFolds, NO_FOLD_TOGGLES } from "/src/agent-session/acpmux/conversation/viewFolds.ts";
import { shapeThoughts, withTurnEndKept } from "/src/agent-session/acpmux/conversation/thoughts.ts";
import { TurnEndKeep, withoutTurnEndHidden } from "/src/agent-session/acpmux/conversation/turnEndKeep.ts";
import { foldsToHold, withHeldFolds } from "/src/agent-session/acpmux/conversation/turnEndHold.ts";
const turnEndKeep = new TurnEndKeep();
/// The list fills it with the rows on screen (VirtualTranscript \`onScreenNow\`), as App.tsx passes it.
const onScreenNow = { current: undefined };
let lastShown;
import { showsThoughts, transcriptViewOfDetail } from "/src/agent-session/acpmux/chatDetail.ts";
import { setChatDetail } from "/src/agent-session/acpmux/conversation/chatDetailChoice.ts";
import "/src/pages/shared/desktop.css";
import "/src/ui/popupSurface.css";
import "/src/agent-session/shared/styles.css";
import "/src/agent-session/acpmux/styles.css";
import "katex/dist/katex.min.css";
import "/src/agent-session/acpmux/conversation/conversation.css";
import "/src/agent-session/acpmux/chips/chips.css";
import "/src/agent-session/acpmux/previewCard/previewCard.css";
import "/src/agent-session/acpmux/changes/changes.css";
import "/src/agent-session/acpmux/turnChanges/turnChanges.css";
import "/src/agent-session/acpmux/summary/summary.css";
import "/src/agent-session/acpmux/subagents/subagents.css";
import "/src/agent-session/acpmux/composerControls.css";
import "/src/agent-session/acpmux/composerStates.css";
import "/src/agent-session/acpmux/bottomStack.css";
import "/src/agent-session/acpmux/markdownField.css";

const SESSION = "session-1";
const root = document.getElementById("root");
document.documentElement.style.height = document.body.style.height = "100%";
document.body.style.margin = "0";
Object.assign(root.style, { height: "100%", display: "flex", flexDirection: "column" });
const view = createRoot(root);
const expanded = new Set();
let detail = "normal";
let folds = viewFolds(transcriptViewOfDetail(detail), expanded, NO_FOLD_TOGGLES);
window.__completion = {
  detail(level) {
    detail = level;
    setChatDetail(SESSION, level);
    folds = viewFolds(transcriptViewOfDetail(level), expanded, NO_FOLD_TOGGLES);
  },
  show(rows, working, sync) {
    // As App.tsx shapes them: what the turn end would take off screen stays, and the work rows the
    // live turn never drew stay undrawn (turnEndKeep.ts), read from the rows the list reports on
    // screen (its \`onScreenNow\`), as App.tsx reads them: a list that reports nothing keeps nothing.
    const kept = turnEndKeep.keptFor(SESSION, working, rows, onScreenNow.current?.());
    const shaped = shapeThoughts(
      withTurnEndKept(withoutTurnEndHidden(rows, turnEndKeep.hidden, turnEndKeep.cut, turnEndKeep.late), kept),
      working,
      showsThoughts(detail),
    );
    // The folds the end holds join the pane's, as useTurnActions heldOpen does.
    let shown = turnViewFrom(shaped, withHeldFolds(folds, turnEndKeep.folds), { working });
    // The pass that saw the turn end holds each fold it would close over rows on screen, as
    // pane/useTurnActions.ts does for a reader at the latest row (VirtualTranscript \`onScreenNow\`).
    if (turnEndKeep.takeEnded() && (onScreenNow.current?.()?.length ?? 0) > 0) {
      const screen = onScreenNow.current?.();
      const worked = new Set();
      const held = foldsToHold(shaped, shown.rows, lastShown?.rows, shown.reusedRows, screen, folds, worked);
      if (held.length > 0 || worked.size > 0) {
        const drawn = new Set(shown.rows.map((each) => each.id));
        turnEndKeep.hold([...held, ...worked], screen.filter((id) => !drawn.has(id)));
        shown = turnViewFrom(shaped, withHeldFolds(folds, turnEndKeep.folds), { working });
      }
    }
    lastShown = shown;
    const element = h(VirtualTranscript, {
      rows: shown.rows,
      sessionId: SESSION,
      working,
      expanded: folds,
      onToggleActivity: () => {},
      sends: 0,
      onScreenNow,
      canLoadOlder: false,
      onLoadOlder: () => new Promise(() => {}),
    });
    if (sync) flushSync(() => view.render(element));
    else view.render(element);
  },
};
`;

const harnessPlugin = (): Plugin => ({
  name: "completion-no-shift-harness",
  resolveId: (id) => (id === HARNESS ? HARNESS : undefined),
  load: (id) => (id === HARNESS ? HARNESS_SOURCE : undefined),
  configureServer(server) {
    server.middlewares.use(async (request, response, next) => {
      if (request.url?.split("?")[0] !== PAGE) return next();
      const html = await server.transformIndexHtml(
        PAGE,
        `<!doctype html><html lang="en"><head><meta charset="UTF-8" /><title>completion no shift</title></head>` +
          `<body><div id="root"></div><script type="module" src="${HARNESS}"></script></body></html>`,
      );
      response.setHeader("Content-Type", "text/html");
      response.end(html);
    });
  },
});

await requireBrowserLane("completion-no-shift.browser.test.ts", async () => {
  setDefaultTimeout(120_000);
  const engines: [string, BrowserType][] = [];
  for (const engine of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as [string, BrowserType][]) {
    try {
      await (await engine[1].launch({ headless: true, timeout: 30_000 })).close();
      engines.push(engine);
    } catch {
      console.warn(`completion-no-shift: skipping ${engine[0]} (run \`bunx playwright install ${engine[0]}\`)`);
    }
  }
  if (engines.length === 0) {
    describe.skip("a turn's completion shifts nothing", () => test("no engine", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  const browsers = new Map<string, Browser>();
  beforeAll(async () => {
    vite = await createServer({
      root: webviews,
      configFile: path.join(webviews, "vite.config.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
      plugins: [harnessPlugin()],
    });
    await vite.listen();
    // A cold runner transforms the whole pane (App.tsx alone is past 500 KB): the warm takes minutes.
    await warmViteServer(vite, PAGE, { timeoutMs: 400_000 });
    for (const [name, type] of engines) browsers.set(name, await type.launch({ headless: true }));
    // The first page in each engine loads every module the pane imports: wait for the harness here,
    // under the warm's bound, so no test's own bound pays a cold load (a test past its bound took
    // the browser down with it, failing every test after it).
    for (const [name] of engines) {
      const page = await browsers.get(name)!.newPage();
      await page.goto(`http://127.0.0.1:${(vite.httpServer!.address() as { port: number }).port}${PAGE}`);
      await page.waitForFunction(() => "__completion" in window, undefined, { timeout: 400_000 });
      await page.close();
    }
  }, 900_000);
  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
    await vite?.close();
  });

  type Row = { id: string; kind: string; version: number; at: number; [key: string]: unknown };
  const row = (id: string, kind: string, at: number, extra: Record<string, unknown> = {}): Row => ({
    id,
    kind,
    version: 1,
    at,
    ...extra,
  });
  const tool = (id: string, title: string, command: string, at: number, status = "completed"): Row =>
    row(id, "activity", at, {
      items: [{ kind: "tool", text: title, tool: { id, kind: "execute", title, command, status } }],
    });

  const history = (turns: number): Row[] =>
    Array.from({ length: turns }, (_, index) => {
      const at = index * 100_000;
      return [
        row(`h${index}-user`, "user", at, { text: `Question ${index}: what did the keeper see?` }),
        tool(`h${index}-call`, "bun test", `bun test h${index}`, at + 1_000),
        row(`h${index}-answer`, "assistant", at + 2_000, {
          text:
            `## Step ${index}\n\nThe keeper climbed to the gallery and wiped the salt from the lantern ` +
            "glass, then watched the light sweep the water for a while before going back down.\n\n" +
            "- one\n- two\n- three\n",
        }),
        row(`h${index}-end`, "turnSummary", at + 3_000, { status: "completed", durationMs: 3_000 }),
      ];
    }).flat();

  const TURNS = 8;
  const START = TURNS * 100_000;
  const PROMPT = "p1";
  const REPLY_ID = "a1";
  const REPLY = [
    "The fold now keeps its height while the turn ends, so nothing above it moves.",
    "",
    "- the thought block stays until the footer is ready",
    "- the footer's icons draw in the same frame as the end",
    "",
    "That covers the completion path; the gate is green.",
  ].join("\n");
  const CUT = "The fold now keeps its height while the turn ends, so nothing ab";
  const THOUGHT =
    "Let me think about where the jump comes from. The reply streams below the thought, and when the " +
    "turn completes the thought block goes and the footer row arrives. If those land in different " +
    "frames the reader sees two moves. I should check which rows change height at the end and whether " +
    "the fold closes before or after the footer is drawn.";

  const prompt = row(PROMPT, "user", START, { text: "Now fix the jump at the end of a turn" });
  const typing = row("typing", "typing", START + 100);
  const AGENT_ASK = "Run the tests and tell me what fails";
  const agentPrompt = row(PROMPT, "user", START, {
    text: AGENT_ASK,
    incoming: { kind: "message", message: { name: "cli", text: AGENT_ASK, raw: AGENT_ASK } },
  });
  const reply = (text: string, streaming: boolean) =>
    row(REPLY_ID, "assistant", START + 10_000, { text, streaming, version: streaming ? 1 : 2 });
  const summary = (status: string, extra: Record<string, unknown> = {}) =>
    row("summary-t1", "turnSummary", START + 11_000, { status, durationMs: 11_000, turnId: "t1", ...extra });
  const thought = (streaming: boolean) =>
    row("th1", "activity", START + 500, {
      streaming,
      version: streaming ? 1 : 2,
      toolCount: 0,
      items: [{ kind: "thought", text: THOUGHT, startedAt: START + 500, endedAt: START + 6_000 }],
    });
  const agentCall = (status: string) =>
    row("ag1", "activity", START + 1_000, {
      items: [
        {
          kind: "tool",
          text: "Agent: Find the parser",
          tool: {
            id: "toolu_card",
            title: "Agent: Find the parser",
            kind: "think",
            status,
            inputSummary: JSON.stringify({
              description: "Find the parser",
              prompt: "Find where the parser **drops** results.",
              subagent_type: "Explore",
            }),
            ...(status === "completed" && {
              output: "It drops them in **parse.ts**.\nagentId: a1b2\n<usage>tool_uses: 14\nduration_ms: 72000</usage>",
            }),
          },
        },
      ],
    });
  const c1 = tool("c1", "sed -n", "sed -n '1,20p' turns.ts", START + 1_000);
  /// A thought and a call as the daemon's rows reach the pane (rows/adapter.ts): each its own row in
  /// the turn's fold group (`foldId`), the thought undated.
  const daemonThought = row("th2", "activity", START + 500, {
    foldId: 7,
    items: [{ kind: "thought", text: THOUGHT }],
  });
  const daemonCall = { ...tool("c3", "Read turnEndKeep.ts", "cat turnEndKeep.ts", START + 1_000), foldId: 7 };
  const c2 = tool("c2", "apply patch", "apply_patch", START + 2_000);
  /// The call a Stop cuts, as the daemon's row: running in the live line, then stopped.
  const daemonRun = (status: string) => ({
    ...tool("c4", "Run cargo test -p acpmux", "cargo test -p acpmux", START + 2_000, status),
    foldId: 7,
  });

  /// A Stop mid-call as acpmux sends it to the live app (read off a running DEV build's transcript):
  /// one activity row holds the turn's thought and the call it runs. The live line names the call, so
  /// no row draws it while it runs; the Stop leaves the call in_progress (its record never ends) under
  /// the cancelled turn end.
  const stoppedTurn = (status: string) =>
    row("a51", "activity", START + 500, {
      items: [
        { kind: "thought", text: THOUGHT },
        {
          kind: "tool",
          text: "Run cargo test -p acpmux",
          tool: {
            id: "c5",
            kind: "execute",
            title: "Run cargo test -p acpmux",
            command: "cargo test -p acpmux",
            status,
          },
        },
      ],
    });

  /// The live app's row that holds a turn's thought and its call (read off a running DEV build's
  /// transcript, Thinking): in 1 run of 3 the live turn drew it as the call alone (32 px), and its
  /// thought (all of it, or its words past the quiet rule, thoughts.ts `isQuietThought`) reached the
  /// pane only with the end, which opened it to 84 px over the reply.
  const lateCall = {
    kind: "tool",
    text: "Read turns.ts",
    tool: { id: "c6", kind: "execute", title: "Read turns.ts", command: "cat turns.ts", status: "completed" },
  };
  const lateRow = (version: number, items: unknown[]) => row("a60", "activity", START + 500, { version, items });
  const lateThought = { kind: "thought", text: THOUGHT, startedAt: START + 500, endedAt: START + 900 };

  /// Each completion: the live turn's rows (the turn still working) and the rows of the commit that
  /// ends it (the chat stops working in the same commit, as App's next snapshot does).
  /// The live order, read off a DEV build's acpmux event log (a scripted agent, Thinking): the thought
  /// streams word by word into its own activity row (direct.ts `agent_thought_chunk`), the call joins
  /// that row (`tool_call`), runs and completes, the reply streams under it, then the end. Each step is
  /// a pane pass while the turn works, as the live app draws them; the harness's other kinds draw the
  /// running turn once.
  const thoughtWords = THOUGHT.split(" ");
  const orderThought = (words: number) => ({
    kind: "thought",
    text: thoughtWords.slice(0, words).join(" ") + " ",
    startedAt: START + 500,
    endedAt: START + 500 + words * 85,
  });
  const orderCall = (status: string) => ({
    kind: "tool",
    text: "Read turnEndKeep.ts",
    tool: { id: "c7", kind: "read", title: "Read turnEndKeep.ts", status },
  });
  const orderRow = (version: number, items: unknown[], streaming: boolean) =>
    row("a70", "activity", START + 500, {
      version,
      items,
      streaming,
      toolCount: items.filter((item) => (item as { tool?: unknown }).tool).length,
    });
  const orderDone = orderRow(6, [orderThought(thoughtWords.length), orderCall("completed")], false);
  const orderSteps: Row[][] = [
    [prompt, typing],
    [prompt, orderRow(1, [orderThought(3)], true)],
    [prompt, orderRow(2, [orderThought(12)], true)],
    [prompt, orderRow(3, [orderThought(30)], true)],
    [prompt, orderRow(4, [orderThought(thoughtWords.length)], true)],
    [prompt, orderRow(5, [orderThought(thoughtWords.length), orderCall("in_progress")], true)],
    [prompt, orderDone],
    [prompt, orderDone, reply("The fold now keeps", true)],
  ];

  const KINDS: Record<string, { live: Row[]; end: Row[]; steps?: Row[][] }> = {
    text: {
      live: [prompt, reply(REPLY, true)],
      end: [prompt, reply(REPLY, false), summary("completed")],
    },
    thinking: {
      live: [prompt, thought(true), reply(REPLY, true)],
      end: [prompt, thought(false), reply(REPLY, false), summary("completed")],
    },
    // As the live app runs it: the thought finished, a call ran, then the reply streams. The
    // running turn folds its work under "Working for" and draws no thought row; the end's
    // "Worked for" (opened at Thinking) would draw it over the reply.
    // The live app draws no thought row while it runs (the live line says "Thinking", the call and
    // the reply draw); the end's rows carry the thought, which "Worked for" (open at Thinking) would
    // draw over the reply. The end draws only what the live turn drew until it is off screen.
    "thinking-folded": {
      live: [prompt, daemonCall, reply(REPLY, true)],
      end: [prompt, daemonThought, daemonCall, reply(REPLY, false), summary("completed")],
    },
    // The thought lands with the end: the live turn drew its row as the call alone.
    "thinking-late": {
      live: [prompt, lateRow(1, [lateCall]), reply(REPLY, true)],
      end: [prompt, lateRow(2, [lateThought, lateCall]), reply(REPLY, false), summary("completed")],
    },
    // The thought's words land with the end: while the turn ran it was a quiet thought (short,
    // under a second), which draws no line.
    "thinking-late-text": {
      live: [
        prompt,
        lateRow(1, [{ ...lateThought, text: "Let me think about", endedAt: START + 600 }, lateCall]),
        reply(REPLY, true),
      ],
      end: [prompt, lateRow(2, [lateThought, lateCall]), reply(REPLY, false), summary("completed")],
    },
    // The live order, step by step (`orderSteps`): the thought, then its call in its row, then the reply.
    "thinking-live-order": {
      steps: orderSteps,
      live: [prompt, orderDone, reply(REPLY, true)],
      end: [prompt, orderDone, reply(REPLY, false), summary("completed")],
    },
    tools: {
      live: [prompt, c1, c2, reply(REPLY, true)],
      end: [prompt, c1, c2, reply(REPLY, false), summary("completed")],
    },
    subagent: {
      live: [prompt, agentCall("completed"), reply(REPLY, true)],
      end: [prompt, agentCall("completed"), reply(REPLY, false), summary("completed")],
    },
    error: {
      live: [prompt, c1, reply("Looking at the parser now.", true)],
      end: [
        prompt,
        c1,
        reply("Looking at the parser now.", false),
        summary("failed", { error: "API Error: 529 Overloaded", errorCode: "overloaded" }),
      ],
    },
    cancelled: {
      live: [prompt, typing, c1, tool("c2", "bun test", "bun test", START + 2_000, "in_progress")],
      // As acpmux ends it: the call the Stop cut keeps its in_progress record under the cancelled turn end.
      end: [prompt, c1, tool("c2", "bun test", "bun test", START + 2_000, "in_progress"), summary("cancelled")],
    },
    // As the live app runs a Stop mid-call: the thought, then a call still running in the live line.
    // The end brings the "You stopped" footer, and acpmux leaves the cut call in_progress (its record
    // never gets an end), as the live app draws it.
    "thinking-cancelled": {
      live: [prompt, daemonThought, daemonRun("in_progress")],
      end: [prompt, daemonThought, daemonRun("in_progress"), summary("cancelled")],
    },
    // The live app's Stop mid-call (`stoppedTurn`): the end drew the cut call, which grew the thought's
    // row by a line at Thinking and added a row at Normal (32 and 43 px on a DEV build).
    // Typed by the person: the turn's fold holds only its work.
    "stop-mid-call": {
      live: [prompt, stoppedTurn("in_progress")],
      end: [prompt, stoppedTurn("in_progress"), summary("cancelled")],
    },
    // Sent by another agent (as `cmux agents chat send` does): the turn's "Working for" folds the
    // message itself (turns.ts `foldsPrompt`).
    "stop-mid-call-agent": {
      live: [agentPrompt, stoppedTurn("in_progress")],
      end: [agentPrompt, stoppedTurn("in_progress"), summary("cancelled")],
    },
    // The live app's Stop mid-call as it is drawn: the typing row (the turn's "Thinking" dots) under the
    // prompt the whole turn, gone at the end. direct.ts keeps it under its prompt (typingBelowPrompt.test.ts);
    // above it, the end moved every row over it (64 px live, Normal).
    "stop-mid-call-typing": {
      live: [prompt, typing, stoppedTurn("in_progress")],
      end: [prompt, stoppedTurn("in_progress"), summary("cancelled")],
    },
    interrupt: {
      live: [prompt, c1, reply(CUT, true)],
      end: [prompt, c1, reply(CUT, false), summary("cancelled")],
    },
    empty: {
      live: [prompt, typing, c1, c2],
      end: [prompt, c1, c2, summary("completed")],
    },
  };

  const show = (page: Page, rows: Row[], working: boolean, sync: boolean) =>
    page.evaluate(
      ([shown, live, now]) =>
        (
          window as unknown as { __completion: { show(rows: unknown, working: boolean, sync: boolean): void } }
        ).__completion.show(shown, live, now),
      [rows, working, sync] as const,
    );
  const frames = (page: Page, count = 1) =>
    page.evaluate(async (n) => {
      for (let left = n; left > 0; left -= 1) await window.cmuxPaintFrame();
    }, count);

  /// Three painted frames alike and nothing animating (turn-end-no-shift.browser.test.ts `settle`).
  const settle = (page: Page) =>
    page.evaluate(
      () =>
        new Promise<void>((done, fail) => {
          let last = "";
          let alike = 0;
          const deadline = performance.now() + 15_000;
          window.cmuxAfterPaint(() => {
            const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
            if (!scroller) return;
            const moving =
              scroller
                .getAnimations({ subtree: true })
                .some((each) => each.playState === "running" && each.effect?.getTiming().iterations !== Infinity) ||
              [...scroller.querySelectorAll<HTMLElement>("[style]")].some((each) => each.style.translate !== "");
            const now = `${Math.round(scroller.scrollTop)} ${scroller.scrollHeight}`;
            alike = !moving && now === last ? alike + 1 : 0;
            last = now;
            if (alike >= 3) {
              done();
              return false;
            }
            if (performance.now() > deadline) {
              fail(new Error("the view did not come to rest in 15 s"));
              return false;
            }
          });
        }),
    );

  type Box = { top: number; left: number; height: number };
  type Frame = {
    t: number;
    boxes: Record<string, Box>;
    thoughts: number;
    footers: number;
    scrollTop: number;
    scrollHeight: number;
    fromEnd: number;
  };
  type Recording = { frames: Frame[]; cls: number | null; sources: string[] };

  /// Starts reading every painted frame: the boxes of each on-screen row and of the ending turn's
  /// reply body, thought blocks and footer rows; layout-shift entries where the engine has them.
  /// Resolves once the first frame (the state before the end) is read.
  const record = (page: Page) =>
    page.evaluate(
      ([rowSelector, promptId, replyId]) =>
        new Promise<void>((resolve) => {
          const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
          const rec = { on: true, frames: [] as unknown[], cls: null as number | null, sources: [] as string[] };
          (window as unknown as { __rec: typeof rec }).__rec = rec;
          try {
            const observer = new PerformanceObserver((list) => {
              for (const entry of list.getEntries() as unknown as {
                value: number;
                hadRecentInput: boolean;
                sources?: { node?: Node; previousRect: DOMRectReadOnly; currentRect: DOMRectReadOnly }[];
              }[]) {
                if (entry.hadRecentInput || !rec.on) continue;
                rec.cls = (rec.cls ?? 0) + entry.value;
                for (const source of entry.sources ?? []) {
                  const node = source.node as HTMLElement | undefined;
                  const name = node?.className ? String(node.className).slice(0, 48) : (node?.nodeName ?? "?");
                  rec.sources.push(
                    `${name} y ${Math.round(source.previousRect.y)}->${Math.round(source.currentRect.y)} h ${Math.round(source.previousRect.height)}->${Math.round(source.currentRect.height)}`,
                  );
                }
              }
            });
            observer.observe({ type: "layout-shift", buffered: false });
            rec.cls = 0;
          } catch {
            // WebKit has no layout-shift entries: CLS stays null.
          }
          let first = true;
          window.cmuxAfterPaint(() => {
            if (!rec.on) return false;
            const view = scroller.getBoundingClientRect();
            const boxes: Record<string, { top: number; left: number; height: number }> = {};
            const inView = (box: DOMRect) => box.height > 0 && box.bottom > view.top + 1 && box.top < view.bottom - 1;
            const put = (key: string, node: Element) => {
              const box = node.getBoundingClientRect();
              if (inView(box)) boxes[key] = { top: box.top - view.top, left: box.left - view.left, height: box.height };
            };
            for (const node of scroller.querySelectorAll<HTMLElement>(rowSelector))
              put(`row:${node.dataset.rowId}`, node);
            // The ending turn: everything drawn below its prompt (all of the view, once the prompt is
            // no longer mounted), and not the prompt's own footer.
            const promptRow = scroller.querySelector(`[data-row-id="${promptId}"]`);
            const floor = promptRow ? promptRow.getBoundingClientRect().top : -Infinity;
            const mine = (selector: string) =>
              [...scroller.querySelectorAll<HTMLElement>(selector)].filter((node) => {
                const box = node.getBoundingClientRect();
                const owner = node.closest<HTMLElement>(rowSelector)?.dataset.rowId;
                return box.height > 0 && box.top > floor && owner !== promptId;
              });
            const body = scroller.querySelector(`[data-row-id="${replyId}"] .cv-md`);
            if (body) put("reply-body", body);
            const thoughts = mine(".cv-thought");
            thoughts.forEach((node, index) => put(`thought:${index}`, node));
            const footers = mine(".cv-message-footer-row");
            footers.forEach((node, index) => put(`footer:${index}`, node));
            rec.frames.push({
              t: performance.now(),
              boxes,
              thoughts: thoughts.length,
              footers: footers.length,
              scrollTop: scroller.scrollTop,
              scrollHeight: scroller.scrollHeight,
              fromEnd: scroller.scrollHeight - scroller.clientHeight - scroller.scrollTop,
            });
            if (first) {
              first = false;
              resolve();
            }
          });
        }),
      [TRANSCRIPT_ROW, PROMPT, REPLY_ID] as const,
    );
  const stop = (page: Page) =>
    page.evaluate(() => {
      const rec = (
        window as unknown as { __rec: { on: boolean; frames: unknown[]; cls: number | null; sources: string[] } }
      ).__rec;
      rec.on = false;
      return { frames: rec.frames, cls: rec.cls, sources: rec.sources } as unknown;
    }) as Promise<Recording>;

  const rowHeights = (frame: Recording["frames"][number]) =>
    Object.entries(frame.boxes)
      .filter(([key]) => key.startsWith("row:"))
      .sort((a, b) => a[1].top - b[1].top)
      .slice(-8)
      .map(([key, box]) => `${key.slice(4)}:${Math.round(box.height)}`)
      .join(" ");

  /// What the end moved: per element on screen before it and in a frame of it, the largest |dy|.
  const measure = ({ frames: seen, cls, sources }: Recording) => {
    const [before, ...during] = seen;
    const last = seen.at(-1)!;
    const moved = new Map<string, number>();
    for (const frame of during)
      for (const [key, box] of Object.entries(frame.boxes)) {
        const was = before!.boxes[key];
        if (!was) continue;
        const dy = Math.max(Math.abs(box.top - was.top), Math.abs(box.left - was.left));
        if (dy > (moved.get(key) ?? 0)) moved.set(key, dy);
      }
    const movers = [...moved.entries()]
      .filter(([, by]) => by > SLACK_PX)
      .sort((a, b) => b[1] - a[1])
      .map(([key, by]) => `${key} ${by.toFixed(1)}`);
    const maxDy = Math.max(0, ...moved.values());
    const replyBefore = before!.boxes["reply-body"];
    const replyAfter = last.boxes["reply-body"];
    const thoughtLeft = seen.findIndex((frame) => frame.thoughts < before!.thoughts);
    const footerCame = seen.findIndex((frame) => frame.footers > before!.footers);
    return {
      maxDy: Number(maxDy.toFixed(2)),
      movers: movers.slice(0, 8),
      replyDy: replyBefore && replyAfter ? Number((replyAfter.top - replyBefore.top).toFixed(2)) : null,
      heightDelta: Math.round(last.scrollHeight - before!.scrollHeight),
      fromEndAfter: Math.round(last.fromEnd),
      cls: cls === null ? null : Number(cls.toFixed(4)),
      thoughtLeftFrame: thoughtLeft < 0 ? null : thoughtLeft,
      footerFrame: footerCame < 0 ? null : footerCame,
      twoStep: thoughtLeft > 0 && footerCame > thoughtLeft,
      frames: seen.length,
      shiftSources: sources.slice(0, 6),
      // The rows drawn before the end and after it, with their heights: what came, went or resized.
      rowsBefore: rowHeights(before!),
      rowsAfter: rowHeights(last),
    };
  };

  const open = async (name: string, detail: string) => {
    const { port } = vite!.httpServer!.address() as { port: number };
    const page = await browsers.get(name)!.newPage({ viewport: { width: 900, height: 700 } });
    await installPaintedFrames(page);
    await page.emulateMedia({ reducedMotion: "no-preference" });
    await page.goto(`http://127.0.0.1:${port}${PAGE}`);
    await page.waitForFunction(() => "__completion" in window, undefined, { timeout: 60_000 });
    await page.evaluate(
      (level) => (window as unknown as { __completion: { detail(level: string): void } }).__completion.detail(level),
      detail,
    );
    return page;
  };

  for (const [name] of engines)
    for (const detail of ["normal", "thinking"])
      for (const [kind, { live, end, steps }] of Object.entries(KINDS))
        test(`${name} ${detail}: a ${kind} completion moves nothing on screen, in any frame`, async () => {
          const page = await open(name, detail);
          const past = history(TURNS);
          for (const step of steps ?? []) {
            await show(page, [...past, ...step], true, false);
            await frames(page, 2);
          }
          await show(page, [...past, ...live], true, true);
          await frames(page, 4);
          await settle(page);
          await record(page);
          const before = await stop(page).then((rec) => rec.frames[0]!);
          // The live app's running turn draws no thought row (its work folds under "Working for").
          if (kind === "thinking-folded") expect(before.thoughts, "thought rows the live turn drew").toBe(0);
          expect(before.fromEnd, "the followed view sits at the content's end").toBeLessThanOrEqual(1);
          expect(Object.keys(before.boxes).filter((key) => key.startsWith("row:")).length).toBeGreaterThan(2);

          await record(page);
          await show(page, [...past, ...end], false, false);
          await frames(page, 4);
          await settle(page);
          await frames(page, 2);
          const report = measure(await stop(page));
          console.log(`COMPLETION-NO-SHIFT ${JSON.stringify({ engine: name, detail, kind, ...report })}`);
          // Every end, the error's and the Stop's too, draws its news in the line the live turn held
          // (the failure in the footer line, turn-error-card `line`): nothing on screen moves.
          expect(report.movers, `what the ${kind} completion moved (px)`).toEqual([]);
          expect(report.maxDy).toBeLessThanOrEqual(SLACK_PX);
          await page.close();
        });

  // The error's footer line, each turn-error-card arm, as screenshots for the PR's gallery (CI's
  // artifact folder, FAST_CHECKS_OUT): the end of a failed turn at Thinking.
  const shots = process.env.FAST_CHECKS_OUT;
  for (const [name] of engines)
    for (const arm of ["card", "line", "line-tint", "line-quiet"])
      test.skipIf(!shots)(`${name}: the error end's ${arm} look, a screenshot`, async () => {
        const page = await open(name, "thinking");
        await page.evaluate((chosen) => {
          (globalThis as unknown as { cmuxExperiments: Record<string, string> }).cmuxExperiments = {
            "turn-error-card": chosen,
          };
        }, arm);
        const past = history(TURNS);
        await show(page, [...past, ...KINDS.error!.live], true, true);
        await settle(page);
        await page.screenshot({ path: `${shots}/error-${arm}-${name}-live.png` });
        await show(page, [...past, ...KINDS.error!.end], false, false);
        await settle(page);
        await frames(page, 4);
        await page.screenshot({ path: `${shots}/error-${arm}-${name}.png` });
        await page.close();
      });
});
