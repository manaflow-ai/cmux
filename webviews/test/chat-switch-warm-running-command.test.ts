// l10n-allow-file: test fixture prompts and commands, not shipped UI.
//
// A chat folded ahead (pane/useTurnActions.ts `shapeAhead`) is shaped as it rests, so the live line of
// a turn it still runs was first read on the switch: its running command's words, a shell parse and a
// rule match (~1.3 ms the first time on a page; settled-page bench, chat_switch stream). The shaping
// ahead reads them, so the switch finds them kept (commandActions.ts `runningCommandSaid`).
import { expect, test } from "bun:test";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { runningSaidKept } from "../src/agent-session/acpmux/conversation/commandActions";
import { shapeAhead, turnRowsShownFrom } from "../src/agent-session/acpmux/pane/useTurnActions";

let at = 0;
const row = (id: string, kind: string, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at: (at += 1_000),
  ...extra,
});
const call = (id: string, command: string, status: string): AcpmuxRow =>
  row(id, "activity", {
    items: [{ tool: { id: `${id}-tool`, kind: "execute", title: command, command, status } }],
  } as Partial<AcpmuxRow>);

const ahead = (sessionId: string, rows: AcpmuxRow[]) =>
  shapeAhead(
    { sessionId, rows, family: undefined },
    {
      expanded: new Set(),
      doneLines: new Map(),
      workflowLabsEnabled: false,
      splitSilent: true,
      clockOffset: undefined,
      pastTurns: new Map(),
    },
  );

test("a chat folded ahead mid-command keeps that command's live words for the switch", () => {
  const before = runningSaidKept();
  ahead("running", [
    row("u0", "user", { text: "Check the logs" }),
    call("c0", "tail -n 200 /var/log/warm-ahead-unique.log", "in_progress"),
  ]);
  expect(runningSaidKept()).toBe(before + 1);
});

test("finished commands and earlier turns' commands are not read ahead", () => {
  const before = runningSaidKept();
  ahead("rested", [
    row("u0", "user", { text: "Build it" }),
    call("c0", "make warm-ahead-earlier-turn", "in_progress"),
    row("u1", "user", { text: "Now test" }),
    call("c1", "make warm-ahead-finished", "completed"),
    row("e1", "turnSummary", { status: "completed", durationMs: 4_000 }),
  ]);
  expect(runningSaidKept()).toBe(before);
});

test("a warmed Gemini chat keeps its thoughts in Normal mode when shaped ahead", () => {
  const thought = "Check the helper and tool outputs before editing the call site.";
  const step = row("a0", "activity", {
    items: [
      { kind: "thought", text: thought, startedAt: 1_000, endedAt: 3_000 },
      {
        kind: "tool",
        text: "ls",
        tool: { id: "t0", kind: "execute", title: "ls", command: "ls", status: "completed" },
      },
    ],
  } as Partial<AcpmuxRow>);
  const rows = [
    row("u0", "user", { text: "Check" }),
    step,
    row("r0", "assistant", { text: "Done." }),
    row("e0", "turnSummary", { status: "completed", durationMs: 4_000 }),
  ];
  const geminiTurns = new Map();
  shapeAhead(
    { sessionId: "gem-warm", rows, family: "antigravity", harness: "antigravity", model: "gemini-4-neon" },
    {
      expanded: new Set(["worked-u0"]),
      doneLines: new Map(),
      workflowLabsEnabled: false,
      splitSilent: true,
      clockOffset: undefined,
      pastTurns: geminiTurns,
    },
  );
  const geminiRows = geminiTurns.get("gem-warm")?.turns.rows ?? [];
  expect(
    geminiRows.some((r: AcpmuxRow) => r.items?.some((item) => item.kind === "thought" && item.text === thought)),
  ).toBe(true);

  const claudeTurns = new Map();
  shapeAhead(
    { sessionId: "claude-warm", rows, family: "claude", harness: "claude", model: "claude-opus-5-5" },
    {
      expanded: new Set(["worked-u0"]),
      doneLines: new Map(),
      workflowLabsEnabled: false,
      splitSilent: true,
      clockOffset: undefined,
      pastTurns: claudeTurns,
    },
  );
  const claudeRows = claudeTurns.get("claude-warm")?.turns.rows ?? [];
  expect(claudeRows.some((r: AcpmuxRow) => r.items?.some((item) => item.kind === "thought"))).toBe(false);
});

test("turnRowsShownFrom shapes child subagent thoughts using childThoughts independently of parent chatThoughts", () => {
  const thought = "Inspecting the child subagent files before reporting back.";
  const childRows = [
    row("ca0", "activity", {
      items: [
        { kind: "thought", text: thought, startedAt: 1_000, endedAt: 3_000 },
        {
          kind: "tool",
          text: "ls",
          tool: { id: "ct0", kind: "execute", title: "ls", command: "ls", status: "completed" },
        },
      ],
    } as Partial<AcpmuxRow>),
  ];
  const baseDeps: Parameters<typeof turnRowsShownFrom>[0] = {
    chatPresentation: "transcript",
    chatThoughts: false,
    chatHooks: false,
    childRows,
    sourceRows: [],
    panelAsks: new Set<string>(),
    started: [],
    startedCache: { current: new Map() },
    doneLines: { current: new Map() },
    workflowLabsEnabled: false,
    lastTurns: { current: undefined },
    shownSessionId: "parent-claude",
    heldCalls: { current: { session: undefined, keys: new Set<string>() } },
    callRelease: 0,
    transcriptInView: { current: undefined },
    heldRuns: { current: { session: undefined, keys: new Set<string>() } },
    heldWorked: { current: { session: undefined, keys: new Set<string>() } },
    heldWorkedClosing: { current: false },
    snapshot: { isWorking: false, waitingSteers: [] },
    messageBreaks: [],
    supersededReplyIds: undefined,
    foldsSeen: { current: { session: undefined, folds: undefined } },
    folds: new Set<string>(),
    heldFolds: { current: { session: undefined, keys: new Set<string>() } },
    chatShellRuns: [],
  };
  const geminiChild = turnRowsShownFrom({ ...baseDeps, chatThoughts: false, childThoughts: true });
  expect(geminiChild.some((r) => r.items?.some((item) => item.kind === "thought" && item.text === thought))).toBe(true);

  const claudeChild = turnRowsShownFrom({ ...baseDeps, chatThoughts: true, childThoughts: false });
  expect(claudeChild.some((r) => r.items?.some((item) => item.kind === "thought"))).toBe(false);
});
