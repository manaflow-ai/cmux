import { expect, test } from "bun:test";
import {
  currentEvent,
  currentFrameEvent,
  displayFrame,
  frameEvents,
  frameIndex,
  groups,
  initialActivityState,
  normalizeFilter,
  reduceActivity,
  selectedEvents,
  selectedSession,
  seqIndex,
  seqLowerBound,
  step,
  stepFrame,
  stepLabel,
  type ActivityEvent,
  type ActivitySession,
  type ActivityState,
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

test("selectedSession resolves O(1) across machines and preserves first-match and invalidation semantics", () => {
  const s1 = session("s1", "First");
  const s1Dup = { ...session("s1", "Duplicate"), machine: "remote", machineName: "Remote" };
  const s2 = { ...session("s2", "Second"), machine: "remote", machineName: "Remote" };
  const emptyId = session("", "Empty");

  let state: ActivityState = {
    ...initialActivityState(),
    sessionsByMachine: { local: [s1, emptyId], remote: [s1Dup, s2] },
  };
  expect(selectedSession(state)).toBeUndefined();
  expect(selectedSession({ ...state, selectedSessionID: "s1" })).toBe(s1);
  expect(selectedSession({ ...state, selectedSessionID: "s2" })).toBe(s2);
  expect(selectedSession({ ...state, selectedSessionID: "" })).toBe(emptyId);
  expect(selectedSession({ ...state, selectedSessionID: "missing" })).toBeUndefined();

  // Replacing sessionsByMachine invalidates the WeakMap index immediately.
  const s2Updated = { ...s2, label: "Updated" };
  state = {
    ...state,
    sessionsByMachine: { local: [s1], remote: [s2Updated] },
    selectedSessionID: "s2",
  };
  expect(selectedSession(state)).toBe(s2Updated);
});

test("frameEvents, currentFrameEvent, and frameIndex match reference linear scan across all edge cases", () => {
  const frame = (blob: string) => ({ blob, width: 640, height: 480 });
  const naiveCurrentFrameEvent = (state: ActivityState): ActivityEvent | undefined => {
    const events = selectedEvents(state);
    const current = currentEvent(state);
    if (!current) return undefined;
    const idx = seqIndex(events, current.seq);
    for (let i = idx; i >= 0; i -= 1) {
      if (displayFrame(events[i]!) !== undefined) return events[i];
    }
    return undefined;
  };
  const naiveFrameIndex = (state: ActivityState): number => {
    const frames = selectedEvents(state).filter((event) => displayFrame(event) !== undefined);
    if (!frames.length) return -1;
    const current = naiveCurrentFrameEvent(state);
    return current
      ? Math.max(
          0,
          frames.findIndex((event) => event.seq === current.seq),
        )
      : 0;
  };

  const cases: ActivityEvent[][] = [
    [],
    [
      { seq: 1, time: 1, kind: "act", ok: true },
      { seq: 5, time: 5, kind: "observe", ok: true },
    ],
    [{ seq: 10, time: 10, kind: "act", ok: true, beforeFrame: frame("b10") }],
    [
      { seq: 2, time: 2, kind: "observe", ok: true },
      { seq: 4, time: 4, kind: "act", ok: true, beforeFrame: frame("b4") },
      { seq: 6, time: 6, kind: "observe", ok: true },
      { seq: 8, time: 8, kind: "act", ok: true, afterFrame: frame("a8") },
      { seq: 12, time: 12, kind: "act", ok: true, beforeFrame: frame("b12"), afterFrame: frame("a12") },
      { seq: 14, time: 14, kind: "observe", ok: true },
    ],
  ];

  for (const events of cases) {
    // WeakMap cache returns identical reference for identical events array.
    expect(frameEvents(events)).toBe(frameEvents(events));
    const base: ActivityState = {
      ...initialActivityState(),
      sessionsByMachine: { local: [session("s", "S")] },
      eventsBySession: { s: events },
      selectedSessionID: "s",
    };
    const probeSeqs: (number | undefined)[] = [undefined, -1, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 14, 99];
    for (const scrubSeq of probeSeqs) {
      const probe = { ...base, scrubSeq };
      expect(currentFrameEvent(probe)).toBe(naiveCurrentFrameEvent(probe));
      expect(frameIndex(probe)).toBe(naiveFrameIndex(probe));
    }
    if (events.some((e) => displayFrame(e) !== undefined)) {
      const atStart = stepFrame(base, -Infinity);
      expect(frameIndex(atStart)).toBe(0);
      expect(step(atStart, 1, true).scrubSeq).toBe(stepFrame(atStart, 1).scrubSeq);
      expect(frameIndex(stepFrame(atStart, Infinity))).toBe(frameEvents(events).length - 1);
    } else {
      expect(stepFrame(base, 1)).toBe(base);
      expect(step(base, 1, true)).toBe(base);
    }
  }
});

test("stepLabel maps every tool family, unknown tools, and missing tools identically", () => {
  const { strings } = initialActivityState();
  const ev = (tool: string | undefined, kind = "act"): ActivityEvent => ({ seq: 1, time: 0, kind, tool, ok: true });
  expect(stepLabel(ev("left_click"), strings)).toBe(strings.stepClick);
  expect(stepLabel(ev("mouse_drag"), strings)).toBe(strings.stepDrag);
  expect(stepLabel(ev("type_text"), strings)).toBe(strings.stepType);
  expect(stepLabel(ev("set_value"), strings)).toBe(strings.stepType);
  expect(stepLabel(ev("press_key"), strings)).toBe(strings.stepKeys);
  expect(stepLabel(ev("hotkey"), strings)).toBe(strings.stepKeys);
  expect(stepLabel(ev("launch_app"), strings)).toBe(strings.stepOpenApp);
  expect(stepLabel(ev("get_window_state"), strings)).toBe(strings.stepReadWindow);
  expect(stepLabel(ev("list_windows"), strings)).toBe(strings.stepListWindows);
  expect(stepLabel(ev("smooth_scroll"), strings)).toBe(strings.stepScroll);
  expect(stepLabel(ev("screenshot"), strings)).toBe(strings.stepScreenshot);
  expect(stepLabel(ev("custom_helper_tool"), strings)).toBe("Custom helper tool");
  expect(stepLabel(ev("", "observe_state"), strings)).toBe("Observe state");
  expect(stepLabel(ev(undefined, "act"), strings)).toBe("Act");
});
