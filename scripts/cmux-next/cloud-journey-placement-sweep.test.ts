import { describe, expect, test } from "bun:test";
import { DAY_JOURNEY_MS, IDLE_JOURNEY_MS, LONG_JOURNEY_MS, STALE_JOURNEY_MS, placementCensus, stalePausedProbeMachines, stalePlacementMachines, staleProbeSetupMachines } from "./cloud-journey";

// Run 49206132995 (2026-12-14 03:35Z): quota_machines 19/20, held mostly by `cmux-<40 hex>` machines whose maker the
// holder list could not name. The census line says it from the row's workspace and origin.
describe("placementCensus", () => {
  const now = Date.UTC(2026, 11, 14, 3, 35);
  const hex = (c: string) => `cmux-${c.repeat(40)}`;

  test("names each live placement machine's source: a v2 workspace, another workspace, an origin, else a spare", () => {
    const lines = placementCensus([
      { id: "vm_v2", name: hex("a"), status: "running", created_at: now - 102 * 60_000, last_active_at: now, workspace: "cv2-abc", kind: "user", keep: false },
      { id: "vm_ws", name: hex("b"), status: "paused", created_at: now - 60_000, workspace: "ws_1", kind: "user" },
      { id: "vm_origin", name: hex("c"), status: "running", created_at: now - 60_000, workspace: null, origin: { kind: "workflow", run: "1" } },
      { id: "vm_spare", name: hex("d"), status: "running", created_at: now - 288 * 60_000, last_active_at: now, workspace: null, evict_at: now + 60_000, delete_reason: "idle" },
      { id: "vm_gone", name: hex("e"), status: "deleting", workspace: "cv2-x" },
      { id: "vm_other", name: "Environment setup", status: "running", workspace: "cv2-y" },
    ], now);
    expect(lines).toHaveLength(5);
    expect(lines[0]).toBe(`placement: vm_v2 ${hex("a")} running age 102m idle 0m source v2 workspace cv2-abc origin none kind user keep false evict none`);
    expect(lines[1]).toContain("vm_ws");
    expect(lines[1]).toContain("source workspace workspace ws_1");
    expect(lines[2]).toContain(`source origin workspace none origin {"kind":"workflow","run":"1"}`);
    expect(lines[3]).toContain("age 288m idle 0m source spare");
    expect(lines[3]).toContain(`evict ${new Date(now + 60_000).toISOString()} reason idle`);
    expect(lines[4]).toBe("placement: 4 live by source: v2 1, workspace 1, origin 1, spare 1");
  });

  test("says nothing when no placement-named machine is live", () => {
    expect(placementCensus([{ id: "vm_x", name: "my box", status: "running" }, null], now)).toEqual([]);
  });
});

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

// Run 49092987281 (2026-12-13 09:33Z): quota_machines 20/20, half of it the probe account's own "Environment setup"
// workspace machines aged 2.7-18.8 h, running and "idle 0 min" (an attached client), that no sweep took: the paused
// fixture rule waits 54 h and only for paused ones, and the placement rule takes only `cmux-<40 hex>` names.
describe("the hourly production journey's own leftover Environment setup machines", () => {
  const now = Date.UTC(2026, 11, 13, 9, 33);
  const scope = {
    backend: "prod", signIn: "oidc", workflow: "manaflow-ai/cmux/.github/workflows/cloud-journey-prod.yml@refs/heads/main",
    user: { id: "test", personal_team: "personal" },
  };
  const row = {
    id: "vm_setup", creator: "test", team: "personal", name: "Environment setup", status: "running",
    created_at: now - 2.7 * 3_600_000, last_active_at: now, keep: false,
  };
  const ids = (rows: any[], s: any = scope) => staleProbeSetupMachines(rows, now, s).map((m) => m.id);

  test("takes the account's own setups past every running leg, whatever their state or activity", () => {
    expect(ids([
      { ...row, id: "vm_running_attached", created_at: now - STALE_JOURNEY_MS - 60_000 },
      { ...row, id: "vm_day_old", created_at: now - 18.8 * 3_600_000, last_active_at: now - 60_000 },
      { ...row, id: "vm_paused", status: "paused", created_at: now - 8.3 * 3_600_000, last_active_at: null },
      { ...row, id: "vm_failed", status: "failed", created_at: now - STALE_JOURNEY_MS - 1 },
    ])).toEqual(["vm_running_attached", "vm_day_old", "vm_paused", "vm_failed"]);
  });

  test("leaves a setup a running leg may still hold, and anything not provably the account's own", () => {
    expect(ids([
      row,
      { ...row, created_at: now - STALE_JOURNEY_MS + 60_000 },
      { ...row, created_at: null }, { ...row, created_at: undefined }, { ...row, created_at: NaN },
      { ...row, created_at: now - DAY_JOURNEY_MS, creator: "other" },
      { ...row, created_at: now - DAY_JOURNEY_MS, team: "shared" },
      { ...row, created_at: now - DAY_JOURNEY_MS, keep: true },
      { ...row, created_at: now - DAY_JOURNEY_MS, keep: undefined },
      { ...row, created_at: now - DAY_JOURNEY_MS, deleted_at: now - 1 },
      { ...row, created_at: now - DAY_JOURNEY_MS, status: "deleting" },
      { ...row, created_at: now - DAY_JOURNEY_MS, status: "deleted" },
      { ...row, created_at: now - DAY_JOURNEY_MS, id: "" },
      { ...row, created_at: now - DAY_JOURNEY_MS, name: "Environment setup copy" },
      { ...row, created_at: now - DAY_JOURNEY_MS, name: "cmux-" + "a".repeat(40) },
      { ...row, created_at: now - DAY_JOURNEY_MS, name: "my machine" },
    ])).toEqual([]);
  });

  test("never extends to password, staging, another workflow or a selected team", () => {
    const old = { ...row, created_at: now - DAY_JOURNEY_MS };
    for (const changed of [
      { signIn: "password" }, { backend: "staging" }, { workflow: undefined }, { workflow: scope.workflow + "-other" },
      { team: "other" }, { user: { id: "", personal_team: "personal" } }, { user: { id: "test", personal_team: "" } },
    ]) expect(ids([old], { ...scope, ...changed })).toEqual([]);
  });
});
