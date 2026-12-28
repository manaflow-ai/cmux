// l10n-allow-file: Wave 73 120Hz performance parity and allocation-guard tests.
import { afterEach, describe, expect, test } from "bun:test";
import { acpmuxSend } from "../src/agent-session/acpmux/conversation/acpmuxSends";
import { findMatchesIncremental } from "../src/agent-session/acpmux/conversation/chatFind";
import {
  clearEchoes,
  consumeEcho,
  createEchoRing,
  ECHO_RING_CAPACITY,
  pushEcho,
} from "../src/agent-session/acpmux/markdownFieldModel";
import type { AcpmuxRow, AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { chatPresence, displayName, participant } from "../src/agent-session/acpmux/multiplayer/participants";
import { AcpmuxPerf, type TypingSample, typingSummary } from "../src/agent-session/acpmux/perf";
import type { AcpmuxSessionEntry } from "../src/agent-session/acpmux/sessionList";
import { clearSnapshot, emptySnapshot, SAVED_SESSIONS, savedSessions } from "../src/agent-session/acpmux/snapshotCache";

function makeSession(id: string, activityAt: number, extra: Partial<AcpmuxSessionEntry> = {}): AcpmuxSessionEntry {
  return {
    sessionId: id,
    title: id,
    cwd: "/repo",
    updatedAt: activityAt,
    activityAt,
    ...extra,
  } as AcpmuxSessionEntry;
}

describe("Wave 73 120Hz perf optimizations", () => {
  const originalSessionStorage = Object.getOwnPropertyDescriptor(globalThis, "sessionStorage");

  afterEach(() => {
    if (originalSessionStorage) Object.defineProperty(globalThis, "sessionStorage", originalSessionStorage);
    else delete (globalThis as { sessionStorage?: Storage }).sessionStorage;
  });

  describe("snapshotCache: O(N log K) min-heap top-K selection and guarded deletes", () => {
    test("savedSessions matches stable descending top-K sort with ties and kin preservation", () => {
      const sessions: AcpmuxSessionEntry[] = [];
      for (let i = 0; i < 650; i += 1) {
        // Deliberate tie buckets every 7 items plus out-of-order peaks.
        const ts = i % 13 === 0 ? 10_000 + i : Math.floor(i / 7) * 50;
        sessions.push(makeSession(`s-${i}`, ts));
      }
      // Make an old session the shown session with old parent, old spawnedBy, and an old child.
      sessions[5] = makeSession("s-5", 1, { parentId: "s-2", spawnedBy: "s-3", startedBy: "s-4" });
      sessions[2] = makeSession("s-2", 1);
      sessions[3] = makeSession("s-3", 1);
      sessions[4] = makeSession("s-4", 1);
      sessions[6] = makeSession("s-6", 1, { parentId: "s-5" });

      const snap: AcpmuxSnapshot = { ...emptySnapshot(), sessionId: "s-5", sessions };
      const actual = savedSessions(snap);

      // Reference naive stable-sort implementation.
      const newestIdx = new Set(
        sessions
          .map((entry, index) => ({ at: entry.activityAt ?? entry.updatedAt ?? 0, index }))
          .sort((a, b) => b.at - a.at)
          .slice(0, SAVED_SESSIONS)
          .map(({ index }) => index),
      );
      const expected = sessions.filter((entry, index) => {
        if (newestIdx.has(index)) return true;
        return (
          entry.sessionId === "s-5" ||
          entry.sessionId === "s-2" ||
          entry.sessionId === "s-3" ||
          entry.sessionId === "s-4" ||
          entry.parentId === "s-5" ||
          entry.spawnedBy === "s-5" ||
          entry.startedBy === "s-5"
        );
      });

      expect(actual.map((s) => s.sessionId)).toEqual(expected.map((s) => s.sessionId));

      // Cache hit on shallow-copied sessions array returns exact same saved array reference.
      const again = savedSessions({ ...snap, sessions: sessions.slice() });
      expect(again).toBe(actual);
    });

    test("clearSnapshot skips redundant sessionStorage.removeItem calls when key is absent", () => {
      let removeCalls = 0;
      const store = new Map<string, string>();
      const storage: Storage = {
        get length() {
          return store.size;
        },
        clear() {
          store.clear();
        },
        getItem(key) {
          return store.get(key) ?? null;
        },
        key() {
          return null;
        },
        removeItem(key) {
          removeCalls += 1;
          store.delete(key);
        },
        setItem(key, value) {
          store.set(key, String(value));
        },
      };
      const prevWindow = Object.getOwnPropertyDescriptor(globalThis, "window");
      Object.defineProperty(globalThis, "window", { value: {}, configurable: true, writable: true });
      Object.defineProperty(globalThis, "sessionStorage", { value: storage, configurable: true, writable: true });
      try {
        clearSnapshot();
        expect(removeCalls).toBe(0);
      } finally {
        if (prevWindow) Object.defineProperty(globalThis, "window", prevWindow);
        else delete (globalThis as { window?: unknown }).window;
      }
    });
  });

  describe("perf.ts: single-pass typingSummary, stats, and bounded startState trail", () => {
    test("typingSummary computes all stage percentiles, drops, and defensive copies accurately", () => {
      const samples: TypingSample[] = [
        {
          frame: 8,
          paint: 11,
          listener: 1.5,
          before_input: 2.1,
          edited: 3.4,
          work: 4.5,
          tick: 6.2,
          ahead: 1.8,
          submitted: 14,
          submittedFloor: 10,
          next_frame_ms: 8.33,
          chars: 15,
          key: "a",
        },
        {
          frame: 22,
          paint: 27,
          listener: 2.5,
          work: 6.5,
          next_frame_ms: 25,
          chars: 42,
          key: "b",
        },
        {
          frame: 9,
          paint: 12,
          submitted: 18,
          submittedFloor: 14,
          next_frame_ms: 8.33,
          chars: 19,
          key: "c",
        },
      ];
      const report = typingSummary(samples);
      expect(report.keys).toBe(3);
      expect(report.submitted_keys).toBe(2);
      expect(report.max_chars).toBe(42);
      expect(report.to_frame.max_ms).toBe(22);
      expect(report.to_paint.max_ms).toBe(27);
      expect(report.to_submitted.p50_ms).toBe(18);
      expect(report.to_submitted.max_ms).toBe(18);
      expect(report.to_submitted_floor.max_ms).toBe(14);
      expect(report.to_listener.max_ms).toBe(2.5);
      expect(report.to_work.max_ms).toBe(6.5);
      expect(report.to_before_input.max_ms).toBe(2.1);
      expect(report.to_edited.max_ms).toBe(3.4);
      expect(report.to_tick.max_ms).toBe(6.2);
      expect(report.tick_to_callback.max_ms).toBe(1.8);
      expect(report.dropped_frames).toBeGreaterThan(0);
      expect(report.keys_with_drops).toBeGreaterThan(0);
      // Defensive copy: mutating returned samples does not mutate input.
      report.samples[0]!.frame = 999;
      expect(samples[0]!.frame).toBe(8);
    });

    test("AcpmuxPerf.stats(true) and noteStartState trail preserve exact parity", () => {
      const perf = new AcpmuxPerf();
      perf.enabled = true;
      perf.markFrame(100, false);
      perf.addLayout(2);
      perf.span("rows", 3.25);
      perf.markFrame(116, false);
      perf.addLayout(4);
      perf.span("rows", 5.5);
      perf.span("diff", 1.25);
      perf.markFrame(135, true);

      const s = perf.stats(true) as {
        frames: number;
        blank_frames: number;
        spans: Record<string, { max_ms: number }>;
        samples: Array<{ blank: boolean; spans: Record<string, number> }>;
      };
      expect(s.frames).toBe(2);
      expect(s.blank_frames).toBe(1);
      expect(s.spans.rows?.max_ms).toBe(5.5);
      expect(s.spans.diff?.max_ms).toBe(1.25);
      expect(s.samples.length).toBe(2);
      expect(s.samples[1]?.blank).toBe(true);
      expect(s.samples[1]?.spans.diff).toBe(1.25);

      for (let i = 0; i < 12; i += 1) perf.noteStartState(`state-${i}`, i * 10);
      expect(perf.startStateShown()).toBe("state-11");
      expect(perf.startStateTrail()).toEqual([
        "state-4",
        "state-5",
        "state-6",
        "state-7",
        "state-8",
        "state-9",
        "state-10",
        "state-11",
      ]);
    });
  });

  describe("multiplayer/participants: zero-Array.from displayName and fast chatPresence", () => {
    test("displayName truncates by Unicode codepoints without Array.from allocation", () => {
      const originalFrom = Array.from;
      let arrayFromCalls = 0;
      Array.from = ((...args: Parameters<typeof Array.from>) => {
        arrayFromCalls += 1;
        return originalFrom(...args);
      }) as typeof Array.from;

      try {
        expect(displayName("  Ana\u200B  Ruiz\t ")).toBe("Ana Ruiz");
        expect(displayName("   \u180E\u0007   ")).toBeUndefined();
        // 70 emoji codepoints (140 UTF-16 code units) must truncate cleanly to 64 whole emoji.
        const emojis = "😀".repeat(70);
        const truncated = displayName(emojis)!;
        expect(truncated).toBe("😀".repeat(64));
        expect(truncated.length).toBe(128);
        expect(arrayFromCalls).toBe(0);
      } finally {
        Array.from = originalFrom;
      }

      const person = participant("u-1", "Sam", "https://example.com/a.png", true);
      expect(person).toEqual({ id: "u-1", name: "Sam", avatar: "https://example.com/a.png" });
      expect(chatPresence({ participants: [] })).toEqual({ viewing: [], typing: [] });
      expect(
        chatPresence(
          {
            participants: [
              { id: "owner", name: "Me", viewing: true, typing: true },
              { id: "ana", name: "Ana", viewing: true, typing: true },
              { id: "ana", name: "Ana Duplicate", viewing: true, typing: false },
            ],
          },
          "owner",
        ),
      ).toEqual({
        viewing: [{ id: "ana", name: "Ana" }],
        typing: [{ id: "ana", name: "Ana" }],
      });
    });
  });

  describe("markdownFieldModel: O(1) EchoRing without Array.shift or Array.splice", () => {
    test("handles wraparound, middle consumption, and clear with zero shift/splice calls", () => {
      const originalShift = Array.prototype.shift;
      const originalSplice = Array.prototype.splice;
      let shiftCalls = 0;
      let spliceCalls = 0;
      Array.prototype.shift = function shiftSpy<T>(this: T[]) {
        shiftCalls += 1;
        return originalShift.call(this);
      };
      Array.prototype.splice = function spliceSpy<T>(this: T[], start: number, deleteCount?: number, ...items: T[]) {
        spliceCalls += 1;
        return originalSplice.apply(this, [start, deleteCount as number, ...items]);
      };

      try {
        const ring = createEchoRing();
        for (let i = 0; i < ECHO_RING_CAPACITY + 30; i += 1) {
          pushEcho(ring, `v-${i}`);
        }
        expect(ring.count).toBe(ECHO_RING_CAPACITY);
        // Oldest 30 were evicted.
        expect(consumeEcho(ring, "v-0")).toBe(false);
        expect(consumeEcho(ring, "v-29")).toBe(false);
        // Consuming v-40 drops v-30..v-40 and retains v-41..v-93.
        expect(consumeEcho(ring, "v-40")).toBe(true);
        expect(ring.count).toBe(ECHO_RING_CAPACITY - 11);
        expect(consumeEcho(ring, "v-35")).toBe(false);
        expect(consumeEcho(ring, "v-93")).toBe(true);
        expect(ring.count).toBe(0);

        pushEcho(ring, "draft-a");
        pushEcho(ring, "draft-b");
        clearEchoes(ring);
        expect(ring.count).toBe(0);
        expect(consumeEcho(ring, "draft-a")).toBe(false);

        expect(shiftCalls).toBe(0);
        expect(spliceCalls).toBe(0);
      } finally {
        Array.prototype.shift = originalShift;
        Array.prototype.splice = originalSplice;
      }
    });
  });

  describe("conversation/acpmuxSends: zero-shift echo flag parsing", () => {
    test("parses echo flags and printf pipelines with zero Array.prototype.shift calls", () => {
      const originalShift = Array.prototype.shift;
      let shiftCalls = 0;
      Array.prototype.shift = function shiftSpy<T>(this: T[]) {
        shiftCalls += 1;
        return originalShift.call(this);
      };

      try {
        const echoed = acpmuxSend("echo -n -E hello world | acpmux send sess-1 -");
        expect(echoed?.target).toBe("sess-1");
        expect(echoed?.text).toBe("hello world");

        const printed = acpmuxSend("printf 'line1\\nline2\\t!' | acpmux send sess-2 -");
        expect(printed?.target).toBe("sess-2");
        expect(printed?.text).toBe("line1\nline2\t!");

        expect(shiftCalls).toBe(0);
      } finally {
        Array.prototype.shift = originalShift;
      }
    });
  });

  describe("conversation/chatFind: zero-spread multi-item and multi-diff search", () => {
    test("finds matches across activity titles, outputs, and multiple diffs in order", () => {
      const rows = [
        {
          id: "row-1",
          kind: "activity",
          items: [
            {
              id: "item-1",
              kind: "tool",
              text: "",
              tool: {
                toolCallId: "tc-1",
                title: "Edit foo.ts",
                kind: "edit",
                status: "completed",
                diffs: [
                  { path: "foo.ts", oldText: "old", newText: "needle alpha" },
                  { path: "bar.ts", oldText: "old", newText: "needle beta" },
                ],
              },
            },
            {
              id: "item-2",
              kind: "thought",
              text: "checking needle gamma",
            },
          ],
        },
      ] as unknown as AcpmuxRow[];

      const result = findMatchesIncremental(rows, "needle");
      expect(result.matches).toEqual([
        { rowIndex: 0, rowId: "row-1", occurrence: 0 },
        { rowIndex: 0, rowId: "row-1", occurrence: 1 },
        { rowIndex: 0, rowId: "row-1", occurrence: 2 },
      ]);
    });
  });
});
