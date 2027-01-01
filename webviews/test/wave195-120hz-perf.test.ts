import { describe, expect, test } from "bun:test";
import { OrderedRows } from "../src/agent-session/acpmux/direct/orderedRows";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";

function makeRow(id: string, at: number, version = 1): AcpmuxRow {
  return {
    id,
    kind: "assistant",
    at,
    version,
    text: id,
  };
}

describe("wave 195 120Hz perf parity", () => {
  test("OrderedRows retain compacts tail in single pass while preserving kept suffix order and indices", () => {
    const store = new OrderedRows();
    store.set("r1", makeRow("r1", 10));
    store.set("r2", makeRow("r2", 20));
    store.set("r3", makeRow("r3", 30));
    store.set("r4", makeRow("r4", 40));
    store.set("r5", makeRow("r5", 50));

    expect(store.sorted().map((r) => r.id)).toEqual(["r1", "r2", "r3", "r4", "r5"]);

    // Drop r2 and r4 while keeping r1, r3, r5
    store.retain((row) => row.id === "r1" || row.id === "r3" || row.id === "r5");
    expect(store.sorted().map((r) => r.id)).toEqual(["r1", "r3", "r5"]);
    expect(store.has("r2")).toBe(false);
    expect(store.has("r4")).toBe(false);

    // Subsequent update to kept row updates cleanly via compacted orderedIndex
    store.set("r5", makeRow("r5", 50, 2));
    expect(store.sorted().map((r) => `${r.id}@${r.version}`)).toEqual(["r1@1", "r3@1", "r5@2"]);
  });
});
