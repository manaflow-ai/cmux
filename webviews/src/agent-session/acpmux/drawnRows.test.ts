import { expect, test } from "bun:test";
import type { AcpmuxActivity, AcpmuxRow, AcpmuxSnapshot } from "./model";
import { WORKED } from "./conversation/turns";
import { changeHidden, drewRunningTurn, hiddenUnderFold } from "./drawnRows";
import { sameButRows } from "./liveToolOutput";
import { markOneRowChange } from "./rowChanges";

const user: AcpmuxRow = { id: "u1", version: 1, at: 1, kind: "user" };
const call = (id: string, status: string): AcpmuxRow => ({
  id,
  version: status === "completed" ? 2 : 1,
  at: 2,
  kind: "activity",
  items: [{ kind: "tool", tool: { id, title: `Read ${id}`, kind: "read", status } } as unknown as AcpmuxActivity],
});
const header = (foldOpen: boolean): AcpmuxRow => ({
  id: "worked-u1",
  version: 1,
  at: 1,
  kind: WORKED,
  turnPhase: "running",
  foldOpen,
});
const line: AcpmuxRow = { id: "thinking-live", version: 1, at: 3, kind: "thinking" } as AcpmuxRow;

test("a row of the running turn the closed fold leaves undrawn is hidden", () => {
  drewRunningTurn([user, header(false), line]);
  const rows = [user, call("c1", "in_progress")];
  expect(hiddenUnderFold(rows, 1)).toBe(true);
  const previous = { rows } as AcpmuxSnapshot;
  const next = { rows: [user, call("c1", "completed")] } as AcpmuxSnapshot;
  markOneRowChange(next.rows, previous.rows, 1);
  expect(changeHidden(previous, next)).toBe(true);
});

test("the open fold, a drawn row, or a row before a later prompt is not hidden", () => {
  const rows = [user, call("c1", "in_progress")];
  drewRunningTurn([user, header(true), line]);
  expect(hiddenUnderFold(rows, 1)).toBe(false);
  // A call waiting on its permission keeps its own row under the closed fold: drawn, so not hidden.
  drewRunningTurn([user, header(false), call("c1", "pending"), line]);
  expect(hiddenUnderFold(rows, 1)).toBe(false);
  drewRunningTurn([{ ...user, id: "u2" }, header(false), line]);
  expect(hiddenUnderFold([...rows, { ...user, id: "u2" }], 1)).toBe(false);
});

test("two streamed record kinds in connection read as the same snapshot; a link change does not", () => {
  const rows: AcpmuxRow[] = [];
  const at = (connection: string) => ({ rows, connection }) as unknown as AcpmuxSnapshot;
  expect(sameButRows(at("tool_call"), at("tool_call_update"))).toBe(true);
  expect(sameButRows(at("tool_call_update"), at("agent_thought_chunk"))).toBe(true);
  expect(sameButRows(at("tool_call"), at("disconnected"))).toBe(false);
  expect(sameButRows(at("attached"), at("tool_call"))).toBe(false);
});

test("a known streaming update reuses the already inspected running-turn suffix", () => {
  drewRunningTurn([user, header(false), line]);
  let reads = 0;
  const suffix = Array.from({ length: 10_000 }, (_, index): AcpmuxRow => ({
    ...call(`suffix-${index}`, "in_progress"),
    get kind() {
      reads += 1;
      return "activity";
    },
  }));
  let before = [user, call("early", "in_progress"), ...suffix];
  expect(hiddenUnderFold(before, 1)).toBe(true);
  reads = 0;
  for (let version = 2; version < 102; version += 1) {
    const after = [...before];
    after[1] = { ...before[1]!, version };
    markOneRowChange(after, before, 1);
    expect(changeHidden({ rows: before } as AcpmuxSnapshot, { rows: after } as AcpmuxSnapshot)).toBe(true);
    before = after;
  }
  expect(reads).toBe(0);
  drewRunningTurn(undefined);
});

test("suffix reuse preserves partial scans and invalidates on prompt changes and paging", () => {
  drewRunningTurn([user, header(false), line]);
  const before = [user, call("early", "in_progress"), call("middle", "in_progress"), call("tail", "in_progress")];
  expect(hiddenUnderFold(before, 3)).toBe(true);
  expect(hiddenUnderFold(before, 1)).toBe(true);

  const prompted = [...before];
  prompted[2] = { ...user, id: "u2" };
  markOneRowChange(prompted, before, 2);
  expect(changeHidden({ rows: before } as AcpmuxSnapshot, { rows: prompted } as AcpmuxSnapshot)).toBe(true);
  expect(hiddenUnderFold(prompted, 1)).toBe(false);
  expect(hiddenUnderFold(prompted, 3)).toBe(true);

  const removed = [...prompted];
  removed[2] = before[2]!;
  markOneRowChange(removed, prompted, 2);
  expect(changeHidden({ rows: prompted } as AcpmuxSnapshot, { rows: removed } as AcpmuxSnapshot)).toBe(true);
  expect(hiddenUnderFold(removed, 1)).toBe(true);
  expect(hiddenUnderFold([call("older", "completed"), ...prompted], 2)).toBe(false);
  expect(hiddenUnderFold([user, call("tail", "completed")], 1)).toBe(true);
  drewRunningTurn(undefined);
});
