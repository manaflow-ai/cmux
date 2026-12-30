// l10n-allow-file: differential and regression tests for incremental live-turn shaping.
import { describe, expect, test } from "bun:test";
import { TURN_RETRY, layoutConversation, type AcpmuxRow, type RowHeights } from "../src/agent-session/acpmux/model";
import {
  liveTurnShapes,
  turnHeaderId,
  turnViewFrom,
  type TurnView,
} from "../src/agent-session/acpmux/conversation/turns";
import { keptPrefix } from "../src/agent-session/acpmux/conversation/prefixFlatMap";
import { subagentRowsFrom } from "../src/agent-session/acpmux/subagents/subagentRows";
import { SILENT_MS } from "../src/agent-session/acpmux/conversation/thinkingModel";
import { activity, assistant, summary, thought, tool, user } from "../src/gallery/fixtures/acpmux";

const START = 1_700_000_000_000;

function stripInternal(view: TurnView) {
  const { _live: _ignored, reusedRows: _reused, ...rest } = view;
  return rest;
}

function assertMatchesFull(
  rows: readonly AcpmuxRow[],
  open: Set<string>,
  options: Parameters<typeof turnViewFrom>[2],
  incremental: TurnView,
): void {
  const fresh = turnViewFrom(rows, open, options);
  expect(stripInternal(incremental)).toEqual(stripInternal(fresh));
}

function makeSeededRng(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (Math.imul(state, 1_664_525) + 1_013_904_223) >>> 0;
    return state / 0x1_0000_0000;
  };
}

describe("liveTurnIncremental: differential parity with full turnViewFrom", () => {
  test("long coordinator turn with tools, replies, and incoming messages matches full pass on every step", () => {
    const prompt = user("Coordinate the lanes until they all land.", 0, { id: "live-user", at: START });
    const open = new Set<string>();
    const options = { working: true, turnStartedAtMs: START, now: START + 120_000 };

    let rows: AcpmuxRow[] = [
      prompt,
      activity([tool("gh pr checks 0", "execute", "completed", { command: "gh pr checks 0", output: "ok" })], 0, {
        id: "call-0",
        at: START + 1_000,
      }),
    ];
    let view = turnViewFrom(rows, open, options);
    expect(view._live).toBeDefined();

    for (let i = 1; i <= 80; i += 1) {
      const at = START + (i + 1) * 1_000;
      let nextRow: AcpmuxRow;
      if (i % 10 === 9) {
        const text = `Lane ${i} merged, CI green.`;
        nextRow = user(text, 0, {
          id: `incoming-${i}`,
          at,
          incoming: {
            kind: "message",
            message: { name: `lane-${i}`, text, raw: `lane-${i} -> coordinator: ${text}` },
          },
          continues: true,
        });
      } else if (i % 4 === 3) {
        nextRow = assistant(`Lane ${i} is green; proceeding.`, 0, { id: `reply-${i}`, at });
      } else {
        nextRow = activity(
          [tool(`gh pr checks ${i}`, "execute", "completed", { command: `gh pr checks ${i}`, output: "ok" })],
          0,
          { id: `call-${i}`, at },
        );
      }

      const prevRows = view.rows;
      rows = [...rows, nextRow];
      view = turnViewFrom(rows, open, options, view);
      expect(view._live).toBeDefined();
      assertMatchesFull(rows, open, options, view);

      // Output prefix must be noted so downstream passes see unchanged rows immediately.
      expect(keptPrefix(prevRows, view.rows)).toBeGreaterThanOrEqual(prevRows.length - 1);
    }
  });

  test("continuationStart shift (assistant reply directly followed by incoming message) updates header and line identically", () => {
    const prompt = user("Watch the fleet.", 0, { id: "cont-user", at: START });
    const open = new Set<string>();
    const options = { working: true, turnStartedAtMs: START, clockOffset: 250, now: START + 50_000 };

    let rows: AcpmuxRow[] = [
      prompt,
      activity([tool("status", "execute", "completed", { command: "status" })], 0, { id: "c1", at: START + 1_000 }),
    ];
    let view = turnViewFrom(rows, open, options);
    expect(view._live).toBeDefined();

    // Append an assistant reply, then immediately an incoming message (triggers continuationStart bump!).
    rows = [...rows, assistant("All quiet.", 0, { id: "a1", at: START + 2_000 })];
    view = turnViewFrom(rows, open, options, view);
    expect(view._live).toBeDefined();
    assertMatchesFull(rows, open, options, view);

    const text = "Worker 2 finished.";
    rows = [
      ...rows,
      user(text, 0, {
        id: "in1",
        at: START + 10_000,
        incoming: { kind: "message", message: { name: "worker-2", text, raw: `worker-2 -> main: ${text}` } },
        continues: true,
      }),
    ];
    view = turnViewFrom(rows, open, options, view);
    expect(view._live).toBeDefined();
    assertMatchesFull(rows, open, options, view);

    // Follow with another tool call after the shifted continuationStart.
    rows = [
      ...rows,
      activity([tool("verify", "execute", "completed", { command: "verify" })], 0, { id: "c2", at: START + 11_000 }),
    ];
    view = turnViewFrom(rows, open, options, view);
    expect(view._live).toBeDefined();
    assertMatchesFull(rows, open, options, view);
  });

  test("in-place streaming assistant updates reuse the tail checkpoint and match full pass", () => {
    const prompt = user("Summarize changes.", 0, { id: "stream-user", at: START });
    const open = new Set<string>();
    const options = { working: true, turnStartedAtMs: START, turnModelHeardAtMs: START + 3_000, now: START + 20_000 };

    let rows: AcpmuxRow[] = [
      prompt,
      activity([tool("read", "read", "completed")], 0, { id: "c1", at: START + 1_000 }),
      assistant("First", 0, { id: "a1", version: 1, at: START + 2_000, streaming: true }),
    ];
    let view = turnViewFrom(rows, open, options);
    expect(view._live?.beforeLast).toBeDefined();

    for (let v = 2; v <= 10; v += 1) {
      const prevRows = view.rows;
      rows = [
        ...rows.slice(0, -1),
        assistant(`First chunk ${v}`, 0, { id: "a1", version: v, at: START + 2_000 + v * 100, streaming: v < 10 }),
      ];
      view = turnViewFrom(rows, open, options, view);
      expect(view._live).toBeDefined();
      assertMatchesFull(rows, open, options, view);
      expect(keptPrefix(prevRows, view.rows)).toBe(prevRows.length - 2);
    }
  });

  test("thoughts with SILENT_MS gaps and subsequent tool steps preserve exact liveClock phaseAt/heardAt", () => {
    const prompt = user("Think carefully.", 0, { id: "think-user", at: START });
    const open = new Set<string>();
    const options = { working: true, turnStartedAtMs: START, now: START + SILENT_MS * 4 };

    let rows: AcpmuxRow[] = [
      prompt,
      activity([tool("ls", "execute", "completed", { command: "ls" })], 0, { id: "c1", at: START + 1_000 }),
    ];
    let view = turnViewFrom(rows, open, options);
    expect(view._live).toBeDefined();

    // Thought after a silence >= SILENT_MS moves phaseAt forward.
    rows = [
      ...rows,
      activity(
        [
          thought("Analyzing trace", {
            startedAt: START + 1_000 + SILENT_MS + 500,
            endedAt: START + 1_000 + SILENT_MS + 2_000,
          }),
        ],
        0,
        {
          id: "t1",
          at: START + 1_000 + SILENT_MS + 500,
        },
      ),
    ];
    view = turnViewFrom(rows, open, options, view);
    assertMatchesFull(rows, open, options, view);

    // Another thought shortly after, then a completed tool call that advances `step` past both thoughts.
    rows = [
      ...rows,
      activity(
        [
          thought("Checking diff", {
            startedAt: START + 1_000 + SILENT_MS + 2_500,
            endedAt: START + 1_000 + SILENT_MS + 3_000,
          }),
        ],
        0,
        {
          id: "t2",
          at: START + 1_000 + SILENT_MS + 2_500,
        },
      ),
    ];
    view = turnViewFrom(rows, open, options, view);
    assertMatchesFull(rows, open, options, view);

    rows = [
      ...rows,
      activity([tool("git diff", "execute", "completed", { command: "git diff" })], 0, {
        id: "c2",
        at: START + 1_000 + SILENT_MS + 5_000,
      }),
    ];
    view = turnViewFrom(rows, open, options, view);
    assertMatchesFull(rows, open, options, view);
  });

  test("multi-turn chat with earlier completed turn, dated boundary, and trayAgents matches full pass", () => {
    const open = new Set<string>();
    const options = { working: true, turnStartedAtMs: START + 4_000_000, trayAgents: 2, now: START + 5_000_000 };

    let rows: AcpmuxRow[] = [
      user("First turn", 0, { id: "u1", at: START }),
      assistant("Done with first turn.", 0, { id: "a1", at: START + 2_000 }),
      summary(0, { id: "s1", at: START + 3_000, status: "completed", durationMs: 3_000 }),
      user("Second live turn", 0, { id: "u2", at: START + 4_000_000 }),
      activity([tool("build", "execute", "completed", { command: "build" })], 0, { id: "c1", at: START + 4_001_000 }),
    ];
    let view = turnViewFrom(rows, open, options);
    expect(view._live).toBeDefined();

    rows = [
      ...rows,
      assistant("Progress update", 0, { id: "a2", at: START + 4_002_000 }),
      activity([tool("test", "execute", "completed", { command: "test" })], 0, { id: "c2", at: START + 4_003_000 }),
    ];
    view = turnViewFrom(rows, open, options, view);
    expect(view._live).toBeDefined();
    assertMatchesFull(rows, open, options, view);
  });

  test("gracefully bails out to full pass on every structural edge case", () => {
    const prompt = user("Run checks.", 0, { id: "edge-user", at: START });
    const open = new Set<string>();
    const options = { working: true, turnStartedAtMs: START, now: START + 60_000 };

    const baseRows: AcpmuxRow[] = [
      prompt,
      activity([tool("init", "execute", "completed", { command: "init" })], 0, { id: "c0", at: START + 1_000 }),
      assistant("Starting.", 0, { id: "a0", at: START + 2_000 }),
    ];
    const baseView = turnViewFrom(baseRows, open, options);
    expect(baseView._live).toBeDefined();

    const edgeCases: { label: string; next: AcpmuxRow[]; nextOpen?: Set<string>; nextOpts?: typeof options }[] = [
      {
        label: "final_answer",
        next: [
          ...baseRows,
          assistant("Final result.", 0, { id: "af", at: START + 3_000, assistantPhase: "final_answer" }),
        ],
      },
      {
        label: "turnSummary",
        next: [...baseRows, summary(0, { id: "sum", at: START + 3_000, status: "completed", durationMs: 3_000 })],
      },
      {
        label: "person steer",
        next: [...baseRows, user("Actually check foo too", 0, { id: "steer1", at: START + 3_000, continues: true })],
      },
      {
        label: "running tool",
        next: [
          ...baseRows,
          activity([tool("cargo test", "execute", "running", { command: "cargo test" })], 0, {
            id: "cr",
            at: START + 3_000,
          }),
        ],
      },
      {
        label: "awaiting permission tool",
        next: [
          ...baseRows,
          activity([tool("rm", "execute", "awaiting_permission", { command: "rm" })], 0, {
            id: "cp",
            at: START + 3_000,
          }),
        ],
      },
      {
        label: "back-to-back incoming messages",
        next: [
          ...baseRows,
          user("m1", 0, {
            id: "m1",
            at: START + 3_000,
            continues: true,
            incoming: { kind: "message", message: { name: "a", text: "m1", raw: "a -> main: m1" } },
          }),
          user("m2", 0, {
            id: "m2",
            at: START + 4_000,
            continues: true,
            incoming: { kind: "message", message: { name: "b", text: "m2", raw: "b -> main: m2" } },
          }),
        ],
      },
      {
        label: "TURN_RETRY row",
        next: [
          ...baseRows,
          {
            id: TURN_RETRY,
            version: 1,
            at: START + 3_000,
            kind: "activity",
            retry: { attempt: 1, reason: "timeout" },
          } as AcpmuxRow,
        ],
      },
      {
        label: "compaction row",
        next: [
          ...baseRows,
          {
            id: "cmp1",
            version: 1,
            at: START + 3_000,
            kind: "compaction",
            compaction: { state: "running" },
          } as AcpmuxRow,
        ],
      },
      {
        label: "work fold expanded",
        next: [...baseRows, activity([tool("next", "execute", "completed")], 0, { id: "c1", at: START + 3_000 })],
        nextOpen: new Set([turnHeaderId(prompt.id)]),
      },
      {
        label: "new turn prompt",
        next: [...baseRows, user("Brand new prompt", 0, { id: "u2", at: START + 3_000 })],
      },
    ];

    for (const tc of edgeCases) {
      const nextOpen = tc.nextOpen ?? open;
      const nextOpts = tc.nextOpts ?? options;
      const got = turnViewFrom(tc.next, nextOpen, nextOpts, baseView);
      assertMatchesFull(tc.next, nextOpen, nextOpts, got);
    }
  });

  test("liveTurnShapes.last() stays synchronized across incremental fast-path updates", () => {
    liveTurnShapes.reset();
    const prompt = user("Check liveTurnShapes.", 0, { id: "shape-user", at: START });
    const open = new Set<string>();
    const options = { working: true, turnStartedAtMs: START, now: START + 30_000 };

    let rows: AcpmuxRow[] = [
      prompt,
      activity([tool("step 1", "execute", "completed", { command: "step 1" })], 0, { id: "c1", at: START + 1_000 }),
    ];
    let view = turnViewFrom(rows, open, options);
    rows = [...rows, assistant("Step 1 done.", 0, { id: "a1", at: START + 2_000 })];
    view = turnViewFrom(rows, open, options, view);
    expect(view._live).toBeDefined();

    const shape = liveTurnShapes.last();
    expect(shape).toBeDefined();
    expect(shape!.user).toBe(prompt);
    expect(shape!.turn).toEqual(rows.slice(1));
    expect(liveTurnShapes.reshape(shape!, shape!.turn)).toEqual([...shape!.shaped]);
  });

  test("randomized differential fuzz across 250 mixed appends, streaming edits, and downstream layout/subagents", () => {
    const rng = makeSeededRng(20261225);
    const prompt = user("Fuzz coordinator turn.", 0, { id: "fuzz-user", at: START });
    const open = new Set<string>();
    const options = { working: true, turnStartedAtMs: START, now: START + 1_000_000 };

    let rows: AcpmuxRow[] = [
      prompt,
      activity([tool("boot", "execute", "completed", { command: "boot" })], 0, { id: "boot", at: START + 1_000 }),
    ];
    let view = turnViewFrom(rows, open, options);
    let subagents = subagentRowsFrom(view.rows, open);
    const known: RowHeights = new WeakMap();
    let layout = layoutConversation(subagents.rows, 720, new Map(), undefined, known);

    let seq = 1;
    let time = START + 2_000;
    for (let step = 0; step < 250; step += 1) {
      time += 500 + Math.floor(rng() * 3_000);
      const roll = rng();
      const last = rows[rows.length - 1]!;
      if (roll < 0.2 && last.kind === "assistant") {
        // In-place streaming update of tail assistant reply.
        rows = [
          ...rows.slice(0, -1),
          assistant(`${last.text} +${step}`, 0, { id: last.id, version: last.version + 1, at: time }),
        ];
      } else if (roll < 0.6) {
        seq += 1;
        rows = [
          ...rows,
          activity([tool(`cmd-${seq}`, "execute", "completed", { command: `cmd-${seq}`, output: "ok" })], 0, {
            id: `act-${seq}`,
            at: time,
          }),
        ];
      } else if (roll < 0.85) {
        seq += 1;
        rows = [...rows, assistant(`Reply ${seq}`, 0, { id: `rep-${seq}`, at: time })];
      } else {
        seq += 1;
        const text = `Notice ${seq}`;
        rows = [
          ...rows,
          user(text, 0, {
            id: `inc-${seq}`,
            at: time,
            incoming: { kind: "message", message: { name: `lane-${seq}`, text, raw: `lane-${seq} -> main: ${text}` } },
            continues: true,
          }),
        ];
      }

      const prevDrawn = subagents.rows;
      view = turnViewFrom(rows, open, options, view);
      subagents = subagentRowsFrom(view.rows, open, subagents);
      layout = layoutConversation(subagents.rows, 720, new Map(), undefined, known, { rows: prevDrawn, layout });

      if (step % 5 === 0 || step === 249) {
        assertMatchesFull(rows, open, options, view);
        const fullLayout = layoutConversation(subagents.rows, 720, new Map(), undefined, new WeakMap());
        expect(layout.totalHeight).toBe(fullLayout.totalHeight);
      }
    }
  });

  test("captureLiveTurnIncrement reads no tool.title on earlier calls (preserves liveWrapUpCard O(1) read bound)", () => {
    let reads = 0;
    const counted = (id: string, at: number): AcpmuxRow => {
      const t = { id, kind: "other", status: "completed" };
      Object.defineProperty(t, "title", { get: () => ((reads += 1), "mcp__docs__read"), enumerable: true });
      return {
        id,
        version: 1,
        at,
        kind: "activity",
        items: [{ id, kind: "tool", text: "", tool: t }],
      } as unknown as AcpmuxRow;
    };
    const prompt = user("Check title reads.", 0, { id: "title-user", at: START });
    const rows: AcpmuxRow[] = [
      prompt,
      ...Array.from({ length: 100 }, (_, i) => counted(`call-${i}`, START + (i + 1) * 1_000)),
      assistant("Done.", 0, { id: "a1", at: START + 200_000 }),
    ];
    const open = new Set<string>();
    const options = { working: true, turnStartedAtMs: START, now: START + 250_000 };

    const view = turnViewFrom(rows, open, options);
    expect(view._live).toBeDefined();

    // Appending a new reply must read 0 earlier tool titles.
    reads = 0;
    const nextRows = [...rows, assistant("More.", 0, { id: "a2", at: START + 201_000 })];
    const nextView = turnViewFrom(nextRows, open, options, view);
    expect(nextView._live).toBeDefined();
    expect(reads).toBe(0);
    assertMatchesFull(nextRows, open, options, nextView);
  });
});
