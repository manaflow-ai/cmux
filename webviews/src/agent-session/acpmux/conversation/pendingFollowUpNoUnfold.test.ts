// l10n-allow-file: test fixture text, not shipped UI.
import { expect, test } from "bun:test";
import type { AcpmuxRow } from "../model";
import { LIVE_THINKING, WORKED, turnView } from "./turns";
import { endsTurn } from "./turnEndFold";

function row(id: string, kind: string, at: number, extra: Partial<AcpmuxRow> = {}): AcpmuxRow {
  return { id, kind, version: 1, at, ...extra };
}

function completedTurnWithTools(): AcpmuxRow[] {
  return [
    row("u1", "user", 1_000, { text: "Check the logs" }),
    row("a1", "activity", 2_000, {
      items: [
        {
          kind: "tool",
          text: "",
          tool: { id: "t1", title: "Read file", kind: "read", status: "completed" },
          startedAt: 2_000,
          endedAt: 4_000,
        },
        {
          kind: "tool",
          text: "",
          tool: { id: "t2", title: "Run tests", kind: "execute", status: "completed" },
          startedAt: 4_000,
          endedAt: 12_000,
        },
      ],
    }),
    row("r1", "assistant", 14_000, { text: "All green." }),
    row("s1", "turnSummary", 15_000, { status: "completed", durationMs: 14_000 }),
  ];
}

test("sending a pending follow-up prompt does not unfold the previous completed turn or corrupt its fold clock", () => {
  const base = completedTurnWithTools();
  const idleCodex = turnView(base, new Set(), { working: false, agentFamily: "codex" });
  const idleWorked = idleCodex.find((entry) => entry.kind === WORKED);
  expect(idleWorked).toBeDefined();
  expect(idleWorked!.foldOpen).toBeFalsy();
  // Tool calls stay folded inside Worked for while idle.
  expect(idleCodex.some((entry) => entry.id === "a1")).toBe(false);

  // Optimistic follow-up prompt lands with pending: true and working flips true with a new turnStartedAtMs
  // BEFORE acpmux echoes user_message and clears pending.
  const sentAt = 60_000;
  const withPending = [
    ...base,
    row("local-p2", "user", sentAt, {
      text: "Now optimize it",
      pending: true,
      delivery: { state: "sending", promptId: "p2", sessionId: "s1", sentAt },
    }),
  ];
  const workingWithPending = turnView(withPending, new Set(), {
    working: true,
    turnStartedAtMs: sentAt,
    agentFamily: "codex",
  });

  // Previous completed turn stays folded with the exact same Worked for row and duration (never unfolded).
  const workedDuringSend = workingWithPending.find((entry) => entry.id === idleWorked!.id);
  expect(workedDuringSend).toBeDefined();
  expect(workedDuringSend!.foldOpen).toBeFalsy();
  expect(workedDuringSend!.durationMs).toBe(idleWorked!.durationMs);
  expect(workingWithPending.some((entry) => entry.id === "a1")).toBe(false);
  // Pending follow-up prompt and its live Thinking line still render at the tail.
  expect(workingWithPending.some((entry) => entry.id === "local-p2")).toBe(true);
  expect(workingWithPending.at(-1)?.id).toBe(LIVE_THINKING);
  expect(workingWithPending.at(-1)?.verbKey).toBe("local-p2");
});

test("short completed turn that folded by duration does not flip flat when new turnStartedAtMs arrives with pending follow-up", () => {
  // Single tool call (1 work row < FOLD_MIN_ROWS), folded strictly because duration >= FOLD_MIN_MS.
  // No summary.durationMs so foldsTurn relies on turnClock(user, body, turnStartedAtMs, summary).
  const base: AcpmuxRow[] = [
    row("u1", "user", 1_000, { text: "Quick check" }),
    row("a1", "activity", 2_000, {
      items: [
        {
          kind: "tool",
          text: "",
          tool: { id: "t1", title: "Read file", kind: "read", status: "completed" },
          startedAt: 2_000,
          endedAt: 12_000,
        },
      ],
    }),
    row("r1", "assistant", 13_000, { text: "Checked." }),
    row("s1", "turnSummary", 14_000, { status: "completed" }),
  ];
  const idle = turnView(base, new Set(), { working: false, agentFamily: "codex" });
  expect(idle.some((entry) => entry.kind === WORKED)).toBe(true);
  expect(idle.some((entry) => entry.id === "a1")).toBe(false);

  const sentAt = 50_000;
  const withPending = [
    ...base,
    row("local-p2", "user", sentAt, {
      text: "Follow-up",
      pending: true,
      delivery: { state: "sending", promptId: "p2", sessionId: "s1", sentAt },
    }),
  ];
  const duringSend = turnView(withPending, new Set(), {
    working: true,
    turnStartedAtMs: sentAt,
    agentFamily: "codex",
  });
  expect(duringSend.some((entry) => entry.kind === WORKED && entry.id === `${WORKED}-u1`)).toBe(true);
  expect(duringSend.some((entry) => entry.id === "a1")).toBe(false);
});

test("pending follow-up on completed Gemini turn does not unfold prior turn or turn it live", () => {
  const base: AcpmuxRow[] = [
    row("u1", "user", 1_000, { text: "Explain it" }),
    row("a1", "activity", 2_000, {
      items: [
        {
          kind: "tool",
          text: "",
          tool: { id: "t1", title: "Read file", kind: "read", status: "completed" },
          startedAt: 2_000,
          endedAt: 3_000,
        },
      ],
    }),
    row("r1", "assistant", 4_000, { text: "Here is why." }),
    row("s1", "turnSummary", 5_000, { status: "completed", durationMs: 4_000 }),
  ];
  const idle = turnView(base, new Set(), { working: false, agentFamily: "gemini" });
  const sentAt = 10_000;
  const withPending = [
    ...base,
    row("local-p2", "user", sentAt, {
      text: "Thanks, next step",
      pending: true,
      delivery: { state: "sending", promptId: "p2", sessionId: "s1", sentAt },
    }),
  ];
  const duringSend = turnView(withPending, new Set(), {
    working: true,
    turnStartedAtMs: sentAt,
    agentFamily: "gemini",
  });
  // Live thinking line belongs to local-p2 (not u1), u1 keeps its settled folded header
  // (never turning into a running Working header or unfolding a1).
  const idleWorked = idle.find((entry) => entry.id === `${WORKED}-u1`);
  const sendWorked = duringSend.find((entry) => entry.id === `${WORKED}-u1`);
  expect(sendWorked?.turnPhase).toBeUndefined();
  expect(sendWorked?.foldOpen).toBe(idleWorked?.foldOpen);
  expect(duringSend.some((entry) => entry.id === "a1")).toBe(idle.some((entry) => entry.id === "a1"));
  expect(duringSend.at(-1)?.id).toBe(LIVE_THINKING);
  expect(duringSend.at(-1)?.verbKey).toBe("local-p2");
  expect(duringSend.filter((entry) => entry.id === "r1").length).toBe(idle.filter((entry) => entry.id === "r1").length);
});

test("brand-new chat first pending prompt, in-flight steer, and running compaction remain live", () => {
  // 1. Brand-new chat first pending prompt stays live.
  const firstPrompt = [
    row("local-p1", "user", 1_000, {
      text: "Hello",
      pending: true,
      delivery: { state: "sending", promptId: "p1", sessionId: "s1", sentAt: 1_000 },
    }),
  ];
  const firstView = turnView(firstPrompt, new Set(), { working: true, turnStartedAtMs: 1_000 });
  expect(firstView.at(-1)?.id).toBe(LIVE_THINKING);
  expect(firstView.at(-1)?.verbKey).toBe("local-p1");

  // 2. Running turn with an in-flight steer (delivery.queued: true) stays live.
  const steeredTurn: AcpmuxRow[] = [
    row("u1", "user", 1_000, { text: "Start work" }),
    row("a1", "activity", 2_000, {
      items: [{ kind: "tool", text: "", tool: { id: "t1", title: "Running", kind: "execute", status: "running" } }],
    }),
    row("local-s1", "user", 3_000, {
      text: "Actually skip foo",
      pending: true,
      delivery: { state: "sending", promptId: "s1", sessionId: "s1", sentAt: 3_000, queued: true },
    }),
  ];
  const steeredView = turnView(steeredTurn, new Set(), { working: true, turnStartedAtMs: 1_000 });
  expect(steeredView.some((entry) => entry.id === LIVE_THINKING)).toBe(true);
  expect(steeredView.some((entry) => entry.id === "local-s1")).toBe(true);

  // 3. Running in-turn compaction with a follow-up waiting on compaction keeps compacting liveState.
  const compactingTurn: AcpmuxRow[] = [
    row("u1", "user", 1_000, { text: "Run task" }),
    row("c1", "compaction", 2_000, { compaction: { state: "running" } }),
    row("local-p2", "user", 3_000, {
      text: "After compaction",
      pending: true,
      delivery: { state: "sending", promptId: "p2", sessionId: "s1", sentAt: 3_000 },
    }),
  ];
  const compactView = turnView(compactingTurn, new Set(), { working: true, turnStartedAtMs: 1_000 });
  expect(compactView.some((entry) => entry.liveState === "compacting")).toBe(true);
});

test("a continuing turn with a hidden continued turnSummary stays live even with an earlier assistant message", () => {
  const continuing: AcpmuxRow[] = [
    row("u1", "user", 1_000, { text: "Do both parts" }),
    row("r1", "assistant", 2_000, { text: "Working on part 1" }),
    row("s1", "turnSummary", 3_000, { status: "stopped", continued: true }),
    row("local-p2", "user", 4_000, {
      text: "Also check part 2",
      pending: true,
      delivery: { state: "sending", promptId: "p2", sessionId: "s1", sentAt: 4_000 },
    }),
  ];
  const view = turnView(continuing, new Set(), { working: true, turnStartedAtMs: 1_000 });
  // Because s1 is a hidden continued summary, the turn is still live (not frozen by r1) so
  // LIVE_THINKING belongs to the running u1 turn rather than treating u1 as ended.
  expect(view.some((entry) => entry.id === "s1")).toBe(false);
  expect(view.at(-1)?.id).toBe(LIVE_THINKING);
  expect(view.at(-1)?.verbKey).toBe("u1");
});

test("running turn with mid-turn commentary and queued pending follow-up stays live", () => {
  // Without a turnSummary, an intermediate non-streaming assistant reply is mid-turn commentary,
  // not a completed turn — queueing a pending follow-up behind it must keep the running turn live.
  const midTurn: AcpmuxRow[] = [
    row("p1", "user", 1_000, { text: "Fix the grid" }),
    row("a1", "activity", 2_000, {
      toolCount: 1,
      items: [{ kind: "tool", text: "", tool: { id: "t1", title: "ls", kind: "execute", status: "completed" } }],
    }),
    row("r1", "assistant", 3_000, { text: "Fixed, opening the PR." }),
    row("q1", "user", 4_000, { text: "then update the docs", pending: true }),
  ];
  const midView = turnView(midTurn, new Set(), { working: true, turnStartedAtMs: 1_000 });
  expect(midView.some((entry) => entry.id === `${WORKED}-p1` && entry.turnPhase === "running")).toBe(true);
  expect(midView.some((entry) => entry.id === `${WORKED}-q1`)).toBe(false);

  // Even more explicitly when an in_progress tool call follows the queued pending prompt.
  const withTrailingWork: AcpmuxRow[] = [
    ...midTurn,
    row("a2", "activity", 5_000, {
      toolCount: 1,
      items: [{ kind: "tool", text: "", tool: { id: "t2", title: "gh", kind: "execute", status: "in_progress" } }],
    }),
  ];
  const trailingView = turnView(withTrailingWork, new Set(), { working: true, turnStartedAtMs: 1_000 });
  expect(trailingView.some((entry) => entry.id === `${WORKED}-p1` && entry.turnPhase === "running")).toBe(true);
  expect(trailingView.some((entry) => entry.id === `${WORKED}-q1`)).toBe(false);
});

test("pending follow-up after completed Antigravity turn keeps live line and never triggers endsTurn even if delivery.queued is set", () => {
  const base = completedTurnWithTools();
  const sentAt = 60_000;
  const pendingWithQueued = [
    ...base,
    row("local-p2", "user", sentAt, {
      text: "Next question",
      pending: true,
      delivery: { state: "sending", promptId: "p2", sessionId: "s1", sentAt, queued: true },
    }),
  ];
  // Commit 1: optimistic send while still idle
  const optimistic = turnView(pendingWithQueued, new Set(), { working: false, agentFamily: "antigravity" });
  expect(optimistic.some((entry) => entry.id === `${WORKED}-local-p2`)).toBe(true);
  expect(optimistic.at(-1)?.id).toBe(LIVE_THINKING);

  // Commit 2: session summary reports working=true before user_message echoes
  const workingBeforeEcho = turnView(pendingWithQueued, new Set(), {
    working: true,
    turnStartedAtMs: sentAt,
    agentFamily: "antigravity",
  });
  expect(workingBeforeEcho.some((entry) => entry.id === `${WORKED}-local-p2`)).toBe(true);
  expect(workingBeforeEcho.at(-1)?.id).toBe(LIVE_THINKING);
  expect(workingBeforeEcho.at(-1)?.verbKey).toBe("local-p2");
  expect(endsTurn(optimistic, workingBeforeEcho)).toBe(false);
});

test("pending steer into an active self-started stretch after an earlier completed turnSummary stays live", () => {
  const base = completedTurnWithTools();
  const withSelfStarted: AcpmuxRow[] = [
    ...base,
    row("a2", "activity", 20_000, {
      items: [
        {
          kind: "tool",
          text: "",
          tool: { id: "t3", title: "Background work", kind: "execute", status: "completed" },
          startedAt: 20_000,
          endedAt: 22_000,
        },
      ],
    }),
    row("local-s2", "user", 25_000, {
      text: "Redirect self-started work",
      pending: true,
      delivery: { state: "sending", promptId: "s2", sessionId: "s1", sentAt: 25_000, queued: true },
    }),
  ];
  const view = turnView(withSelfStarted, new Set(), {
    working: true,
    turnStartedAtMs: 20_000,
    agentFamily: "antigravity",
  });
  // Must NOT treat local-s2 as an idle follow-up with its own worked-local-s2 header while a2 is live.
  expect(view.some((entry) => entry.id === `${WORKED}-local-s2`)).toBe(false);
});
