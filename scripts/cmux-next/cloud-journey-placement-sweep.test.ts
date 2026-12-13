import { describe, expect, test } from "bun:test";
import { IDLE_JOURNEY_MS, STALE_JOURNEY_MS, stalePlacementMachines } from "./cloud-journey";

// Run 46569132736 (journey-production): quota_headroom used 8/5, held by 18 live `cmux-<40 hex>` machines aged
// 3.4-3.7 h (running with no activity time, paused, failed) that no sweep took.
describe("stalePlacementMachines", () => {
  const now = Date.UTC(2026, 11, 1, 3, 31);
  const hex = (c: string) => `cmux-${c.repeat(40)}`;
  const ids = (rows: any[]) => stalePlacementMachines(rows, now).map((m) => m.id);
  const old = now - STALE_JOURNEY_MS - 20 * 60_000;

  test("takes placement-named leftovers past the bound: running with no activity time, paused idle, failed", () => {
    expect(ids([
      { id: "vm_run", name: hex("a"), status: "running", created_at: old },
      { id: "vm_paused", name: hex("b"), status: "paused", created_at: new Date(old).toISOString(), last_active_at: now - 2.6 * 3_600_000 },
      { id: "vm_failed", name: hex("c"), status: "failed", created_at: old, last_active_at: now - 60_000 },
    ])).toEqual(["vm_run", "vm_paused", "vm_failed"]);
  });

  test("leaves young, active, deleted, untimed and other-named machines", () => {
    expect(ids([
      { id: "vm_young", name: hex("a"), status: "running", created_at: now - STALE_JOURNEY_MS + 60_000 },
      { id: "vm_active", name: hex("b"), status: "running", created_at: old, last_active_at: now - IDLE_JOURNEY_MS + 60_000 },
      { id: "vm_deleting", name: hex("c"), status: "deleting", created_at: old },
      { id: "vm_untimed", name: hex("d"), status: "paused" },
      { id: "vm_short", name: "cmux-0ed8d3eb", status: "paused", created_at: old },
      { id: "vm_upper", name: `cmux-${"A".repeat(40)}`, status: "paused", created_at: old },
      { id: "vm_person", name: "my dev box", status: "paused", created_at: old },
      { id: "vm_journey", name: "cloud journey auto jr-mwzf7mv7", status: "paused", created_at: old },
    ])).toEqual([]);
  });
});
