import { expect, test } from "bun:test";
import {
  currentEvent,
  groups,
  initialActivityState,
  normalizeFilter,
  reduceActivity,
  seqIndex,
  seqLowerBound,
  step,
  type ActivitySession,
} from "./model";

const session = (id: string, label: string): ActivitySession => ({
  id,
  machine: "local",
  machineName: "This Mac",
  label,
  agentKind: label,
  agentName: label,
  attribution: "",
  colorHex: "#fff",
  targetApps: [],
  status: "idle",
  startedAt: 0,
  lastActionAt: 0,
  acts: 0,
  observes: 0,
  errors: 0,
  foregroundOnly: false,
});

test("normalizeFilter preserves trimming and locale-insensitive matching semantics", () => {
  expect(normalizeFilter("  CLAUDE  ")).toBe("claude");
  expect(normalizeFilter("  ")).toBe("");
});

test("groups normalizes the filter once for all sessions", () => {
  let trimCalls = 0;
  const filter = {
    trim() {
      trimCalls += 1;
      return "claude";
    },
  } as unknown as string;
  const state = {
    ...initialActivityState(),
    filter,
    sessionsByMachine: {
      local: [session("a", "Claude one"), session("b", "Claude two"), session("c", "Other")],
    },
  };

  expect(
    groups(state)
      .flatMap((group) => group.sessions)
      .map((item) => item.id),
  ).toEqual(["a", "b"]);
  expect(trimCalls).toBe(1);
});

test("a host snapshot keeps the session objects whose values did not change", () => {
  const a = session("a", "Alpha");
  const b = session("b", "Beta");
  const state = reduceActivity(initialActivityState(), {
    type: "sessions",
    machine: "local",
    sessions: [a, b],
  });
  const projected = groups(state);
  const wire = () => JSON.parse(JSON.stringify({ sessionsByMachine: state.sessionsByMachine }));

  const same = reduceActivity(state, { type: "snapshot", state: wire() });
  expect(same.sessionsByMachine).toBe(state.sessionsByMachine);
  expect(groups(same)).toBe(projected);

  const moved = wire();
  moved.sessionsByMachine.local[1].lastActionAt = 5;
  const next = reduceActivity(state, { type: "snapshot", state: moved });
  expect(next.sessionsByMachine).not.toBe(state.sessionsByMachine);
  expect(next.sessionsByMachine.local[0]).toBe(a);
  expect(next.sessionsByMachine.local[1]).not.toBe(b);
  expect(groups(next)[0].sessions.map((s) => s.id)).toEqual(["b", "a"]);

  const ended = wire();
  ended.sessionsByMachine.local[0].status = { ended: "done" };
  expect(reduceActivity(state, { type: "snapshot", state: ended }).sessionsByMachine.local[0].status).toEqual({
    ended: "done",
  });
});

test("scrub steps by seq with a binary search: exact, past the ends and over holes", () => {
  const ev = (seq: number) => ({ seq, time: seq, kind: "act", ok: true });
  let state = reduceActivity(initialActivityState(), {
    type: "events",
    session: "s",
    events: [ev(4), ev(0), ev(2), ev(6), ev(8)],
  } as never);
  state = reduceActivity(state, { type: "select", id: "s" } as never);
  expect(state.eventsBySession.s!.map((event) => event.seq)).toEqual([0, 2, 4, 6, 8]);
  expect(currentEvent(state)?.seq).toBe(8);
  state = reduceActivity(state, { type: "scrub", seq: 4 } as never);
  expect(currentEvent(state)?.seq).toBe(4);
  expect(currentEvent(step(state, 1))?.seq).toBe(6);
  expect(currentEvent(step(state, -1))?.seq).toBe(2);
  expect(currentEvent(step(state, -10))?.seq).toBe(0);
  expect(currentEvent(step(state, 10))?.seq).toBe(8);
  // A seq not held (a hole) does not scrub: the viewer stays on the latest.
  expect(reduceActivity(state, { type: "scrub", seq: 3 } as never).scrubSeq).toBeUndefined();
  expect(seqLowerBound(state.eventsBySession.s!, 3)).toBe(2);
  expect(seqIndex(state.eventsBySession.s!, 3)).toBe(-1);
  expect(seqIndex(state.eventsBySession.s!, 8)).toBe(4);
});
