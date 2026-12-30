// l10n-allow-file: test fixture text, not shipped UI.
// Regression tests for sending messages or completing turns in Antigravity/Gemini sessions:
// 1. Sending a steer while following at the bottom keeps `Worked for` closed and reveals zero
//    previously-hidden subagent replies, subagent finishes, thoughts, or tool calls (and never
//    teleports `subagentStarted` below earlier replies).
// 2. Sending a steer while genuinely scrolled up onto an earlier short reply holds `Worked for`
//    open for the visible reply without popping previously-hidden `subagentReply`, `subagentDone`,
//    `backgroundTask`, `MESSAGE_RUN`, or `BACKGROUND_RUN` rows into view.
// 3. Ending a turn while following at the bottom hides `withSubagentLines`-synthesized
//    `subagentReply` and `subagentDone` rows under `TurnEndKeep` (mirroring real `App.tsx` ->
//    `useTurnActions.ts` ordering where `keptFor` runs before `withSubagentLines`).
import { afterAll, beforeAll, expect, test } from "bun:test";
import { BACKGROUND_RUN } from "../src/agent-session/acpmux/conversation/backgroundRuns";
import { shapeThoughts, withTurnEndKept } from "../src/agent-session/acpmux/conversation/thoughts";
import { TurnEndKeep, withoutTurnEndHidden } from "../src/agent-session/acpmux/conversation/turnEndKeep";
import { turnHeaderId } from "../src/agent-session/acpmux/conversation/turns";
import type { Folds } from "../src/agent-session/acpmux/conversation/viewFolds";
import { MESSAGE_RUN, type AcpmuxRow } from "../src/agent-session/acpmux/model";
import { turnRowsShownFrom, type TurnRowsShownDeps } from "../src/agent-session/acpmux/pane/useTurnActions";
import { SubagentFold } from "../src/agent-session/acpmux/subagents/subagentFold";
import { SUBAGENT_DONE, SUBAGENT_STARTED } from "../src/agent-session/acpmux/subagents/subagentRows";

const armsBefore = globalThis.cmuxExperiments;
beforeAll(() => {
  globalThis.cmuxExperiments = { ...armsBefore, "live-turn-work": "folded" };
});
afterAll(() => {
  if (armsBefore === undefined) delete globalThis.cmuxExperiments;
  else globalThis.cmuxExperiments = armsBefore;
});

const row = (id: string, kind: string, at: number, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at,
  ...extra,
});

const sendCall = (id: string, at: number, text: string): AcpmuxRow =>
  row(id, "activity", at, {
    items: [
      {
        kind: "tool",
        text: "Run send_message",
        tool: {
          id,
          kind: "other",
          title: "Run send_message",
          status: "completed",
          inputSummary: JSON.stringify({ Recipient: "child-1", Message: text }),
        },
      },
    ],
    toolCount: 1,
  });

function buildSubagentGroup(opts: { completedWithReply: boolean; totalCount: number }) {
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
  const spawned = Array.from({ length: opts.totalCount }, (_, index) => ({
    id: `call-${index + 1}`,
    parent: null,
    name: index === 0 ? "Wave 27A Webviews Optimizer" : `Wave 29${String.fromCharCode(65 + index)} Worker`,
    task: index === 0 ? "Wave 27A Webviews Optimizer" : `Wave 29${String.fromCharCode(65 + index)} Worker`,
    agentId: `child-${index + 1}`,
    state: "running",
    background: true,
    harness: "antigravity",
  }));
  feed(5_000, "subagent_spawned", spawned);
  if (opts.completedWithReply) {
    feed(25_000, "subagent_progress", [
      {
        id: "call-1",
        state: "running",
        parentMessages: [{ id: "call-1:1", at: 25_000, text: "Wave 27A complete - PR opened and verified." }],
      },
    ]);
    feed(26_000, "subagent_state_update", [
      {
        id: "call-1",
        state: "completed",
        endedAt: 26_000,
        lastMessage: "Wave 27A complete - PR opened and verified.",
        result: "Wave 27A complete - PR opened and verified.",
        parentMessages: [{ id: "call-1:1", at: 25_000, text: "Wave 27A complete - PR opened and verified." }],
      },
    ]);
  }
  return [...groups.values()];
}

function makeAntigravityPane(chatThoughts = true) {
  const keep = { current: new TurnEndKeep() };
  const lastTurns: TurnRowsShownDeps["lastTurns"] = { current: undefined };
  const foldsSeen: TurnRowsShownDeps["foldsSeen"] = { current: {} };
  const heldCalls = { current: { session: "s", keys: new Set<string>() } };
  const heldRuns = { current: { session: "s", keys: new Set<string>() } };
  const heldWorked = { current: { session: "s", keys: new Set<string>() } };
  const heldFolds = { current: { session: "s", keys: new Set<string>() } };
  const startedCache: TurnRowsShownDeps["startedCache"] = { current: new Map() };
  const doneLines: TurnRowsShownDeps["doneLines"] = { current: new Map() };
  const defaultFolds: Folds = new Set();
  let view: string[] | null = null;
  let screen: string[] | null = null;
  let callRelease = 0;

  return {
    keep,
    heldWorked,
    heldRuns,
    scrollUp(ids: string[]) {
      view = ids;
      screen = ids;
    },
    followBottom() {
      view = null;
      callRelease += 1;
    },
    shown(rawSource: AcpmuxRow[], isWorking: boolean, folds: Folds = defaultFolds): AcpmuxRow[] {
      const ending = keep.current;
      // Exact App.tsx pipeline: TurnEndKeep.keptFor + withoutTurnEndHidden run BEFORE withSubagentLines.
      const kept = ending.keptFor("s", isWorking, rawSource, screen);
      const shapedSource = shapeThoughts(
        withTurnEndKept(withoutTurnEndHidden(rawSource, ending.hidden), kept),
        isWorking,
        chatThoughts,
      );
      const out = turnRowsShownFrom({
        chatPresentation: "transcript" as TurnRowsShownDeps["chatPresentation"],
        chatThoughts,
        chatHooks: false,
        childRows: undefined,
        sourceRows: shapedSource,
        panelAsks: new Set(),
        started: [],
        startedCache,
        doneLines,
        workflowLabsEnabled: false,
        lastTurns,
        shownSessionId: "s",
        heldCalls,
        callRelease,
        transcriptInView: { current: () => view },
        heldRuns,
        heldWorked,
        heldWorkedClosing: { current: false },
        turnEndKeep: keep,
        transcriptOnScreen: { current: () => screen },
        snapshot: {
          isWorking,
          canLoadNewer: false,
          clockOffsetMs: 0,
          turnStartedAtMs: 1_000,
          waitingSteers: [],
          summary: { family: "antigravity" },
        },
        messageBreaks: [],
        supersededReplyIds: undefined,
        foldsSeen,
        folds,
        heldFolds,
        chatShellRuns: [],
      });
      if (!view) screen = out.map((each) => each.id);
      return out;
    },
  };
}

const isSubagentReply = (r: AcpmuxRow) =>
  r.kind === "user" && r.incoming?.kind === "message" && r.incoming.message.lineOrigin === "subagent";

const LONG_UPDATE_1 =
  "**Wave 27A** opened PR #90161 with the hot-path webview optimizations across all target benches. Verification passed with zero regressions across unit tests, typecheck, and bundle gates, and CI is currently green on all required checks.";
const LONG_UPDATE_2 =
  "**Wave 26B** opened PR #90164 covering the runtime layout guard and scroll-settle stability fixes. All targeted test suites passed locally and the PR is labeled ready for review pending final CI completion.";

test("sending a steer while following at bottom in Antigravity reveals zero phantom tool/subagent rows", () => {
  const groups = buildSubagentGroup({ completedWithReply: true, totalCount: 6 });
  const prompt = row("u1", "user", 1_000, { text: "Continue all wave lanes." });
  const a0 = row("a0", "activity", 10_000, {
    items: [{ kind: "tool", text: "", tool: { id: "t0", kind: "execute", title: "git status", status: "completed" } }],
  });
  // Short (< 320 char) intermediate update that `shapeTurn` folds into `worked-u1` under `answer`.
  const shortReply = row("r0", "assistant", 20_000, { text: "Wave 27B opened PR #90089 and CI is running." });
  const r1 = row("r1", "assistant", 30_000, { text: LONG_UPDATE_1 });
  // Thought + backgrounded in-progress command before the latest update.
  const a2 = row("a2", "activity", 35_000, {
    items: [
      { kind: "thought", text: "Initial assumption was that optimization gains would saturate early." },
      {
        kind: "tool",
        text: "",
        tool: { id: "t-wait", kind: "execute", title: "cmux-gh wait pr 90164", status: "in_progress" },
      },
    ],
  });
  const r2 = row("r2", "assistant", 40_000, { text: LONG_UPDATE_2 });
  const beforeSend = [prompt, ...groups, a0, shortReply, r1, a2, r2];

  const pane = makeAntigravityPane(true);
  const live = pane.shown(beforeSend, true);
  const workedId = turnHeaderId("u1");
  expect(live.find((r) => r.id === workedId)?.foldOpen).toBe(false);
  expect(live.some(isSubagentReply)).toBe(false);
  expect(live.some((r) => r.kind === SUBAGENT_DONE)).toBe(false);
  expect(live.some((r) => r.id === "a0" || r.id === "a2")).toBe(false);
  const startedIdxBefore = live.findIndex((r) => r.kind === SUBAGENT_STARTED);
  expect(startedIdxBefore).toBeGreaterThan(-1);
  expect(startedIdxBefore).toBeLessThan(live.findIndex((r) => r.id === "r1"));

  // User sends a steer while following at the bottom (`inViewNow` returns `null`).
  const steer = row("u2", "user", 50_000, {
    text: "hm clicking around tabs...",
    continues: true,
    steer: "landed",
  });
  const afterSend = pane.shown([...beforeSend, steer], true);

  // `Worked for` stays closed; zero phantom subagent/tool/thought rows appear.
  expect(afterSend.find((r) => r.id === workedId)?.foldOpen).toBe(false);
  expect(afterSend.some(isSubagentReply)).toBe(false);
  expect(afterSend.some((r) => r.kind === SUBAGENT_DONE)).toBe(false);
  expect(afterSend.some((r) => r.kind === MESSAGE_RUN || r.kind === BACKGROUND_RUN)).toBe(false);
  expect(afterSend.some((r) => r.id === "a0" || r.id === "a2")).toBe(false);
  // `6 subagents started working` stays beside the closed fold, never teleported between r1 and r2.
  const startedIdxAfter = afterSend.findIndex((r) => r.kind === SUBAGENT_STARTED);
  expect(startedIdxAfter).toBe(afterSend.findIndex((r) => r.id === workedId) + 1);
  expect(startedIdxAfter).toBeLessThan(afterSend.findIndex((r) => r.id === "r2"));
});

test("sending a steer while scrolled up onto a short reply holds out returning subagent replies, done lines, and background tasks", () => {
  const groups = buildSubagentGroup({ completedWithReply: true, totalCount: 6 });
  const prompt = row("u1", "user", 1_000, { text: "Continue all wave lanes." });
  const shortReply = row("r0", "assistant", 20_000, { text: "Wave 27B opened PR #90089 and CI is running." });
  const send1 = sendCall("send-1", 24_000, "Report PR status");
  const bgDone = row("bg-1", "backgroundTask", 27_000, {
    backgroundTask: { toolCallId: "bg-1", command: "bun test", state: "completed", startedAt: 10_000, endedAt: 27_000 },
  });
  const r1 = row("r1", "assistant", 30_000, { text: LONG_UPDATE_1 });
  const a1 = row("a1", "activity", 35_000, {
    items: [{ kind: "tool", text: "", tool: { id: "t1", kind: "execute", title: "git diff", status: "completed" } }],
  });
  const r2 = row("r2", "assistant", 40_000, { text: LONG_UPDATE_2 });
  const beforeSend = [prompt, ...groups, shortReply, send1, bgDone, r1, a1, r2];

  const pane = makeAntigravityPane(true);
  const live = pane.shown(beforeSend, true);
  expect(live.some((r) => r.id === "r0")).toBe(true);
  expect(live.some(isSubagentReply)).toBe(false);
  expect(live.some((r) => r.kind === SUBAGENT_DONE)).toBe(false);
  expect(live.some((r) => r.id === "bg-1" || r.id === "send-1" || r.id === "a1")).toBe(false);

  // Reader genuinely scrolled up onto [r0, r1, r2] before steering.
  pane.scrollUp(["r0", "r1", "r2"]);
  const steer = row("u2", "user", 50_000, {
    text: "hm clicking around tabs...",
    continues: true,
    steer: "landed",
  });
  const afterSend = pane.shown([...beforeSend, steer], true);

  // Visible replies stay in place without popping previously-hidden work rows in between them.
  expect(afterSend.some((r) => r.id === "r0")).toBe(true);
  expect(afterSend.some((r) => r.id === "r1")).toBe(true);
  expect(afterSend.some((r) => r.id === "r2")).toBe(true);
  expect(afterSend.some(isSubagentReply)).toBe(false);
  expect(afterSend.some((r) => r.kind === SUBAGENT_DONE)).toBe(false);
  expect(afterSend.some((r) => r.id === "bg-1" || r.id === "send-1" || r.id === "a1")).toBe(false);
  expect(afterSend.some((r) => r.kind === MESSAGE_RUN || r.kind === BACKGROUND_RUN)).toBe(false);

  // Returning to the bottom releases heldWorked and heldRuns cleanly.
  pane.followBottom();
  const atBottom = pane.shown([...beforeSend, steer], true);
  expect(pane.heldWorked.current.keys.size).toBe(0);
  expect(pane.heldRuns.current.keys.size).toBe(0);
  expect(atBottom.find((r) => r.id === turnHeaderId("u1"))?.foldOpen).toBe(false);
});

test("turn end at bottom hides withSubagentLines-synthesized subagentReply and subagentDone under TurnEndKeep", () => {
  const groups = buildSubagentGroup({ completedWithReply: true, totalCount: 2 });
  const prompt = row("u1", "user", 1_000, { text: "Check subagent progress." });
  const shortReply = row("r0", "assistant", 20_000, { text: "Waiting on Wave 27A to finish checks." });
  const answer = row("final", "assistant", 40_000, { text: LONG_UPDATE_1 });
  const summary = row("s1", "turnSummary", 41_000, { status: "completed", durationMs: 40_000, toolCount: 1 });
  const liveSource = [prompt, ...groups, shortReply, answer];
  const endedSource = [...liveSource, summary];

  const pane = makeAntigravityPane(true);
  const live = pane.shown(liveSource, true);
  expect(live.some((r) => r.id === "r0")).toBe(true);
  expect(live.some(isSubagentReply)).toBe(false);
  expect(live.some((r) => r.kind === SUBAGENT_DONE)).toBe(false);

  // Turn ends while following at bottom: r0 stays visible via TurnEndKeep, and synthesized
  // subagentReply / SUBAGENT_DONE rows must NOT pop onto screen.
  const ended = pane.shown(endedSource, false);
  const workedId = turnHeaderId("u1");
  expect(ended.some((r) => r.id === "r0")).toBe(true);
  expect(ended.some(isSubagentReply)).toBe(false);
  expect(ended.some((r) => r.kind === SUBAGENT_DONE)).toBe(false);
  expect(ended.some((r) => r.kind === MESSAGE_RUN || r.kind === BACKGROUND_RUN)).toBe(false);

  // Clicking Worked for releases TurnEndKeep; expanding Worked for manually shows tucked subagent work.
  expect(pane.keep.current.releaseFold(workedId)).toBe("closed");
  const afterClose = pane.shown(endedSource, false, new Set());
  expect(afterClose.find((r) => r.id === workedId)?.foldOpen).toBe(false);

  const afterManualOpen = pane.shown(endedSource, false, new Set([workedId]));
  expect(afterManualOpen.find((r) => r.id === workedId)?.foldOpen).toBe(true);
  expect(afterManualOpen.some((r) => isSubagentReply(r) || r.kind === MESSAGE_RUN)).toBe(true);
  expect(afterManualOpen.some((r) => r.kind === SUBAGENT_DONE || r.kind === BACKGROUND_RUN)).toBe(true);
});
