import { expect, it } from "vitest";
import { memoryLedgerStorage, TenantLedger } from "../../src/limits/ledger.ts";
import { TenantId } from "../../src/lib/ids.ts";
import { DEFAULT_DEV_TEST_MAX_SNAPSHOTS, DEFAULT_DEV_TEST_MAX_VMS, DEFAULT_MAX_SNAPSHOTS, DEFAULT_RATE_PER_MINUTE, DEV_TEST_RATE_PER_MINUTE, makeTenantPolicy, NO_VM_COUNT_CAP, PRODUCTION_DEV_TEST_MAX_VMS } from "../../src/policy.ts";

const tenant = (id: string) => TenantId.make(id);

it("gives product and off-production tenants no machine-count cap, and keeps the production smoke tenant and listed quotas capped", () => {
  const policy = makeTenantPolicy({
    environment: "production",
    devTestTenantIds: ["team_smoke"],
    vmQuotas: { team_capped: 3 },
  });
  expect(policy.maxVms(tenant("team_paying"))).toBe(NO_VM_COUNT_CAP);
  // The production smoke tenant stays at 20: a leaked smoke loop there runs on the real account.
  expect(policy.maxVms(tenant("team_smoke"))).toBe(PRODUCTION_DEV_TEST_MAX_VMS);
  expect(PRODUCTION_DEV_TEST_MAX_VMS).toBe(20);
  expect(policy.maxVms(tenant("team_capped"))).toBe(3);
  // Off production every tenant is dev/test, and none has a count cap: reapers and idle pause reclaim leaks.
  expect(DEFAULT_DEV_TEST_MAX_VMS).toBe(NO_VM_COUNT_CAP);
  expect(makeTenantPolicy({ environment: "staging" }).maxVms(tenant("team_paying"))).toBe(NO_VM_COUNT_CAP);
  expect(makeTenantPolicy({ environment: "staging", vmQuotas: { team_capped: 3 } }).maxVms(tenant("team_capped"))).toBe(3);
});

it("admits a product tenant's create past the old 20-machine cap", async () => {
  const ledger = new TenantLedger(memoryLedgerStorage());
  const limit = makeTenantPolicy({ environment: "production" }).maxVms(tenant("team_paying"));
  expect(await ledger.reserve("vm", limit, 500, 0, "past-twenty")).toEqual({ ok: true, reservationId: "past-twenty" });
  expect(await ledger.reserve("vm", 20, 20, 0, "at-twenty")).toEqual({ ok: false });
});

it("admits an off-production team's create past the old 300-machine cap (staging drills hit 300 of 300)", async () => {
  const ledger = new TenantLedger(memoryLedgerStorage());
  const limit = makeTenantPolicy({ environment: "staging" }).maxVms(tenant("team_staging_tests"));
  expect(await ledger.reserve("vm", limit, 20, 0, "twenty-first")).toEqual({ ok: true, reservationId: "twenty-first" });
  expect(await ledger.reserve("vm", limit, 300, 0, "three-hundred-first")).toEqual({
    ok: true,
    reservationId: "three-hundred-first",
  });
  expect(await ledger.reserve("vm", limit, 5000, 0, "far-past")).toEqual({ ok: true, reservationId: "far-past" });
});

it("gives off-production tenants ten times the per-minute rate, and keeps production at the default", () => {
  // cmuxterm-hq#40294: the shared staging test team's drills spent its 60 writes/min and a benchmark's create got 429.
  for (const rateClass of ["read", "write", "create", "exec", "files", "mesh"] as const) {
    expect(makeTenantPolicy({ environment: "production", devTestTenantIds: ["team_smoke"] }).rate(rateClass))
      .toEqual({ perMinute: DEFAULT_RATE_PER_MINUTE[rateClass] });
    expect(makeTenantPolicy({ environment: "staging" }).rate(rateClass))
      .toEqual({ perMinute: DEV_TEST_RATE_PER_MINUTE[rateClass] });
    expect(DEV_TEST_RATE_PER_MINUTE[rateClass]).toBe(DEFAULT_RATE_PER_MINUTE[rateClass] * 10);
  }
  expect(DEFAULT_RATE_PER_MINUTE.write).toBe(60);
  // An explicit ratePerMinute still wins everywhere (tests and overrides).
  expect(makeTenantPolicy({ environment: "staging", ratePerMinute: { write: 5 } }).rate("write")).toEqual({ perMinute: 5 });
});

it("lets a staging team spend past 60 writes in a minute", async () => {
  const ledger = new TenantLedger(memoryLedgerStorage());
  const rule = makeTenantPolicy({ environment: "staging" }).rate("write");
  let ok = 0;
  for (let i = 0; i < 200; i += 1) if ((await ledger.rate("write", rule, 0)).ok) ok += 1;
  expect(ok).toBe(200);
  const prod = makeTenantPolicy({ environment: "production" }).rate("write");
  const prodLedger = new TenantLedger(memoryLedgerStorage());
  let prodOk = 0;
  for (let i = 0; i < 200; i += 1) if ((await prodLedger.rate("write", prod, 0)).ok) prodOk += 1;
  expect(prodOk).toBe(60);
});

it("gives off-production tenants no snapshot-count cap (staging's test team held 100 of 100), and keeps production at 100", async () => {
  expect(makeTenantPolicy({ environment: "production" }).maxSnapshots(tenant("team_paying"))).toBe(DEFAULT_MAX_SNAPSHOTS);
  expect(DEFAULT_MAX_SNAPSHOTS).toBe(100);
  expect(DEFAULT_DEV_TEST_MAX_SNAPSHOTS).toBe(NO_VM_COUNT_CAP);
  const limit = makeTenantPolicy({ environment: "staging" }).maxSnapshots(tenant("team_staging_tests"));
  expect(limit).toBe(NO_VM_COUNT_CAP);
  const ledger = new TenantLedger(memoryLedgerStorage());
  expect(await ledger.reserve("snapshot", limit, 100, 0, "hundred-first")).toEqual({ ok: true, reservationId: "hundred-first" });
  // An explicit maxSnapshots still wins everywhere (tests and overrides).
  expect(makeTenantPolicy({ environment: "staging", maxSnapshots: 1 }).maxSnapshots(tenant("team_staging_tests"))).toBe(1);
});
