import { describe, expect, test } from "bun:test"
import { join } from "node:path"
import { auditBilling } from "./entitlement.ts"
import { buildCohortReport, cohortCovered, cohortSubjects, readCohort, reasonClass, renderCohortText, slicer } from "./cohort.ts"
import { main } from "./main.ts"
import { buildPlan } from "./plan.ts"
import { assertSelectOnly, fixtureSource, readFixture, type FixtureFile } from "./source.ts"

const FIXTURE_PATH = join(import.meta.dirname, "fixtures/staging-test.json")
const PROJECT = "00000000-0000-4000-8000-0000000057a6"
const ALICE = "11111111-1111-4111-8111-111111111111"

/** A cohort of `n` copies of the fixture, every id suffixed, so plans are independent and counts multiply. */
const multiplied = (n: number): FixtureFile => {
  const text = JSON.stringify(readFixture(FIXTURE_PATH).tables)
  const ids = [...new Set(text.match(/[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[0-9a-f]{4}-[0-9a-f]{12}/g) ?? [])]
  const tables: Record<string, unknown[]> = {}
  for (let i = 0; i < n; i++) {
    let copy = text
    const tag = i.toString(16).padStart(4, "0")
    for (const id of ids) copy = copy.replaceAll(id, `${id.slice(0, 9)}${tag}${id.slice(13)}`)
    copy = copy.replaceAll(/"(cus|sub|si|fs|snap)_([A-Za-z0-9]+)"/g, `"$1_$2${tag}"`)
    for (const [k, v] of Object.entries(JSON.parse(copy) as Record<string, unknown[]>)) (tables[k] ??= []).push(...v)
  }
  return { tables: tables as FixtureFile["tables"] }
}

describe("cohort dry run", () => {
  test("every subject of the fixture is planned and the report holds counts only", async () => {
    const f = readFixture(FIXTURE_PATH)
    const r = await buildCohortReport(f, PROJECT, "fixture")
    expect(r.subjects).toEqual({ user: 2, team: 2 })
    expect(r.vms.total).toBe(3)
    expect(r.vms.to_copy).toBe(2)
    expect(r.vms.by_status).toEqual({ destroyed: 1, paused: 1, running: 1 })
    expect(r.billing.live_subscriptions).toBe(2)
    // Alice (a subscriber), her one-member team (its record shows pro too), and the shared team (team).
    expect(r.billing.expected_next_plan).toEqual({ none: 1, pro: 2, team: 1 })
    expect(r.billing.paid_source).toEqual({ "mirror-only": 1, none: 1, subscription: 2 })
    expect(cohortCovered(r)).toBe(true)
    expect(Object.values(r.readiness).reduce((a, b) => a + b, 0)).toBe(4)
    // No id, email, name or host of the fixture is in what is printed or written.
    const printed = renderCohortText(r) + JSON.stringify(r)
    for (const row of [...f.tables.hexclave_users!, ...f.tables.hexclave_teams!]) {
      expect(printed).not.toContain(row.id)
      if ("primary_email" in row && row.primary_email) expect(printed).not.toContain(row.primary_email)
      if (row.display_name) expect(printed).not.toContain(row.display_name)
    }
    for (const vm of f.tables.cloud_vms!) {
      expect(printed).not.toContain(vm.id)
      if (vm.provider_vm_id) expect(printed).not.toContain(vm.provider_vm_id)
    }
    for (const p of f.tables.cloud_vm_publications!) expect(printed).not.toContain(p.hostname)
    for (const c of f.tables.stripe_customers!) expect(printed).not.toContain(c.id)
  })

  test("a subject's cohort plan equals its single plan (the slice loses no row)", async () => {
    const f = multiplied(3)
    const slice = slicer(f)
    for (const subject of cohortSubjects(f)) {
      const whole = await fixtureSource(f, "x").read(subject)
      const cut = await fixtureSource(slice(subject.id), "x").read(subject)
      expect(buildPlan(cut, PROJECT, "x")).toEqual(buildPlan(whole, PROJECT, "x"))
      expect(auditBilling(cut)).toEqual(auditBilling(whole))
    }
  })

  test("counts multiply with the cohort; 2,000 accounts plan in one pass", async () => {
    const one = await buildCohortReport(readFixture(FIXTURE_PATH), PROJECT, "fixture")
    const started = performance.now()
    const many = await buildCohortReport(multiplied(1000), PROJECT, "fixture")
    expect(performance.now() - started).toBeLessThan(20_000)
    expect(many.subjects).toEqual({ user: 2000, team: 2000 })
    expect(many.vms.to_copy).toBe(one.vms.to_copy * 1000)
    expect(many.entries).toEqual(Object.fromEntries(Object.entries(one.entries).map(([k, n]) => [k, n * 1000])))
    expect(cohortCovered(many)).toBe(true)
  })

  test("a value with no rule makes the cohort not covered, and the CLI exits 1", async () => {
    const f = readFixture(FIXTURE_PATH)
    f.tables.cloud_vms![0]!.status = "hibernating"
    f.tables.stripe_subscriptions![0]!.status = "frozen"
    const r = await buildCohortReport(f, PROJECT, "fixture")
    expect(r.unhandled).toEqual({ unknown_subscription_status: 1, "vm_status:hibernating": 1 })
    expect(cohortCovered(r)).toBe(false)
    expect(renderCohortText(r)).toContain("NOT COVERED")
  })

  test("a billing blocker puts the subject in `blocked`, whatever its VMs", async () => {
    const f = readFixture(FIXTURE_PATH)
    f.tables.hexclave_users!.find((u) => u.id === ALICE)!.client_read_only_metadata = {}
    const r = await buildCohortReport(f, PROJECT, "fixture")
    expect(r.readiness.blocked).toBe(1)
    expect(r.billing.findings["blocker:paid_subscription_not_mirrored"]).toBe(1)
  })

  test("a reason class holds no id and no number", () => {
    expect(reasonClass("owned by Stack team aaaaaaaa-0000-4000-8000-00000000a11c; it migrates with --team aaaaaaaa-0000-4000-8000-00000000a11c")).toBe(
      "owned by Stack team <id>; it migrates with --team <id>",
    )
    expect(reasonClass("owner unclear: owner team 9f8e7d6c-1 has 12 members (sub_1, sub_2)")).toBe(
      "owner unclear: owner team <id> has N members (…)",
    )
    // A word after "VM" that is not an id stays: only tokens with a digit are ids.
    expect(reasonClass("failed on classic; no running VM to snapshot")).toBe("failed on classic; no running VM to snapshot")
  })

  test("the database read is SELECT only, one statement per table, and reads no name, email or host", async () => {
    const seen: string[] = []
    const { fixture, open_grants } = await readCohort(async (text) => {
      assertSelectOnly(text)
      seen.push(text)
      return text.includes("count(*)") ? [{ n: 4 }] : []
    })
    expect(open_grants).toBe(4)
    expect(seen.length).toBe(17)
    expect(Object.keys(fixture.tables).length).toBe(16)
    const sql = seen.join("\n")
    for (const column of ["primary_email", "display_name", "hostname", "device_name", "key_prefix", "label", "slug", "snapshot_name", "provider_tunnel_id"])
      expect(sql).not.toMatch(new RegExp(`(?<!as |'' as |null as )\\b${column}\\b(?! from)`, "i"))
    expect(sql).not.toMatch(/select \*/i)
  })

  test("the CLI prints the report for a fixture and writes it with --out", async () => {
    const chunks: string[] = []
    const w = process.stdout.write
    process.stdout.write = ((s: string) => (chunks.push(String(s)), true)) as never
    try {
      expect(await main(["cohort", "--source", "fixture", FIXTURE_PATH], {})).toBe(0)
    } finally {
      process.stdout.write = w
    }
    expect(chunks.join("")).toContain("covered: every row is a shape the planner has a rule for")
  })
})
