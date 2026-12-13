import { describe, expect, test } from "bun:test";
import { DAY_JOURNEY_MS, IDLE_JOURNEY_MS, LONG_JOURNEY_MS, STALE_JOURNEY_MS, stalePausedProbeMachines, stalePlacementMachines } from "./cloud-journey";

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

  // Run 49088808412 (2026-12-13 08:46Z): quota_machines 20/20, the placement spares among them 3-19 h old and "idle 0 min"
  // (one of them paused, idle 1 min): their idle clock counts an attached client, so activity never ages them out.
  test("takes a placement-named machine past LONG_JOURNEY_MS whatever its activity", () => {
    expect(ids([
      { id: "vm_attached", name: hex("a"), status: "running", created_at: now - 17.9 * 3_600_000, last_active_at: now },
      { id: "vm_paused_touched", name: hex("b"), status: "paused", created_at: now - LONG_JOURNEY_MS - 60_000, last_active_at: now - 60_000 },
      { id: "vm_long_run", name: hex("c"), status: "running", created_at: now - 7.5 * 3_600_000, last_active_at: now },
    ])).toEqual(["vm_attached", "vm_paused_touched"]);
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

describe("the hourly production journey's paused probe fixtures", () => {
  const now = Date.UTC(2026, 11, 13, 3, 18);
  const old = now - DAY_JOURNEY_MS - 1;
  const scope = {
    backend: "prod", signIn: "oidc", workflow: "manaflow-ai/cmux/.github/workflows/cloud-journey-prod.yml@refs/heads/main",
    user: { id: "test", personal_team: "personal" },
  };
  const row = {
    id: "vm_fixture", creator: "test", team: "personal", name: "Environment setup", status: "paused",
    created_at: old, last_active_at: old, keep: false,
  };

  test("an otherwise full account has room without touching running setups or placements", () => {
    const rows = Array.from({ length: 20 }, (_, i) => ({
      ...row, id: "vm_" + i, status: i < 14 ? "running" : "paused",
      name: i < 14 && i % 2 ? "cmux-" + "a".repeat(40) : "Environment setup",
    }));
    expect(stalePausedProbeMachines(rows, now, scope).map(r => r.id)).toEqual(["vm_14", "vm_15", "vm_16", "vm_17", "vm_18", "vm_19"]);
    for (const name of ["lease-lease_2n5_3eef164f", "chat-0123456789abcdef", "cloud-chats", "cloud-chats-2"]) {
      expect(stalePausedProbeMachines([{ ...row, name, last_active_at: null }], now, scope)).toHaveLength(1);
    }
  });

  test("never extends to password, staging, another workflow or a selected team", () => {
    for (const changed of [
      { signIn: "password" }, { backend: "staging" }, { workflow: undefined }, { workflow: scope.workflow + "-other" },
      { team: "other" }, { user: { id: "", personal_team: "personal" } }, { user: { id: "test", personal_team: "" } },
    ]) expect(stalePausedProbeMachines([row], now, { ...scope, ...changed })).toEqual([]);
  });

  test("keeps other accounts, active, retained, untimed, young, and intentionally parked machines", () => {
    const protectedRows = [
      { creator: "other" }, { team: "shared" }, { id: "" }, { status: "running" }, { status: "pausing" },
      { keep: true }, { keep: undefined }, { deleted_at: old }, { created_at: old + 1 }, { created_at: null },
      { last_active_at: old + 1 }, { last_active_at: undefined }, { last_active_at: NaN },
      { name: "probe-link-connect" }, { name: "Environment setup copy" }, { name: "chat-deadbeef-keep" }, { name: "my machine" },
    ].map(change => ({ ...row, ...change }));
    expect(stalePausedProbeMachines(protectedRows, now, scope)).toEqual([]);
  });
});
