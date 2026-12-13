import { afterAll, beforeAll, describe, expect, it } from "bun:test"
import mysql from "mysql2/promise"
import { MysqlFeatureFlagsStore } from "../../apps/api/src/feature-flags/store.ts"

/** Real MySQL 8.4 integration proof for 0006_feature_flags.sql + MysqlFeatureFlagsStore. */
const url = process.env.MYSQL_URL
const run = url ? describe : describe.skip

const targetFromUrl = (raw: string) => {
  const u = new URL(raw)
  return {
    host: u.hostname,
    port: Number(u.port || 3306),
    user: decodeURIComponent(u.username),
    password: decodeURIComponent(u.password),
    database: u.pathname.replace(/^\//, "")
  }
}

run("feature flags store on MySQL", () => {
  let db: mysql.Connection
  let store: MysqlFeatureFlagsStore
  const testKeys = ["mysql-test-pricing-release", "mysql-test-qr-release"]
  const testSeg = "mysql-test-nightly"

  beforeAll(async () => {
    db = await mysql.createConnection({ uri: url!, timezone: "Z", dateStrings: true })
    await db.query("SET time_zone = '+00:00'")
    store = new MysqlFeatureFlagsStore(targetFromUrl(url!))
  })

  afterAll(async () => {
    for (const k of testKeys) {
      await db.query("DELETE FROM feature_flag_revisions WHERE flag_key = ?", [k])
      await db.query("DELETE FROM feature_flag_overrides WHERE flag_key = ?", [k])
      await db.query("DELETE FROM feature_flag_configs WHERE flag_key = ?", [k])
      await db.query("DELETE FROM feature_flags WHERE flag_key = ?", [k])
    }
    await db.query("DELETE FROM feature_flag_segments WHERE segment_key = ?", [testSeg])
    await db.end()
  })

  it("round-trips flags, configs, overrides, segments, history, rollback, promote, and snapshot compilation", async () => {
    const meta = { actor: "test-bot", actorKind: "ci" as const, reason: "mysql integration test" }
    const created = await store.createFlag({
      key: testKeys[0]!,
      kind: "boolean",
      description: "Pricing wall MySQL test",
      owner: "lawrencecchen",
      reviewBy: "2027-03-07",
      tags: ["onboarding"],
      defaultValue: false
    }, meta)
    expect(created.key).toBe(testKeys[0])

    const updated = await store.upsertConfig(testKeys[0]!, "staging", {
      enabled: true,
      offValue: false,
      bucketingUnit: "install_id",
      rules: [],
      fallthrough: { rollout: { percentage: 50, onValue: true, offValue: false } },
      prerequisites: [],
      schedule: null
    }, { ...meta, reason: "rollout 50% on staging" })
    expect(updated?.revision).toBe(2)

    await store.upsertOverride(testKeys[0]!, "staging", {
      subjectType: "install",
      subjectId: "inst_mysql_1",
      value: true,
      reason: "dogfood"
    }, "test-bot")

    await store.upsertSegment(testSeg, "nightly macs", {
      groups: [[{ attr: "channel", op: "eq", value: "nightly" }]]
    }, "test-bot")

    const snap = await store.compileSnapshot("staging")
    expect(snap.flags[testKeys[0]!]?.key).toBe(testKeys[0])
    expect(snap.configs[testKeys[0]!]?.revision).toBe(2)
    expect(snap.overrides[testKeys[0]!]?.length).toBe(1)
    expect(snap.segments[testSeg]?.key).toBe(testSeg)
    expect(snap.etag).toMatch(/^"[A-Za-z0-9_-]{43}"$/)

    const promoted = await store.promoteConfig(testKeys[0]!, "staging", "production", { ...meta, reason: "promote test" })
    expect(promoted?.env).toBe("production")
    expect(promoted?.revision).toBe(2)

    const rolled = await store.rollbackConfig(testKeys[0]!, "staging", 1, { ...meta, reason: "rollback test" })
    expect(rolled?.revision).toBe(3)

    const hist = await store.listHistory(testKeys[0]!, "staging")
    expect(hist.map((h) => h.revision)).toEqual([3, 2, 1])

    expect(await store.deleteOverride(testKeys[0]!, "staging", "install", "inst_mysql_1")).toBe(true)
    expect(await store.deleteSegment(testSeg)).toBe(true)
  })
})
