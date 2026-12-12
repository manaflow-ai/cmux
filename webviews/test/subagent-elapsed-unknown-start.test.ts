// cmux#65887: many subagent rows read "0s" while they ran for minutes. A subagent whose start no
// record said (history a resumed Codex thread replays: spawn and end a few ms apart with no times;
// or one first met through a record with no `startedAt` or `elapsedMs`) took the moment the page
// first read it as its start. Its time is unknown: no line, group, card or panel shows one.
import { describe, expect, test } from "bun:test";
import { SubagentFold, type Event } from "../src/agent-session/acpmux/subagents/subagentFold";
import { groupElapsed, knownElapsed, subagentTime } from "../src/agent-session/acpmux/subagents/subagentGroupModel";
import { itemStart } from "../src/agent-session/acpmux/subagents/runningTray";

let seq = 0;
function feed(fold: SubagentFold, at: number, kind: string, update: any, subagents: unknown[]) {
  seq += 1;
  const event: Event = {
    seq,
    at,
    kind,
    msg: { method: "session/update", params: { update, _meta: { acpmux: { subagents } } } },
  };
  fold.reduce(event, update);
}
const spawn = { sessionUpdate: "subagent_spawned" };
const state = { sessionUpdate: "subagent_state_update" };
const progress = { sessionUpdate: "subagent_progress" };
const T = 1_795_000_000_000;

function fold() {
  const f = new SubagentFold();
  f.chat = "chat";
  f.session = "chat";
  return f;
}

describe("subagent time with an unknown start (cmux#65887)", () => {
  test("a Codex thread's replayed history shows no time, never 0s", () => {
    const f = fold();
    feed(f, T, "subagent_spawned.replay", spawn, [
      { id: "review", name: "review", parent: null, state: "running", task: "review" },
    ]);
    feed(f, T + 100, "subagent_state_update.replay", state, [{ id: "review", parent: null, state: "completed" }]);
    const [agent] = f.all();
    expect(agent?.state).toBe("completed");
    expect(agent?.startUnknown).toBe(true);
    expect(subagentTime(agent!, T + 60_000)).toBeUndefined();
    expect(knownElapsed(agent!, T + 60_000)).toBeUndefined();
    expect(groupElapsed([agent!], T + 60_000)).toBeUndefined();
    expect(itemStart({ kind: "agent", agent: agent! } as never)).toBeUndefined();
  });

  test("a replayed spawn stamped with the replay's own clock is still unknown", () => {
    const f = fold();
    feed(f, T, "subagent_spawned.replay", spawn, [
      { id: "a", name: "a", parent: null, state: "running", startedAt: T - 3 },
    ]);
    expect(f.all()[0]?.startUnknown).toBe(true);
  });

  test("a replayed spawn that carries its real start keeps it", () => {
    const f = fold();
    feed(f, T, "subagent_spawned.replay", spawn, [
      { id: "a", name: "a", parent: null, state: "running", startedAt: T - 600_000 },
    ]);
    const [agent] = f.all();
    expect(agent?.startUnknown).toBeUndefined();
    expect(subagentTime(agent!, T)).toBe("10m");
  });

  test("a running subagent first met mid-run shows no time until a record says its start", () => {
    const f = fold();
    feed(f, T, "subagent_state_update", state, [{ id: "w", name: "worker", parent: null, state: "running" }]);
    const [agent] = f.all();
    expect(agent?.startUnknown).toBe(true);
    // It runs: before the fix its line counted from this moment, "0s" for one 5 minutes in.
    expect(subagentTime(agent!, T + 500)).toBeUndefined();
    feed(f, T + 1_000, "subagent_progress", progress, [
      { id: "w", parent: null, state: "running", startedAt: T - 300_000 },
    ]);
    const known = f.all()[0]!;
    expect(known.startUnknown).toBeUndefined();
    expect(known.startedAt).toBe(T - 300_000);
    expect(subagentTime(known, T + 1_000)).toBe("5m 1s");
  });

  test("a progress's elapsedMs gives a start", () => {
    const f = fold();
    feed(f, T, "subagent_progress", progress, [
      { id: "p", name: "p", parent: null, state: "running", elapsedMs: 45_000 },
    ]);
    const [agent] = f.all();
    expect(agent?.startUnknown).toBeUndefined();
    expect(subagentTime(agent!, T)).toBe("45s");
  });

  test("a live spawn counts from its record and ticks", () => {
    const f = fold();
    feed(f, T, "subagent_spawned", spawn, [{ id: "l", name: "live", parent: null, state: "running" }]);
    const [agent] = f.all();
    expect(agent?.startUnknown).toBeUndefined();
    expect(subagentTime(agent!, T)).toBe("0s");
    expect(subagentTime(agent!, T + 42_000)).toBe("42s");
    expect(groupElapsed([agent!], T + 42_000)).toBe(42_000);
  });

  test("a group times only the subagents whose start it knows", () => {
    const f = fold();
    feed(f, T - 120_000, "subagent_spawned", spawn, [{ id: "known", name: "k", parent: null, state: "running" }]);
    feed(f, T, "subagent_state_update", state, [{ id: "late", name: "l", parent: null, state: "running" }]);
    expect(groupElapsed(f.all(), T + 1_000)).toBe(121_000);
  });
});
