// l10n-allow-file: test fixture prompts and replies, not shipped UI.
import { describe, expect, test } from "bun:test";
import type { AcpmuxRow } from "../model";
import { LIVE_THINKING, THINKING, WORKED, turnView } from "./turns";

const emptyFolds = new Set<string>();

function completedTurn1Rows(): AcpmuxRow[] {
  return [
    { id: "u1", version: 1, at: 1_000, kind: "user", text: "First prompt" },
    {
      id: "act-1",
      version: 1,
      at: 2_000,
      kind: "activity",
      tool: { id: "t1", title: "Read file", kind: "read", status: "completed", startedAt: 2_000, endedAt: 4_000 },
    },
    {
      id: "act-2",
      version: 1,
      at: 4_000,
      kind: "activity",
      tool: { id: "t2", title: "Edit file", kind: "edit", status: "completed", startedAt: 4_000, endedAt: 8_000 },
    },
    {
      id: "act-3",
      version: 1,
      at: 8_000,
      kind: "activity",
      tool: { id: "t3", title: "Run tests", kind: "execute", status: "completed", startedAt: 8_000, endedAt: 15_000 },
    },
    { id: "a1", version: 1, at: 16_000, kind: "assistant", text: "First answer done." },
    { id: "s1", version: 1, at: 16_500, kind: "turnSummary", status: "completed", durationMs: 15_500 },
  ];
}

describe("turns: pending next prompt must not mark prior turn live", () => {
  test("completed turn stays settled and keeps its footer and Worked-for duration when working flips true before pending clears", () => {
    const base = completedTurn1Rows();
    const settled = turnView(base, emptyFolds, { working: false, agentFamily: "codex" });
    const settledWorked = settled.find((r) => r.kind === WORKED);
    const settledSummary = settled.find((r) => r.kind === "turnSummary");
    expect(settledWorked).toBeDefined();
    expect(settledSummary).toBeDefined();

    // User sends a new prompt (`pending: true`) and `_acpmux/session_changed` (`status: "running"`)
    // arrives with the new turn's `turnStartedAtMs` BEFORE `user_message` clears `pending`.
    const pendingUser2: AcpmuxRow = {
      id: "local-p2",
      promptId: "p2",
      version: 1,
      at: 90_000,
      kind: "user",
      text: "Second prompt",
      pending: true,
      delivery: { state: "sending", promptId: "p2" },
    };
    const withPendingRunning = turnView([...base, pendingUser2], emptyFolds, {
      working: true,
      turnStartedAtMs: 90_100,
      agentFamily: "codex",
    });

    // Turn 1's folded work stays closed (not expanded into individual tool calls).
    expect(withPendingRunning.some((r) => r.kind === "activity")).toBe(false);
    const worked = withPendingRunning.find((r) => r.kind === WORKED);
    expect(worked?.id).toBe(settledWorked?.id);
    expect(worked?.foldOpen).not.toBe(true);
    expect(worked?.durationMs).toBe(settledWorked?.durationMs);
    // Turn 1's summary footer stays intact.
    expect(withPendingRunning.some((r) => r.id === "s1" && r.kind === "turnSummary")).toBe(true);
    // The live thinking line belongs to User2, not Turn 1.
    const liveThinking = withPendingRunning.find((r) => r.id === LIVE_THINKING);
    expect(liveThinking?.kind).toBe(THINKING);
    expect(liveThinking?.verbKey).toBe("local-p2");

    // Once `user_message` clears `pending`, Turn 1's rows remain identically settled (zero flicker).
    const acceptedUser2: AcpmuxRow = { id: "user-2", promptId: "p2", version: 2, at: 90_000, kind: "user", text: "Second prompt" };
    const afterAccepted = turnView([...base, acceptedUser2], emptyFolds, {
      working: true,
      turnStartedAtMs: 90_100,
      agentFamily: "codex",
    });
    const turn1Before = withPendingRunning.slice(0, withPendingRunning.findIndex((r) => r.id === "local-p2"));
    const turn1After = afterAccepted.slice(0, afterAccepted.findIndex((r) => r.id === "user-2"));
    expect(turn1After.map((r) => ({ id: r.id, kind: r.kind, foldOpen: r.foldOpen, durationMs: r.durationMs }))).toEqual(
      turn1Before.map((r) => ({ id: r.id, kind: r.kind, foldOpen: r.foldOpen, durationMs: r.durationMs })),
    );
  });

  test("turn without summary does not enter shapedLiveTurn when a newer pending prompt is held after it", () => {
    const noSummaryBase: AcpmuxRow[] = [
      { id: "u1", version: 1, at: 1_000, kind: "user", text: "First prompt" },
      {
        id: "act-1",
        version: 1,
        at: 2_000,
        kind: "activity",
        tool: { id: "t1", title: "Read file", kind: "read", status: "completed", startedAt: 2_000, endedAt: 4_000 },
      },
      { id: "a1", version: 1, at: 5_000, kind: "assistant", text: "Done without summary." },
    ];
    const pendingUser2: AcpmuxRow = {
      id: "local-p2",
      promptId: "p2",
      version: 1,
      at: 10_000,
      kind: "user",
      text: "Next prompt",
      pending: true,
      delivery: { state: "sending", promptId: "p2" },
    };
    const idleView = turnView([...noSummaryBase, pendingUser2], emptyFolds, { working: false, agentFamily: "gemini" });
    const runningView = turnView([...noSummaryBase, pendingUser2], emptyFolds, {
      working: true,
      turnStartedAtMs: 10_050,
      agentFamily: "gemini",
    });
    expect(runningView.map((r) => ({ id: r.id, kind: r.kind, verbKey: r.verbKey }))).toEqual(
      idleView.map((r) => ({ id: r.id, kind: r.kind, verbKey: r.verbKey })),
    );
  });

  test("mid-turn queued steer keeps the running turn live", () => {
    const rows: AcpmuxRow[] = [
      { id: "u1", version: 1, at: 1_000, kind: "user", text: "First prompt" },
      {
        id: "act-1",
        version: 1,
        at: 2_000,
        kind: "activity",
        tool: { id: "t1", title: "Run build", kind: "execute", status: "in_progress", startedAt: 2_000 },
      },
      {
        id: "local-steer",
        promptId: "steer-1",
        version: 1,
        at: 3_000,
        kind: "user",
        text: "Also check lint",
        pending: true,
        delivery: { state: "sending", queued: true, promptId: "steer-1" },
      },
    ];
    const view = turnView(rows, emptyFolds, { working: true, turnStartedAtMs: 1_000, agentFamily: "codex" });
    const liveThinking = view.find((r) => r.id === LIVE_THINKING);
    expect(liveThinking).toBeDefined();
    expect(liveThinking?.below).toBe(true);
    expect(view.some((r) => r.id === "worked-local-steer")).toBe(false);
  });

  test("pending prompt waiting on an active compaction keeps compaction turn live", () => {
    const rows: AcpmuxRow[] = [
      { id: "u1", version: 1, at: 1_000, kind: "user", text: "/compact" },
      {
        id: "local-p2",
        promptId: "p2",
        version: 1,
        at: 2_000,
        kind: "user",
        text: "After compaction",
        pending: true,
        delivery: { state: "sending", promptId: "p2" },
      },
    ];
    const view = turnView(rows, emptyFolds, { working: true, turnStartedAtMs: 1_000, agentFamily: "codex" });
    const compactIdx = view.findIndex((r) => r.liveState === "compacting");
    const promptIdx = view.findIndex((r) => r.id === "local-p2");
    expect(compactIdx).toBeGreaterThanOrEqual(0);
    expect(promptIdx).toBeGreaterThan(compactIdx);
  });

  test("settled turn with a live background tail never leaks the new turnStartedAtMs into its Worked-for duration", () => {
    const rows: AcpmuxRow[] = [
      { id: "u1", version: 1, at: 1_000, kind: "user", text: "First prompt" },
      {
        id: "act-1",
        version: 1,
        at: 2_000,
        kind: "activity",
        tool: { id: "t1", title: "Read file", kind: "read", status: "completed", startedAt: 2_000, endedAt: 12_000 },
      },
      { id: "a1", version: 1, at: 13_000, kind: "assistant", text: "Done." },
      // Completed summary without `turnStartedAtMs` so `turnClock` would fall back to `liveStart` if leaked.
      { id: "s1", version: 1, at: 13_000, kind: "turnSummary", status: "completed" },
    ];
    const idleView = turnView(rows, emptyFolds, { working: false, agentFamily: "codex" });
    const liveTailView = turnView(rows, emptyFolds, {
      working: true,
      turnStartedAtMs: 500_000,
      agentFamily: "codex",
    });
    const idleWorked = idleView.find((r) => r.kind === WORKED);
    const liveWorked = liveTailView.find((r) => r.kind === WORKED);
    expect(idleWorked).toBeDefined();
    expect(liveWorked?.durationMs).toBe(idleWorked?.durationMs);
  });
});
