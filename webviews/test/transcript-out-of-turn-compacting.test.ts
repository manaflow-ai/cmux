// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// A compaction that runs with no turn live (after the turn ended, the cache timer's, a chat's first
// record) draws as the same icon-less shimmer live line a running turn's compaction folds into, never
// the note's spinner row (Leo, 2026-11-29: "this is some sort of weird special compact that occurs
// out-of turn that doesnt have the same appearance as the usual non-icon glimmer").
import { expect, test } from "bun:test";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { LIVE_THINKING, THINKING, turnView, turnViewFrom } from "../src/agent-session/acpmux/conversation/turns";

const START = Date.UTC(2026, 10, 29, 2, 0, 0);
const at = (second: number) => START + second * 1000;
const row = (id: string, kind: string, second: number, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at: at(second),
  ...extra,
});
const prompt = row("u-1", "user", 0, { text: "Find every retry loop" });
const reply = row("a-1", "assistant", 2, { text: "Done: three loops." });
const summary = row("s-1", "turnSummary", 3, { status: "completed" });
const running = (extra: Partial<AcpmuxRow["compaction"]> = {}) =>
  row("compaction-9", "compaction", 50, { compaction: { state: "running", ...extra } });
const ids = (rows: readonly AcpmuxRow[]) => rows.map((each) => each.id);

for (const working of [false, true]) {
  for (const [name, rows] of [
    ["after an ended turn", [prompt, reply, summary, running()]],
    ["as the chat's first record", [running()]],
    ["the cache timer's", [prompt, reply, summary, running({ reason: "cache_expiry" })]],
  ] as const) {
    test(`a compaction running ${name} (working ${working}) is the live shimmer line, not a note`, () => {
      const shaped = turnView(rows, new Set(), { working, agentFamily: "claude", now: at(60) });
      const line = shaped.at(-1)!;
      expect(line.kind).toBe(THINKING);
      expect(line.id).toBe(LIVE_THINKING);
      expect(line.liveState).toBe("compacting");
      expect(line.doingAt).toBe(at(50));
      expect(line.liveCompaction).toEqual(rows.at(-1)!.compaction);
      expect(ids(shaped)).not.toContain("compaction-9");
      expect(shaped.filter((each) => each.id === LIVE_THINKING)).toHaveLength(1);
    });
  }
}

test("once it ends its note takes the line's place", () => {
  const before = [prompt, reply, summary, running()];
  const previous = turnViewFrom(before, new Set(), { agentFamily: "claude", now: at(60) });
  const done = row("compaction-9", "compaction", 50, { version: 2, compaction: { state: "completed" } });
  const after = turnViewFrom(
    [prompt, reply, summary, done],
    new Set(),
    { agentFamily: "claude", now: at(70) },
    previous,
  );
  expect(after.rows.at(-1)!.id).toBe("compaction-9");
  expect(ids(after.rows)).not.toContain(LIVE_THINKING);
});

test("a running turn's compaction still folds into its one live line", () => {
  const shaped = turnView([prompt, row("a-1", "assistant", 2, { text: "Looking." }), running()], new Set(), {
    working: true,
    agentFamily: "claude",
    now: at(60),
  });
  expect(shaped.filter((each) => each.id === LIVE_THINKING)).toHaveLength(1);
  expect(shaped.at(-1)!.liveState).toBe("compacting");
  expect(ids(shaped)).not.toContain("compaction-9");
});
