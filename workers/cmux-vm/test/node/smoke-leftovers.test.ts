import { describe, expect, it } from "vitest";
import { clearLeftovers, LEFTOVER_MAX_DELETES, leftovers, madeBySmoke, type Machine } from "../../scripts/smoke-leftovers.ts";

const smokeText = import.meta.glob("../../scripts/smoke.ts", { query: "?raw", import: "default", eager: true });

const now = Date.parse("2026-12-26T02:00:00Z");
const id = (n: number) => `vm_${String(n).padStart(26, "0")}`;
const machine = (n: number, hoursOld: number, over: Partial<Machine> = {}): Machine => ({
  id: id(n),
  displayName: `smoke chief ${1000 + n}`,
  createdAt: new Date(now - hoursOld * 3_600_000).toISOString(),
  labels: { role: "chief", purpose: "smoke" },
  ...over,
});

describe("service smoke leftovers", () => {
  it("takes only the smoke's own machines: both labels and the name", () => {
    expect(madeBySmoke(machine(1, 5))).toBe(true);
    for (const other of [
      machine(2, 500, { labels: { role: "chief" } }),
      machine(3, 500, { labels: { purpose: "smoke" } }),
      machine(4, 500, { labels: {} }),
      machine(5, 500, { displayName: "my chief" }),
      machine(6, 500, { displayName: "smoke chief of someone" }),
      machine(7, 500, { displayName: null }),
    ]) {
      expect(madeBySmoke(other)).toBe(false);
      expect(leftovers([other], now)).toEqual([]);
    }
  });

  it("leaves a machine younger than an hour, and one whose date cannot be read", () => {
    expect(leftovers([machine(1, 0.99), machine(2, 9, { createdAt: "?" })], now)).toEqual([]);
    expect(leftovers([machine(3, 1)], now)).toHaveLength(1);
  });

  it("deletes the oldest first and at most the limit", async () => {
    const all = Array.from({ length: 20 }, (_, n) => machine(n, 2 + n));
    const sent: Array<string> = [];
    expect(await clearLeftovers(all, async (vm) => { sent.push(vm); return { status: 204, body: null }; }, { now, log: () => {} })).toBe(LEFTOVER_MAX_DELETES);
    expect(sent).toEqual([19, 18, 17, 16, 15].map(id));
  });

  it("prints count and age before the first delete, without a name, and goes on after a failed delete", async () => {
    const seen: Array<string> = [];
    const mine = [machine(1, 3), machine(2, 2), machine(3, 0.1), machine(4, 90, { displayName: "Someone's machine", labels: { role: "chief" } })];
    const deleted = await clearLeftovers(mine, async (vm) => { seen.push(`delete ${vm}`); return { status: vm === id(1) ? 503 : 204, body: null }; }, { now, log: (line) => { seen.push(line.trim()); } });
    expect(deleted).toBe(1);
    expect(seen.slice(0, 2)).toEqual([
      "machines in the service team: 4, made by this smoke: 3, oldest 3.0 h",
      "leftovers to delete: 2 (the smoke's own, older than 1.0 h, at most 5 a run)",
    ]);
    expect(seen.filter((line) => line.startsWith("delete "))).toEqual([`delete ${id(1)}`, `delete ${id(2)}`]);
    expect(seen.join()).not.toContain("Someone");
  });

  it("goes on when a delete gets no answer", async () => {
    const lines: Array<string> = [];
    const deleted = await clearLeftovers([machine(1, 3), machine(2, 2)], async (vm) => { if (vm === id(1)) throw new Error("timed out"); return { status: 404, body: null }; }, { now, log: (line) => { lines.push(line); } });
    expect(deleted).toBe(1);
    expect(lines.join()).toContain("no answer");
  });

  it("runs in the smoke before the service create, which a full team refuses", () => {
    const smoke = String(Object.values(smokeText)[0]);
    const cleared = smoke.indexOf("await clearLeftovers(");
    expect(cleared).toBeGreaterThan(0);
    expect(cleared).toBeLessThan(smoke.indexOf("displayName: `smoke chief ${runId}`"));
  });

  it("deletes nothing in an empty team", async () => {
    expect(await clearLeftovers([], async () => { throw new Error("no delete expected"); }, { now, log: () => {} })).toBe(0);
  });
});
