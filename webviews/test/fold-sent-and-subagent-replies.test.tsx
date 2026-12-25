// l10n-allow-file: test fixture prompts, messages and subagent replies, not shipped UI.
// Gemini/Antigravity sent messages and subagent replies tuck cleanly into Worked for:
// - while running under closed Working for, completed send_message calls, subagent replies, and
//   completed SUBAGENT_DONE stay tucked (no stray rows leaking out or forcing Worked for open at turn end)
// - at turn end, TurnEndKeep never pops undrawn send_message calls into a held-open Worked for
// - clicking a TurnEndKeep-held Worked for closes it on first click and clears hidden rows on open
// - expanding Worked for shows both Sent N messages and subagents replying back in chronological order
// - standalone peer incoming messages outside turns remain visible as before
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { MESSAGE_RUN, type AcpmuxActivity, type AcpmuxRow } from "../src/agent-session/acpmux/model";
import { translate } from "../src/agent-session/acpmux/i18n";
import { messageRunSummary } from "../src/agent-session/acpmux/conversation/messageRuns";
import { shapeThoughts, withTurnEndKept } from "../src/agent-session/acpmux/conversation/thoughts";
import { TurnEndKeep, withoutTurnEndHidden } from "../src/agent-session/acpmux/conversation/turnEndKeep";
import { turnHeaderId, turnView, WORKED } from "../src/agent-session/acpmux/conversation/turns";
import type { Folds } from "../src/agent-session/acpmux/conversation/viewFolds";
import { turnRowsShownFrom, type TurnRowsShownDeps } from "../src/agent-session/acpmux/pane/useTurnActions";
import { SubagentFold } from "../src/agent-session/acpmux/subagents/subagentFold";
import { withSubagentLines, type DoneLineCache } from "../src/agent-session/acpmux/subagents/runningTray";
import { SUBAGENT_DONE, SUBAGENT_STARTED } from "../src/agent-session/acpmux/subagents/subagentRows";
import { settleReact } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { IncomingMessageLine } = await importWithDom(
  () => import("../src/agent-session/acpmux/conversation/IncomingMessageCard"),
);
const { SubagentNavContext } = await importWithDom(
  () => import("../src/agent-session/acpmux/subagents/subagentGroupModel"),
);

const beforeExperiments = globalThis.cmuxExperiments;
beforeAll(() => {
  globalThis.cmuxExperiments = { ...beforeExperiments, "live-turn-work": "folded" };
});
afterAll(() => {
  globalThis.cmuxExperiments = beforeExperiments;
});

const CHILD_CID = "child-audit-helper-uuid";
const CALL_ID = "call_invoke_audit";

const row = (id: string, kind: string, at: number, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at,
  ...extra,
});

const sendCall = (id: string, at: number, text: string): AcpmuxRow => {
  const item: AcpmuxActivity = {
    kind: "tool",
    text: "Run send_message",
    tool: {
      id,
      title: "Run send_message",
      kind: "other",
      status: "completed",
      inputSummary: JSON.stringify({ Recipient: CHILD_CID, Message: text }),
    },
  };
  return row(id, "activity", at, { items: [item], toolCount: 1 });
};

/// Builds a realistic Antigravity/Gemini turn with 1 subagent, 3 outgoing send_message calls,
/// 2 subagent replies back, and completion metadata whose poll arrived after turnSummary.
function antigravityTurn() {
  const fold = new SubagentFold();
  const groups = new Map<string, AcpmuxRow>();
  let seq = 0;
  const feed = (at: number, sessionUpdate: string, subagents: Record<string, unknown>[]) => {
    seq += 1;
    const update = { sessionUpdate };
    fold.reduce(
      { seq, at, msg: { method: "session/update", params: { update, _meta: { acpmux: { subagents } } } } },
      update,
    );
    for (const group of fold.takeRows()) groups.set(group.id, group);
  };
  feed(10_000, "subagent_spawned", [
    {
      id: CALL_ID,
      parent: null,
      name: "Storage Host Audit",
      task: "Storage Host Audit",
      agentId: CHILD_CID,
      state: "running",
      background: true,
      harness: "antigravity",
    },
  ]);
  // Subagent replies back round 1, then parent sends follow-up #2 (waking it to running).
  feed(105_000, "subagent_progress", [
    {
      id: CALL_ID,
      state: "running",
      parentMessages: [{ id: `${CALL_ID}:1`, at: 100_000, text: "Found 3 storage engine configs." }],
    },
  ]);
  // Parent wakes child again — round 1 reply must stay preserved.
  feed(180_000, "tool_call_update", [{ id: CALL_ID, state: "running" }]);
  // Poller observes completion at 425_000 (1s AFTER parent summary at 424_000), carrying actual endedAt 390_000.
  feed(425_000, "subagent_state_update", [
    {
      id: CALL_ID,
      state: "completed",
      endedAt: 390_000,
      lastMessage: "Confirmed reference comparison notes.",
      result: "Confirmed reference comparison notes.",
      parentMessages: [
        { id: `${CALL_ID}:1`, at: 100_000, text: "Found 3 storage engine configs." },
        { id: `${CALL_ID}:4`, at: 260_000, text: "Confirmed reference comparison notes." },
      ],
    },
  ]);

  const prompt = row("p1", "user", 0, { text: "Compare our storage host audit with the reference" });
  const sends = [
    sendCall("send-1", 60_000, "Check host audit config"),
    sendCall("send-2", 180_000, "Verify container isolation"),
    sendCall("send-3", 300_000, "Summarize findings"),
  ];
  const answer = row("answer", "assistant", 424_000, {
    text: "The reference architecture is the clearest baseline here.",
    assistantPhase: "final_answer",
  });
  const summary = row("s1", "turnSummary", 424_000, {
    status: "completed",
    durationMs: 424_000,
    toolCount: 3,
  });
  const cache: DoneLineCache = new Map();
  const raw = [prompt, ...groups.values(), ...sends, answer, summary];
  return { prompt, sends, answer, summary, rows: [...withSubagentLines(raw, cache)] };
}

test("Antigravity Sent N messages, subagent replies, and SUBAGENT_DONE fold cleanly inside Worked for", () => {
  const { prompt, rows } = antigravityTurn();
  const workedId = turnHeaderId(prompt.id);

  // 1. Live turn under closed Working for (before final_answer + turnSummary):
  // sent calls, subagent replies, and completed SUBAGENT_DONE stay tucked.
  const liveRows = rows.slice(0, -2);
  const liveClosed = turnView(liveRows, new Set(), { working: true, agentFamily: "gemini", now: 420_000 });
  const workingHeader = liveClosed.find((r) => r.kind === WORKED && r.turnPhase === "running")!;
  expect(workingHeader).toBeDefined();
  expect(workingHeader.foldOpen).toBe(false);
  expect(workingHeader.foldEmpty).toBeUndefined();
  expect(liveClosed.some((r) => r.id === "send-1" || r.id === "send-2" || r.id === "send-3")).toBe(false);
  expect(liveClosed.some((r) => r.kind === MESSAGE_RUN)).toBe(false);
  expect(liveClosed.some((r) => r.kind === SUBAGENT_DONE)).toBe(false);
  expect(liveClosed.some((r) => r.id.startsWith("subagentReply:"))).toBe(false);
  expect(liveClosed.some((r) => r.kind === SUBAGENT_STARTED)).toBe(true);

  // 2. Completed turn with closed Worked for: zero stray Sent N messages / replies / SUBAGENT_DONE outside Worked for.
  const closed = turnView(rows, new Set(), { working: false, agentFamily: "gemini", now: 430_000 });
  const worked = closed.find((r) => r.id === workedId)!;
  expect(worked.foldOpen).toBe(false);
  expect(closed.some((r) => r.kind === MESSAGE_RUN)).toBe(false);
  expect(closed.some((r) => r.id === "send-1" || r.id === "send-2" || r.id === "send-3")).toBe(false);
  expect(closed.some((r) => r.id.startsWith("subagentReply:"))).toBe(false);
  expect(closed.some((r) => r.kind === SUBAGENT_DONE)).toBe(false);
  expect(closed.some((r) => r.kind === SUBAGENT_STARTED && r.startedEndedLine === true)).toBe(true);
  expect(closed.some((r) => r.id === "answer")).toBe(true);

  // 3. Expanded Worked for: shows BOTH Sent 3 messages AND subagent replies back + SUBAGENT_DONE inside the fold!
  const opened = turnView(rows, new Set([workedId]), { working: false, agentFamily: "gemini", now: 430_000 });
  const messageRun = opened.find((r) => r.kind === MESSAGE_RUN)!;
  expect(messageRun).toBeDefined();
  expect(messageRunSummary(translate, messageRun.messageRun!)).toBe("Sent 3 messages, received 2 messages");
  // SUBAGENT_DONE sits INSIDE Worked for (before final answer and turnSummary), not stranded after turnSummary.
  const doneIdx = opened.findIndex((r) => r.kind === SUBAGENT_DONE);
  const answerIdx = opened.findIndex((r) => r.id === "answer");
  const summaryIdx = opened.findIndex((r) => r.id === "s1");
  expect(doneIdx).toBeGreaterThan(opened.findIndex((r) => r.id === workedId));
  expect(doneIdx).toBeLessThan(answerIdx);
  expect(answerIdx).toBeLessThan(summaryIdx);

  // 4. Expanding the MessageRun inside Worked for reveals sent calls and subagent replies in chronological order.
  const expandedAll = turnView(rows, new Set([workedId, messageRun.id]), {
    working: false,
    agentFamily: "gemini",
    now: 430_000,
  });
  const replyRows = expandedAll.filter((r) => r.id.startsWith("subagentReply:"));
  expect(replyRows.map((r) => r.text)).toEqual([
    "Found 3 storage engine configs.",
    "Confirmed reference comparison notes.",
  ]);
  expect(expandedAll.findIndex((r) => r.id === "send-1")).toBeLessThan(
    expandedAll.findIndex((r) => r.id === `subagentReply:${CALL_ID}:1`),
  );
  expect(expandedAll.findIndex((r) => r.id === `subagentReply:${CALL_ID}:1`)).toBeLessThan(
    expandedAll.findIndex((r) => r.id === "send-2"),
  );
  expect(expandedAll.findIndex((r) => r.id === "send-2")).toBeLessThan(
    expandedAll.findIndex((r) => r.id === `subagentReply:${CALL_ID}:4`),
  );
});

/// Drives turnRowsShownFrom like App.tsx (TurnEndKeep + normal folds + transcriptOnScreen).
function makePane() {
  const keep = { current: new TurnEndKeep() };
  const lastTurns: TurnRowsShownDeps["lastTurns"] = { current: undefined };
  const foldsSeen: TurnRowsShownDeps["foldsSeen"] = { current: {} };
  const held = () => ({ current: { session: "s", keys: new Set<string>() } });
  const heldCalls = held();
  const heldRuns = held();
  const heldWorked = held();
  const heldFolds = held();
  let screen: string[] = [];
  // Reuse one Folds object across passes while the reader toggles nothing (useTurnActions treats a new Set as ownChange).
  const defaultFolds: Folds = new Set();
  return {
    keep,
    shown(source: AcpmuxRow[], isWorking: boolean, folds: Folds = defaultFolds): AcpmuxRow[] {
      const ending = keep.current;
      const kept = ending.keptFor("s", isWorking, source, screen.length ? screen : undefined);
      const shapedSource = shapeThoughts(
        withTurnEndKept(withoutTurnEndHidden(source, ending.hidden), kept),
        isWorking,
        false,
      );
      const out = turnRowsShownFrom({
        chatPresentation: "transcript" as TurnRowsShownDeps["chatPresentation"],
        chatThoughts: false,
        chatHooks: false,
        childRows: undefined,
        sourceRows: shapedSource,
        panelAsks: new Set(),
        started: [],
        startedCache: { current: new Map() },
        doneLines: { current: new Map() },
        workflowLabsEnabled: false,
        lastTurns,
        shownSessionId: "s",
        heldCalls,
        callRelease: 0,
        transcriptInView: { current: () => null },
        heldRuns,
        heldWorked,
        heldWorkedClosing: { current: false },
        turnEndKeep: keep,
        transcriptOnScreen: { current: () => screen },
        snapshot: {
          isWorking,
          canLoadNewer: false,
          clockOffsetMs: 0,
          turnStartedAtMs: 0,
          waitingSteers: [],
          summary: { family: "gemini" },
        },
        messageBreaks: [],
        supersededReplyIds: undefined,
        foldsSeen,
        folds,
        heldFolds,
        chatShellRuns: [],
      });
      screen = out.map((r) => r.id);
      return out;
    },
  };
}

test("turn completion never shifts or pops undrawn Sent N messages onto screen, and clicking Worked for releases hold", () => {
  const { prompt, rows } = antigravityTurn();
  const workedId = turnHeaderId(prompt.id);

  // Plain Antigravity/Gemini rows without Codex assistantPhase (live streaming before turnSummary).
  const plainRows = rows.map((r) => (r.id === "answer" ? { ...r, assistantPhase: undefined } : r));

  // Case A: clean completion with no intermediate assistant prose -> Worked for stays CLOSED at turn end!
  const cleanPane = makePane();
  const liveClean = cleanPane.shown(plainRows.slice(0, -1), true);
  expect(liveClean.some((r) => r.kind === MESSAGE_RUN)).toBe(false);
  expect(liveClean.some((r) => r.kind === SUBAGENT_DONE)).toBe(false);
  const endedClean = cleanPane.shown(plainRows, false);
  expect(endedClean.find((r) => r.id === workedId)?.foldOpen).toBe(false);
  expect(endedClean.some((r) => r.kind === MESSAGE_RUN)).toBe(false);
  expect(endedClean.some((r) => r.kind === SUBAGENT_DONE)).toBe(false);

  // Case B: turn had an intermediate assistant message on screen -> Worked for is held open over that message,
  // but undrawn send_message calls and subagent replies MUST NOT pop in and cause a layout shift!
  const midReply = row("mid", "assistant", 150_000, { text: "Checking one more detail with the audit helper." });
  const withMid = [...plainRows.slice(0, 4), midReply, ...plainRows.slice(4)];
  const midPane = makePane();
  const liveMid = midPane.shown(withMid.slice(0, -1), true);
  expect(liveMid.some((r) => r.id === "mid")).toBe(true);
  expect(liveMid.some((r) => r.id === "send-1" || r.kind === MESSAGE_RUN)).toBe(false);

  const endedMid = midPane.shown(withMid, false);
  expect(endedMid.some((r) => r.id === "mid")).toBe(true);
  // Zero unexpected pop-in of undrawn Sent 3 messages / subagent replies / SUBAGENT_DONE!
  expect(endedMid.some((r) => r.kind === MESSAGE_RUN)).toBe(false);
  expect(endedMid.some((r) => r.id === "send-1" || r.id === "send-2" || r.id === "send-3")).toBe(false);
  expect(endedMid.some((r) => r.id.startsWith("subagentReply:"))).toBe(false);
  expect(endedMid.some((r) => r.kind === SUBAGENT_DONE)).toBe(false);

  // First click on the held-open Worked for closes it immediately.
  expect(midPane.keep.current.releaseFold(workedId)).toBe("closed");
  const afterClose = midPane.shown(withMid, false, new Set());
  expect(afterClose.find((r) => r.id === workedId)?.foldOpen).toBe(false);

  // Manually clicking Worked for to expand it shows all tucked Sent 3 messages + subagent replies + SUBAGENT_DONE!
  const afterOpen = midPane.shown(withMid, false, new Set([workedId]));
  expect(afterOpen.find((r) => r.id === workedId)?.foldOpen).toBe(true);
  expect(afterOpen.some((r) => r.kind === MESSAGE_RUN)).toBe(true);
  expect(afterOpen.some((r) => r.kind === SUBAGENT_DONE)).toBe(true);
});

test("standalone peer incoming message outside a turn stays visible", () => {
  const peerMsg = row("peer-1", "user", 10_000, {
    text: "Deployment finished on staging.",
    untyped: true,
    incoming: {
      kind: "message",
      message: { name: "release-lane", sessionId: "release-lane", text: "Deployment finished on staging.", raw: "" },
    },
  });
  const reply = row("a-peer", "assistant", 12_000, { text: "Thanks, noted." });
  const sum = row("s-peer", "turnSummary", 13_000, { status: "completed", durationMs: 3_000, toolCount: 0 });
  const view = turnView([peerMsg, reply, sum], new Set(), { working: false, agentFamily: "gemini", now: 20_000 });
  expect(view.some((r) => r.id === "peer-1")).toBe(true);
  expect(view.some((r) => r.id === "a-peer")).toBe(true);
});

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

afterEach(async () => {
  act(() => root?.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

test("IncomingMessageLine for a subagent reply opens the subagent view on chip click without calling session onOpen", () => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>");
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "MouseEvent",
    "IS_REACT_ACT_ENVIRONMENT",
  ])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    MouseEvent: dom.window.MouseEvent,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  const openedSessions: string[] = [];
  const openedSubagents: string[] = [];
  const host = dom.window.document.getElementById("root")!;
  act(() => {
    root = createRoot(host);
    root.render(
      <SubagentNavContext.Provider value={(id) => void openedSubagents.push(id ?? "")}>
        <IncomingMessageLine
          id="subagentReply:call:1"
          message={{
            name: "Storage Host Audit",
            sessionId: CALL_ID,
            harness: "antigravity",
            text: "Found 3 storage engine configs.",
            raw: "Found 3 storage engine configs.",
            lineOrigin: "subagent",
          }}
          onOpen={(id) => void openedSessions.push(id)}
        />
      </SubagentNavContext.Provider>,
    );
  });
  const chip = host.querySelector<HTMLButtonElement>("button.cv-received__from--open");
  expect(chip).not.toBeNull();
  expect(chip!.textContent).toBe("Storage Host Audit");
  act(() => {
    chip!.dispatchEvent(new dom!.window.MouseEvent("click", { bubbles: true }));
  });
  expect(openedSubagents).toEqual([CALL_ID]);
  expect(openedSessions).toEqual([]);
});
