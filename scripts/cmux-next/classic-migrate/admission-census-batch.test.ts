import { afterAll, beforeAll, describe, expect, test } from "bun:test"
import { existsSync, mkdtempSync, readdirSync, readFileSync, rmSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { admit, cloudPlanId, DEFAULT_MACHINE, effectiveSize, emailDomain, NEXT_SIZE_LIMITS, nextPlanFor } from "./admission.ts"
import { admittedPlan, admissionsOf, isTestSubject, runBatch, testEmailFor } from "./batch.ts"
import { rollback } from "./apply.ts"
import { Ledger } from "./ledger.ts"
import { buildCensus, readCensusInput, renderCensusMarkdown, ruleShape, subjectsOf, verdictOf, type CensusVmRow } from "./census.ts"
import type { PlatformImports } from "./clients.ts"
import { noEmail, renderChecks, sameManifest, verdict, writeWorkspaceScript, manifestScript, type Check } from "./e2e.ts"
import { buildPlan } from "./plan.ts"
import { assertSelectOnly, fixtureSource, ReadOnlyViolation, withReadOnlyTransaction, type ClassicSource, type ClassicVm, type FixtureFile, type PgConnection, type SubjectRows } from "./source.ts"

const PROJECT = "00000000-0000-4000-8000-0000000057a6"
const GiB = 1024

let tmp: string
beforeAll(() => {
  tmp = mkdtempSync(join(tmpdir(), "classic-migrate-acb-"))
})
afterAll(() => rmSync(tmp, { recursive: true, force: true }))

const vm = (over: Partial<ClassicVm> = {}): ClassicVm => ({
  id: "c0000001-0000-4000-8000-000000000001",
  user_id: "u1",
  owner_team_id: "u1",
  billing_team_id: null,
  provider: "freestyle",
  provider_vm_id: "fsvm1",
  display_name: "box",
  slug: null,
  image_id: "img",
  image_version: null,
  status: "running",
  destroyed_at: null,
  provider_metadata: { cmuxResourceReservation: { vcpus: 4, memoryMb: 8192, diskMb: 32768 } },
  ...over,
})

describe("admission: a pinned copy of cmux-platform Plan.ts", () => {
  test("the size rows are the platform's (Plan.ts PAID_PLAN_LIMITS at 399c50288)", () => {
    // Edit these only together with the platform: a drift here makes the preflight lie.
    expect(NEXT_SIZE_LIMITS["pro"]).toEqual({ memory_options_mb: [4 * GiB, 8 * GiB, 16 * GiB], locked_memory_options_mb: [], max_cpu: 8, max_disk_mb: 128 * GiB })
    expect(NEXT_SIZE_LIMITS["go"]).toEqual(NEXT_SIZE_LIMITS["pro"]!)
    expect(NEXT_SIZE_LIMITS["team"]).toEqual(NEXT_SIZE_LIMITS["pro"]!)
    expect(NEXT_SIZE_LIMITS["max"]!.memory_options_mb).toEqual([4 * GiB, 8 * GiB, 16 * GiB, 32 * GiB, 64 * GiB])
    expect(NEXT_SIZE_LIMITS["max"]!.max_cpu).toBe(32)
    expect(NEXT_SIZE_LIMITS["max"]!.max_disk_mb).toBe(256 * GiB)
    expect(NEXT_SIZE_LIMITS["next_pro"]!.locked_memory_options_mb).toEqual([64 * GiB])
    expect(DEFAULT_MACHINE).toEqual({ cpu: 2, memory_mb: 4096, disk_mb: 16384 })
  })

  test("cloudPlanId: cmuxVmPlan wins, a paid Max is never hidden, blank is a restriction", () => {
    expect(cloudPlanId(null, null)).toBeNull()
    expect(cloudPlanId("pro", null)).toBe("pro")
    expect(cloudPlanId("pro", "team")).toBe("team")
    expect(cloudPlanId("max", "pro")).toBe("max")
    expect(cloudPlanId("max", "free")).toBe("free")
    expect(cloudPlanId(null, " ")).toBe("free")
  })

  test("nextPlanFor: classic plan, NEXT plan and company grant, the highest wins", () => {
    expect(nextPlanFor({ cmuxPlan: "pro" }, "example.com")).toEqual({ kind: "plan", key: "pro", source: "classic cmuxPlan/cmuxVmPlan" })
    expect(nextPlanFor({ cmuxPlan: { plan: "max" } }, null)).toMatchObject({ kind: "plan", key: "max" })
    expect(nextPlanFor({ cmuxPlan: "pro", cmuxNextPlan: "next_max" }, null)).toMatchObject({ key: "next_max" })
    expect(nextPlanFor(null, "manaflow.ai")).toMatchObject({ key: "company" })
    expect(nextPlanFor({ cmuxPlan: "max" }, "cmux.com")).toMatchObject({ key: "max" })
    expect(nextPlanFor(null, "example.com")).toMatchObject({ kind: "none" })
    expect(nextPlanFor({ cmuxVmPlan: "free" }, "example.com")).toEqual({ kind: "none", why: 'plan "free" grants no Cloud machines (cloud.plan.required)' })
  })

  test("admit: the classic ladder sizes that NEXT does not offer are refused before sending", () => {
    const pro = nextPlanFor({ cmuxPlan: "pro" }, null)
    expect(admit(pro, { cpu: 4, memory_mb: 8192, disk_mb: 32768 })).toEqual({ ok: true, plan: "pro" })
    // classic lgx (12 vCPU / 24 GiB) exists on classic; no NEXT plan offers 24 GiB.
    const lgx = admit(nextPlanFor({ cmuxPlan: "max" }, null), { cpu: 12, memory_mb: 24576, disk_mb: 98304 })
    expect(lgx).toMatchObject({ ok: false, code: "cloud.size.locked" })
    // A Pro creator holding an xl (32 GiB, 16 vCPU) VM on classic: NEXT Pro tops out at 16 GiB, 8 vCPU.
    expect(admit(pro, { cpu: 16, memory_mb: 32768, disk_mb: 131072 })).toMatchObject({ ok: false, code: "cloud.size.locked" })
    expect(admit(nextPlanFor(null, null), {})).toMatchObject({ ok: false, code: "cloud.plan.required" })
    expect(effectiveSize({})).toEqual({ cpu: 2, memory_mb: 4096, disk_mb: 16384 })
  })

  test("emailDomain keeps the domain only", () => {
    expect(emailDomain("a.b@Manaflow.AI")).toBe("manaflow.ai")
    expect(emailDomain("nobody")).toBeNull()
    expect(emailDomain(null)).toBeNull()
  })
})

const row = (over: Partial<CensusVmRow> & { vm?: Partial<ClassicVm> } = {}): CensusVmRow => ({
  creator_in_mirror: true,
  creator_meta: { cmuxPlan: "pro" },
  creator_email_domain: "example.com",
  owner_team: null,
  ...over,
  vm: vm(over.vm ?? {}),
})

describe("census: every real case, counts and shapes only", () => {
  test("each VM shape lands in the bucket the planner and the platform would give it", () => {
    expect(verdictOf(row()).bucket).toBe("copy:admitted")
    expect(verdictOf(row({ vm: { status: "destroyed" } })).bucket).toBe("not-migrated:destroyed")
    expect(verdictOf(row({ vm: { status: "failed" } })).bucket).toBe("not-migrated:failed")
    expect(verdictOf(row({ vm: { status: "provisioning" } })).bucket).toBe("not-migrated:provisioning")
    expect(verdictOf(row({ vm: { provider_vm_id: null } })).bucket).toBe("not-migrated:no-upstream")
    expect(verdictOf(row({ vm: { provider: "e2b" } })).bucket).toBe("not-migrated:other-provider")
    expect(verdictOf(row({ creator_meta: null })).bucket).toBe("copy:refused:cloud.plan.required")
    expect(verdictOf(row({ vm: { provider_metadata: { cmuxResourceReservation: { vcpus: 16, memoryMb: 32768, diskMb: 131072 } } } })).bucket).toBe(
      "copy:refused:cloud.size.locked",
    )
    const orphan = row({ vm: { owner_team_id: "t1" }, owner_team: { id: "t1", team: null, member_ids: [], team_subscription_ids: [] } })
    expect(verdictOf(orphan).bucket).toBe("needs-decision")
  })

  test("a shared VM is admitted under the team's plan, not the creator's", () => {
    const team = { id: "t1", display_name: "acme", client_read_only_metadata: { cmuxPlan: "team" } }
    const shared = row({ creator_meta: null, vm: { owner_team_id: "t1" }, owner_team: { id: "t1", team, member_ids: ["u1", "u2"], team_subscription_ids: [] } })
    expect(verdictOf(shared)).toMatchObject({ owner: "shared", plan: "team", bucket: "copy:admitted" })
    const unpaid = row({ vm: { owner_team_id: "t1" }, owner_team: { id: "t1", team: { ...team, client_read_only_metadata: null }, member_ids: ["u1", "u2"], team_subscription_ids: [] } })
    expect(verdictOf(unpaid).bucket).toBe("copy:refused:cloud.plan.required")
  })

  test("the census hides ids behind a salted hash, counts billing shapes, and is stable", () => {
    const input = {
      vms: [row(), row({ creator_meta: null, vm: { id: "v2", user_id: "u2", owner_team_id: "u2" } }), row({ vm: { id: "v3", status: "destroyed" } })],
      left_on_classic: { domains: 2 },
      subscriptions: [
        { user: "u1", plan: "pro", status: "active", scope: "user" },
        { user: "u1", plan: "next_pro", status: "active", scope: "user" },
        { user: "u3", plan: "pro", status: "active", scope: "user" },
        { user: "u3", plan: "max", status: "active", scope: "user" },
      ],
      paid_metadata_users: [{ user: "u1", has_apple: false }, { user: "u9", has_apple: false }, { user: "u8", has_apple: true }],
      users: 10,
      teams: 4,
    }
    const a = buildCensus(input, "test", { salt: "s" })
    const b = buildCensus(input, "test", { salt: "s" })
    expect(a).toEqual(b)
    expect(a.vms.by_bucket).toEqual({ "copy:admitted": 1, "copy:refused:cloud.plan.required": 1, "not-migrated:destroyed": 1 })
    expect(a.vms.actionable["copy:refused:cloud.plan.required"]![0]).toMatch(/^[0-9a-f]{10} \(none: /)
    expect(JSON.stringify(a)).not.toContain("v2")
    expect(a.billing).toMatchObject({ users_with_both_families_active: 1, users_double_billed_same_family: 1, users_paid_metadata_without_subscription: 1 })
    expect(a.accounts.users_with_any_vm).toBe(2)
    expect(renderCensusMarkdown(a)).toContain("| copy:admitted | 1 |")
    expect(buildCensus(input, "test", { revealIds: true }).vms.actionable["copy:refused:cloud.plan.required"]![0]).toStartWith("v2 ")
    expect(ruleShape("owner team 6f0e0c1a-1111-4111-8111-111111111111 has 3 members")).toBe("owner team <id> has 2+ members")
  })

  test("subjectsOf: one subject per live owner, personal by creator, shared by team, skips dead and undecided", () => {
    const team = { id: "t1", display_name: "acme", client_read_only_metadata: { cmuxPlan: "team" } }
    const subjects = subjectsOf({
      vms: [
        row(),
        row({ vm: { id: "v2" } }),
        row({ vm: { id: "v3", owner_team_id: "t1" }, owner_team: { id: "t1", team, member_ids: ["u1", "u2"], team_subscription_ids: [] } }),
        row({ vm: { id: "v4", user_id: "u5", owner_team_id: "u5", status: "destroyed" } }),
        row({ vm: { id: "v5", owner_team_id: "t9" }, owner_team: { id: "t9", team: null, member_ids: [], team_subscription_ids: [] } }),
      ],
    })
    expect(subjects).toEqual([
      { kind: "team", id: "t1" },
      { kind: "user", id: "u1" },
    ])
  })

  test("reads: SELECT only, each optional count in its own READ ONLY transaction", async () => {
    const statements: string[] = []
    let transactions = 0
    const conn = (): PgConnection => ({
      unsafe: async (text) => {
        statements.push(text)
        if (text === "BEGIN READ ONLY") transactions++
        if (text === "SHOW transaction_read_only") return [{ transaction_read_only: "on" }]
        if (/from cloud_vm_domains/.test(text)) throw new Error('relation "cloud_vm_domains" does not exist')
        if (/count\(\*\)/.test(text)) return [{ n: 3 }]
        return []
      },
      release: () => {},
    })
    const { input, unreadable } = await readCensusInput((fn) => withReadOnlyTransaction(conn(), fn))
    expect(input.users).toBe(3)
    expect(input.left_on_classic["runs"]).toBe(3)
    expect(unreadable["domains"]).toContain("does not exist")
    expect(transactions).toBe(11)
    for (const s of statements.filter((s) => !/^(BEGIN|SET|SHOW|ROLLBACK)/.test(s))) expect(() => assertSelectOnly(s)).not.toThrow()
    expect(statements.filter((s) => s === "ROLLBACK").length).toBe(11)
  })

  test("the census CLI refuses --reveal-ids on a production read", async () => {
    const p = Bun.spawn(["bun", join(import.meta.dirname, "main.ts"), "census", "--allow-production-read", "--reveal-ids"], {
      env: { PATH: process.env["PATH"] ?? "", CLASSIC_DATABASE_URL: "postgres://x:y@prod.example/db" },
      stdout: "pipe",
      stderr: "pipe",
    })
    expect(await p.exited).toBe(2)
    expect(await new Response(p.stderr).text()).toContain("--reveal-ids is refused with --allow-production-read")
  })
})

const fixture: FixtureFile = {
  stack_project_id: PROJECT,
  tables: {
    hexclave_users: [
      { id: "u1", primary_email: "cmux-staging-smoke+migration-test-x-owner@manaflow.dev", display_name: "o", client_read_only_metadata: { cmuxPlan: "pro" } },
      { id: "u2", primary_email: "real.customer@example.com", display_name: "r", client_read_only_metadata: { cmuxPlan: "pro" } },
    ],
    hexclave_teams: [],
    hexclave_team_memberships: [],
    cloud_vms: [
      vm({ id: "v1", provider_vm_id: "fs1" }),
      vm({ id: "v2", provider_vm_id: "fs2", provider_metadata: { cmuxResourceReservation: { vcpus: 16, memoryMb: 32768, diskMb: 131072 } } }),
      vm({ id: "v3", user_id: "u2", owner_team_id: "u2", provider_vm_id: "fs3" }),
    ],
  },
}

const recordingPlatform = () => {
  const sent: string[] = []
  const p: PlatformImports = {
    importMachine: async (r) => {
      sent.push(r.classic_vm_id)
      return { status: "created", machine: `mach_${r.classic_vm_id}`, snapshot: `snap_${r.classic_vm_id}` } as never
    },
    deleteMachine: async () => ({ status: "deleted" }) as never,
    list: async () => [] as never,
  }
  return { sent, p }
}

describe("batch: dry run by default, test accounts only, refused copies never sent", () => {
  const source: ClassicSource = fixtureSource(fixture, "fixture")
  const opts = (over = {}) => ({
    stackProjectId: PROJECT,
    ledgerDir: join(tmp, `ledgers-${Math.random().toString(16).slice(2)}`),
    execute: false,
    testEmail: testEmailFor("migration-test-x"),
    allowRealCustomers: false,
    maxFailures: 3,
    ...over,
  })

  test("dry run sends nothing and writes no ledger, but reports admission", async () => {
    const { sent, p } = recordingPlatform()
    const o = opts()
    const r = await runBatch([{ kind: "user", id: "u1" }], source, { platform: p }, o)
    expect(sent).toEqual([])
    expect(existsSync(o.ledgerDir)).toBe(false)
    expect(r.subjects[0]).toMatchObject({ outcome: "dry-run", copies: 2, admitted: ["v1"], guard: "test-account" })
    expect(r.subjects[0]!.refused).toEqual([expect.objectContaining({ classic_vm_id: "v2", code: "cloud.size.locked" })])
  })

  test("execute sends only admitted copies of test accounts; a real customer is refused", async () => {
    const { sent, p } = recordingPlatform()
    const o = opts({ execute: true })
    const r = await runBatch([{ kind: "user", id: "u1" }, { kind: "user", id: "u2" }], source, { platform: p }, o)
    expect(sent).toEqual(["v1"])
    expect(r.subjects.map((s) => s.outcome)).toEqual(["applied", "guard-refused"])
    expect(r.subjects[1]!.guard).toBe("refused-not-test-account")
    expect(readdirSync(o.ledgerDir)).toHaveLength(1)
    // Resumable: the same batch again sends nothing.
    const again = await runBatch([{ kind: "user", id: "u1" }], source, { platform: p }, o)
    expect(again.totals["sent"]).toBe(0)
    expect(sent).toEqual(["v1"])
  })

  test("a refused copy is written into the plan as not-migrated with the reason", async () => {
    const rows = (await source.read({ kind: "user", id: "u1" })) as SubjectRows
    const plan = buildPlan(rows, PROJECT, "fixture")
    const a = admittedPlan(plan, await admissionsOf(plan, rows))
    expect(a.counts.copy).toBe(1)
    expect(a.entries.find((e) => e.classic_id === "v2")).toMatchObject({ action: "not-migrated", reason: expect.stringContaining("cloud.size.locked") })
  })

  test("a live record overrides a lagging mirror (the mirror had no plan; the sign-in service has Pro)", async () => {
    const lagging = { ...fixture, tables: { ...fixture.tables, hexclave_users: fixture.tables.hexclave_users!.map((u) => ({ ...u, client_read_only_metadata: null })) } }
    const src = fixtureSource(lagging, "f")
    const rows = (await src.read({ kind: "user", id: "u1" })) as SubjectRows
    const plan = buildPlan(rows, PROJECT, "f")
    expect([...(await admissionsOf(plan, rows)).values()].every((a) => !a.ok)).toBe(true)
    const asked: string[] = []
    const live = await admissionsOf(plan, rows, async (kind, id) => {
      asked.push(`${kind}:${id}`)
      return { cmuxPlan: "pro" }
    })
    expect(live.get("v1")).toEqual({ ok: true, plan: "pro" })
    expect(asked).toEqual(["user:u1"])
  })

  test("the test guard is a fixed shape from a validated tag, never an operator regex", () => {
    const re = testEmailFor("migration-test-x")
    expect(re.test("cmux-staging-smoke+migration-test-x-owner-1-ab12@manaflow.dev")).toBe(true)
    for (const real of ["contest@gmail.com", "cmux-staging-smoke+migration-test-x-owner@gmail.com", "a.cmux-staging-smoke+migration-test-x-o@manaflow.dev", "cmux-staging-smoke+migration-test-xy@manaflow.dev"])
      expect(re.test(real)).toBe(false)
    for (const bad of ["test", ".", "migration-test-", "migration-test-x.*", "migration-test-X", `migration-test-${"a".repeat(41)}`]) expect(() => testEmailFor(bad)).toThrow()
  })

  test("a copy that apply skips (rolled back in this attempt) makes the subject partial, never applied", async () => {
    const { sent, p } = recordingPlatform()
    const o = opts({ execute: true })
    const first = await runBatch([{ kind: "user", id: "u1" }], source, { platform: p }, o)
    expect(first.subjects[0]!.outcome).toBe("applied")
    const ledger = new Ledger(join(o.ledgerDir, readdirSync(o.ledgerDir)[0]!))
    await rollback(ledger, { platform: p })
    const again = await runBatch([{ kind: "user", id: "u1" }], source, { platform: p }, o)
    expect(again.subjects[0]).toMatchObject({ outcome: "partial", sent: 0, skipped: [expect.objectContaining({ classic_vm_id: "v1" })] })
    expect(sent).toEqual(["v1"])
  })

  test("a null live answer (deleted or downgraded record) wins over a mirror that still says Pro", async () => {
    const rows = (await source.read({ kind: "user", id: "u1" })) as SubjectRows
    const plan = buildPlan(rows, PROJECT, "fixture")
    expect((await admissionsOf(plan, rows)).get("v1")).toEqual({ ok: true, plan: "pro" })
    expect((await admissionsOf(plan, rows, async () => null)).get("v1")).toMatchObject({ ok: false, code: "cloud.plan.required" })
  })

  test("isTestSubject needs every user to match", async () => {
    const rows = (await source.read({ kind: "user", id: "u2" })) as SubjectRows
    expect(isTestSubject(rows, /^cmux-staging-smoke\+/)).toBe(false)
    expect(isTestSubject(rows, null)).toBe(false)
  })

  test("the batch stops starting subjects after --max-failures", async () => {
    const failing: PlatformImports = {
      importMachine: async () => {
        throw new Error("platform down")
      },
      deleteMachine: async () => ({ status: "deleted" }) as never,
      list: async () => [] as never,
    }
    const both = { ...fixture, tables: { ...fixture.tables, hexclave_users: fixture.tables.hexclave_users!.map((u) => ({ ...u, primary_email: "cmux-staging-smoke+migration-test-x-u@manaflow.dev" })) } }
    const r = await runBatch([{ kind: "user", id: "u1" }, { kind: "user", id: "u2" }], fixtureSource(both, "f"), { platform: failing }, opts({ execute: true, maxFailures: 1 }))
    expect(r.subjects.map((s) => s.outcome)).toEqual(["failed", "not-started"])
    expect(r.stopped_early).toBe(true)
  })

  test("the CLI refuses --execute without --test-tag, a loose --test-tag, and real customers without an approval", async () => {
    const cli = async (args: string[]) => {
      const p = Bun.spawn(["bun", join(import.meta.dirname, "main.ts"), "batch", ...args], {
        env: { PATH: process.env["PATH"] ?? "", CLASSIC_DATABASE_URL: "postgres://x:y@staging.example/db", CLASSIC_DB_HOST_ALLOW: "staging.example" },
        stdout: "pipe",
        stderr: "pipe",
      })
      return { code: await p.exited, err: await new Response(p.stderr).text() }
    }
    expect(await cli(["--subject", "user:u1", "--execute", "--ledger-dir", tmp])).toMatchObject({ code: 2, err: expect.stringContaining("--test-tag") })
    expect(await cli(["--subject", "user:u1", "--execute", "--test-tag", "test", "--ledger-dir", tmp])).toMatchObject({ code: 2, err: expect.stringContaining("--test-tag") })
    expect(await cli(["--subject", "user:u1", "--allow-real-customers", "--ledger-dir", tmp])).toMatchObject({ code: 2, err: expect.stringContaining("--approval") })
  })
})

describe("e2e harness pieces", () => {
  test("check details name no account by email", () => {
    expect(noEmail("user cmux-staging-smoke+migration-test-x-owner-1@manaflow.dev gone; a.b@example.com")).toBe("user [email] gone; [email]")
  })


  test("only all-pass is a pass: blocked and not-run make the run incomplete", () => {
    const c = (result: Check["result"]): Check => ({ step: "s", name: "n", result, detail: "", seconds: 0 })
    expect(verdict([c("pass"), c("pass")]).ok).toBe(true)
    expect(verdict([c("pass"), c("blocked")]).ok).toBe(false)
    expect(verdict([]).ok).toBe(false)
    expect(renderChecks([c("pass"), c("blocked")], {})).toContain("INCOMPLETE")
    expect(renderChecks([c("fail")], {})).toContain("FAIL")
  })

  test("manifest comparison ignores blank lines and edge whitespace, nothing else", () => {
    expect(sameManifest("a  x\nb  y\n", "  a  x\nb  y")).toBe(true)
    expect(sameManifest("a  x\nb  y", "a  x\nb  z")).toBe(false)
    expect(sameManifest("", "")).toBe(false)
  })

  test("the workspace and manifest scripts take only the hex nonce and fixed paths", () => {
    expect(() => writeWorkspaceScript("ab12; rm -rf /")).toThrow("hex")
    expect(writeWorkspaceScript("ab12cd34")).toContain("ab12cd34")
    expect(manifestScript).toContain("sha256sum")
  })
})
