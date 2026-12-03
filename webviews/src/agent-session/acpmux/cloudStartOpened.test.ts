import { expect, test } from "bun:test";
import { cloudStartBegun, type CloudStartProgress } from "./cloudStartProgress";
import {
  cloudChatFirstPage,
  cloudStartClockFor,
  cloudStartClockKept,
  cloudStartOpened,
  cloudStartOpenedSettled,
  cloudStartWaitsForFirstPage,
  keepCloudStartClock,
  keptCloudStartClock,
  withCloudStartClock,
  type ClockedSnapshot,
} from "./cloudStartOpened";
import { turnView, WORKED } from "./conversation/turns";
import type { AcpmuxRow } from "./model";

const OPENED_AT = 1_000;
const started = (): CloudStartProgress => ({ ...cloudStartBegun("k", "fix the tests", "/tmp/repo"), stalled: true });
const opened = () => cloudStartOpened(started(), "k", OPENED_AT)!;
const row = (kind: string, at = OPENED_AT + 1, text?: string) => ({ kind, at, text });

test("an ok answer keeps the card, marked opened, from now", () => {
  const start = opened();
  expect(start.opened).toBe(true);
  expect(start.state).toBe("starting");
  expect(start.advancedAt).toBe(OPENED_AT);
  expect(start.stalled).toBeUndefined();
  expect(start.task).toBe("fix the tests");
  // Another start's answer changes nothing.
  expect(cloudStartOpened(started(), "other")).toEqual(started());
});

test("the card shows until the Cloud chat has a session with a row of its own", () => {
  const start = opened();
  expect(cloudStartWaitsForFirstPage(start, { rows: [] })).toBe(true);
  expect(cloudStartWaitsForFirstPage(start, { sessionId: "s", rows: [] })).toBe(true);
  expect(cloudStartWaitsForFirstPage(start, { sessionId: "s", rows: [row("notice")] })).toBe(true);
  expect(cloudStartWaitsForFirstPage(start, { sessionId: "s", rows: [row("user")] })).toBe(false);
  expect(cloudStartWaitsForFirstPage(started(), { rows: [] })).toBe(false);
  expect(cloudChatFirstPage({ rows: [row("user")] })).toBe(false);
});

test("the first page settles the card away", () => {
  expect(cloudStartOpenedSettled(opened(), { sessionId: "s", rows: [row("user")] })).toBeUndefined();
  expect(cloudStartOpenedSettled(opened(), { sessionId: "s", rows: [] })).toEqual(opened());
});

test("a failure on the way shows on the card in its own words, prompt kept, no Retry", () => {
  const byHost = cloudStartOpenedSettled(opened(), { rows: [], hostError: "The Cloud machine stopped answering." })!;
  expect(byHost.state).toBe("failed");
  expect(byHost.message).toBe("The Cloud machine stopped answering.");
  expect(byHost.task).toBe("fix the tests");
  expect(byHost.opened).toBeUndefined();
  expect(byHost.retryable).toBe(false);
  const byStart = cloudStartOpenedSettled(opened(), {
    rows: [row("notice", OPENED_AT, "Couldn't start the agent: no usage left")],
  })!;
  expect(byStart.state).toBe("failed");
  expect(byStart.message).toBe("Couldn't start the agent: no usage left");
});

test("a notice from before the open is not this start's failure", () => {
  expect(cloudStartOpenedSettled(opened(), { rows: [row("notice", OPENED_AT - 1, "old")] })).toEqual(opened());
});

test("a start not opened is left alone", () => {
  expect(cloudStartOpenedSettled(started(), { sessionId: "s", rows: [row("user")] })).toEqual(started());
  expect(cloudStartOpenedSettled(undefined, { rows: [] })).toBeUndefined();
});

test("the chat's first turn counts from Send, not from the agent's start, then lets go", () => {
  const start = { ...opened(), startedAt: 100 };
  // No clock while the card still shows, or for a start that never named its Send time.
  expect(cloudStartClockFor(start, { sessionId: "s", rows: [] })).toBeUndefined();
  expect(
    cloudStartClockFor({ ...start, startedAt: undefined }, { sessionId: "s", rows: [row("user")] }),
  ).toBeUndefined();
  // A first turn that already finished before the first page drew: only its summary takes the clock (never turn 2).
  expect(
    cloudStartClockFor(start, {
      sessionId: "s",
      rows: [row("user"), { ...row("turnSummary", 9_060), id: "summary-t1" }],
      isWorking: false,
      clockOffsetMs: 40,
    }),
  ).toEqual({ sessionId: "s", startedAt: 100, worked: true, ended: true, summaryId: "summary-t1", durationMs: 9_000 });
  // Two ended turns are no fresh start's first page.
  expect(
    cloudStartClockFor(start, {
      sessionId: "s",
      rows: [
        { ...row("turnSummary"), id: "a" },
        { ...row("turnSummary"), id: "b" },
      ],
      isWorking: false,
    }),
  ).toBeUndefined();

  const clock = cloudStartClockFor(start, {
    sessionId: "s",
    rows: [row("user")],
    isWorking: false,
  })!;
  expect(clock).toEqual({ sessionId: "s", startedAt: 100 });

  // When the first page already arrives working, the clock starts marked `worked` so ending turn 1 drops it.
  const alreadyWorking = cloudStartClockFor(start, {
    sessionId: "s",
    rows: [row("user")],
    isWorking: true,
  })!;
  expect(alreadyWorking).toEqual({ sessionId: "s", startedAt: 100, worked: true });
  // Its turn ended with no summary drawn yet: the clock waits for it, and goes if the next turn runs first.
  const waiting = cloudStartClockKept(alreadyWorking, { sessionId: "s", isWorking: false })!;
  expect(waiting).toEqual({ ...alreadyWorking, ended: true });
  expect(cloudStartClockKept(waiting, { sessionId: "s", isWorking: true })).toBeUndefined();

  // The session's clock runs 40 ms behind this computer's: Send at 100 here is 60 there.
  const running: ClockedSnapshot = {
    sessionId: "s",
    isWorking: true,
    turnStartedAtMs: 5_000,
    clockOffsetMs: 40,
  };
  expect(withCloudStartClock(running, clock).turnStartedAtMs).toBe(60);
  // A prompt sent but its turn not started yet counts from Send too.
  const notStarted: ClockedSnapshot = {
    sessionId: "s",
    isWorking: true,
    clockOffsetMs: 40,
  };
  expect(withCloudStartClock(notStarted, clock).turnStartedAtMs).toBe(60);
  // An earlier own start, an idle chat or another chat is left alone.
  expect(withCloudStartClock({ ...running, turnStartedAtMs: 10 }, clock).turnStartedAtMs).toBe(10);
  expect(withCloudStartClock({ ...running, isWorking: false }, clock).turnStartedAtMs).toBe(5_000);
  expect(withCloudStartClock({ ...running, sessionId: "t" }, clock).turnStartedAtMs).toBe(5_000);

  // Kept while the first page waits for the turn, marked once it runs, dropped when it ends or the chat changes.
  expect(cloudStartClockKept(clock, { sessionId: "s", isWorking: false })).toBe(clock);
  const worked = cloudStartClockKept(clock, {
    sessionId: "s",
    isWorking: true,
  })!;
  expect(worked.worked).toBe(true);
  expect(cloudStartClockKept(worked, { sessionId: "s", isWorking: true })).toBe(worked);
  expect(cloudStartClockKept(worked, { sessionId: "s", isWorking: false })).toEqual({ ...worked, ended: true });
  expect(cloudStartClockKept(clock, { sessionId: "t", isWorking: true })).toBeUndefined();
});

test("Working for keeps the Cloud start clock from pending first prompt through running turn, then resets for turn 2", () => {
  const sendAt = 100;
  const start = { ...opened(), startedAt: sendAt };
  const pendingUser: AcpmuxRow = {
    id: "local-p1",
    version: 1,
    at: 18_000,
    kind: "user",
    text: "fix the tests",
    pending: true,
  };

  // Phase 1: Cloud chat's first page arrives with the seeded prompt pending, before `turn_started` (`isWorking: false`).
  const pendingSnapshot: ClockedSnapshot<AcpmuxRow> & { rows: AcpmuxRow[] } = {
    sessionId: "s",
    isWorking: false,
    clockOffsetMs: 40,
    rows: [pendingUser],
  };
  const pendingClock = cloudStartClockFor(start, pendingSnapshot);
  const clockedPending = withCloudStartClock(pendingSnapshot, pendingClock);
  expect(clockedPending.rows[0]!.at).toBe(sendAt);
  const pendingDrawn = turnView(clockedPending.rows, new Set(), {
    now: 18_500,
    working: clockedPending.isWorking,
    clockOffset: clockedPending.clockOffsetMs,
    turnStartedAtMs: clockedPending.turnStartedAtMs,
  });
  const pendingHeader = pendingDrawn.find((r) => r.kind === WORKED && r.turnPhase === "running");
  expect(pendingHeader?.at).toBe(sendAt);

  // Phase 2: `turn_started` arrives on the Cloud machine (`isWorking: true`, remote clock 40ms behind local).
  const runningClock = cloudStartClockKept(pendingClock, { sessionId: "s", isWorking: true });
  const runningSnapshot: {
    sessionId: string;
    isWorking: boolean;
    turnStartedAtMs?: number;
    clockOffsetMs: number;
    rows: AcpmuxRow[];
  } = {
    sessionId: "s",
    isWorking: true,
    turnStartedAtMs: 18_500,
    clockOffsetMs: 40,
    rows: [
      { id: "u1", version: 1, at: 18_480, kind: "user", text: "fix the tests" },
      { id: "typing", version: 1, at: 18_500, kind: "typing" },
    ],
  };
  const clockedRunning = withCloudStartClock(runningSnapshot, runningClock);
  const runningDrawn = turnView(clockedRunning.rows, new Set(), {
    now: 25_000,
    working: clockedRunning.isWorking,
    clockOffset: clockedRunning.clockOffsetMs,
    turnStartedAtMs: clockedRunning.turnStartedAtMs,
  });
  const runningHeader = runningDrawn.find((r) => r.kind === WORKED && r.turnPhase === "running");
  // Remote `sendAt - 40` + `clockOffset 40` = `sendAt`: seamless hand-off with zero reset.
  expect(runningHeader?.at).toBe(sendAt);

  // Phase 3: Turn 1 ends -> the clock is only its summary's -> Turn 2 counts from Turn 2's own start.
  const endedClock = cloudStartClockKept(runningClock, {
    sessionId: "s",
    isWorking: false,
    clockOffsetMs: 40,
    rows: [{ id: "s1", at: 28_000, kind: "turnSummary", durationMs: 9_500 }],
  });
  expect(endedClock).toEqual({ ...runningClock!, worked: true, ended: true, summaryId: "s1", durationMs: 27_940 });
  const turn2Snapshot = withCloudStartClock(
    {
      sessionId: "s",
      isWorking: true,
      turnStartedAtMs: 50_000,
      clockOffsetMs: 40,
      rows: [
        ...runningSnapshot.rows,
        { id: "a1", version: 1, at: 28_000, kind: "assistant", text: "done" },
        { id: "s1", version: 1, at: 28_000, kind: "turnSummary", status: "completed", durationMs: 9_500 },
        { id: "u2", version: 1, at: 49_990, kind: "user", text: "next question" },
        { id: "typing2", version: 1, at: 50_000, kind: "typing" },
      ],
    },
    endedClock,
  );
  const turn2Drawn = turnView(turn2Snapshot.rows, new Set(), {
    now: 52_000,
    working: turn2Snapshot.isWorking,
    clockOffset: turn2Snapshot.clockOffsetMs,
    turnStartedAtMs: turn2Snapshot.turnStartedAtMs,
  });
  const turn2Header = turn2Drawn.find((r) => r.kind === WORKED && r.turnPhase === "running");
  expect(turn2Header?.at).toBe(50_040);
  // Turn 1's closed line says the whole wait from Send, not the 9.5 s the agent's own turn took.
  expect(turn2Snapshot.rows.find((r) => r.id === "s1")?.durationMs).toBe(27_940);
});

test("a finished first turn's Worked for counts from Send, and no later turn's does", () => {
  // Send at 100 here; the machine's clock runs 40 ms behind (Send is 60 there). The agent's own turn took 400 ms,
  // after 21 s of machine start, agent start and model route: "Worked for 0s" was that 400 ms.
  const clock = { sessionId: "s", startedAt: 100, worked: true } as const;
  type Row = { id: string; kind: string; at: number; durationMs?: number; continued?: boolean };
  const summary: Row = { id: "summary-t1", kind: "turnSummary", at: 21_460, durationMs: 400 };
  const user: Row = { id: "u1", kind: "user", at: 21_060 };
  const ended = { sessionId: "s", isWorking: false, clockOffsetMs: 40, rows: [user, summary] };

  // The render the turn ends on already shows the whole wait, before the clock's own state catches up.
  expect(withCloudStartClock(ended, clock).rows![1]).toEqual({ ...summary, durationMs: 21_400 });
  const kept = cloudStartClockKept(clock, ended)!;
  expect(kept).toEqual({ ...clock, ended: true, summaryId: "summary-t1", durationMs: 21_400 });
  const drawn = withCloudStartClock(ended, kept);
  expect(drawn.rows![1]!.durationMs).toBe(21_400);
  expect(drawn.rows![0]).toBe(user);
  // The same recorded row gives the same drawn row: no new object per render.
  expect(withCloudStartClock({ ...ended, rows: [user, summary] }, kept).rows![1]).toBe(drawn.rows![1]);

  // Turn 2 runs and ends on its own clock; turn 1 keeps its time, also with the offset gone (a reconnect).
  const summary2: Row = { id: "summary-t2", kind: "turnSummary", at: 60_000, durationMs: 2_000 };
  const running = { sessionId: "s", isWorking: true, turnStartedAtMs: 58_000, rows: [user, summary, user] };
  expect(cloudStartClockKept(kept, running)).toBe(kept);
  expect(withCloudStartClock(running, kept).turnStartedAtMs).toBe(58_000);
  const second = withCloudStartClock({ sessionId: "s", isWorking: false, rows: [user, summary, user, summary2] }, kept);
  expect(second.rows![1]!.durationMs).toBe(21_400);
  expect(second.rows![3]).toBe(summary2);

  // A summary that already covers the wait, another chat, or a summary not held: left alone.
  const long = { ...ended, rows: [user, { ...summary, durationMs: 30_000 }] };
  expect(withCloudStartClock(long, kept)).toBe(long);
  expect(withCloudStartClock({ ...ended, sessionId: "t" }, kept).rows![1]).toBe(summary);
  const none = { ...ended, rows: [user] };
  expect(withCloudStartClock(none, kept)).toBe(none);
  // A turn that only continues (`continued`) has not ended the first turn.
  const continued = { ...ended, rows: [user, { ...summary, continued: true }] };
  expect(cloudStartClockKept(clock, continued)).toEqual({ ...clock, ended: true });
});

test("a finished first turn's time outlives the page", () => {
  const held = new Map<string, string>();
  const store = {
    getItem: (key: string) => held.get(key) ?? null,
    setItem: (key: string, v: string) => void held.set(key, v),
  };
  const clock = {
    sessionId: "s",
    startedAt: 100,
    worked: true,
    ended: true,
    summaryId: "summary-t1",
    durationMs: 21_400,
  };
  // Nothing to keep until the turn ended.
  keepCloudStartClock({ sessionId: "s", startedAt: 100, worked: true }, store);
  expect(held.size).toBe(0);
  keepCloudStartClock(clock, store);
  keepCloudStartClock(clock, store);
  expect(keptCloudStartClock("s", store)).toEqual(clock);
  expect(keptCloudStartClock("t", store)).toBeUndefined();
  expect(keptCloudStartClock(undefined, store)).toBeUndefined();
  for (let n = 0; n < 60; n += 1) keepCloudStartClock({ ...clock, sessionId: `s${n}` }, store);
  expect(keptCloudStartClock("s", store)).toBeUndefined();
  expect(keptCloudStartClock("s59", store)?.durationMs).toBe(21_400);
  held.set("cmux.acpmux.cloudStartClocks", "{not json");
  expect(keptCloudStartClock("s", store)).toBeUndefined();
  // A blocked store keeps nothing and breaks nothing.
  keepCloudStartClock(clock, {
    getItem: () => null,
    setItem: () => {
      throw new Error("blocked");
    },
  });
});
