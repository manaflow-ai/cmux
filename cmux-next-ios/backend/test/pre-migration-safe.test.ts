import { beforeEach, describe, expect, it } from "vitest"
import { mysqlStore, resetSchemaProbe, StoreSchemaError, type MysqlConn } from "../src/store-mysql.ts"

const fixture = (missing = "mobile_fcm_push_tokens") => {
  const statements: string[] = []
  const conn: MysqlConn = {
    async query(sql) {
      statements.push(sql)
      if (sql.includes(missing)) {
        throw Object.assign(new Error(`Table '${missing}' doesn't exist`), { errno: 1146, code: "ER_NO_SUCH_TABLE" })
      }
      if (/SELECT space FROM mobile_(devices|push_tokens|team_prefs) LIMIT 0/.test(sql)) return [[], []]
      if (/FROM mobile_devices d LEFT JOIN mobile_push_tokens/.test(sql)) return [[], []]
      return [[], []]
    },
    async end() {}
  }
  return { conn, statements }
}

describe("MySQL FCM migration gate", () => {
  beforeEach(() => resetSchemaProbe())

  it("does not touch the optional FCM table when FCM is disabled", async () => {
    const { conn, statements } = fixture()
    const store = await mysqlStore(conn, { fcmEnabled: false })
    await expect(store.listOwnerDevices("", "owner")).resolves.toEqual([])
    expect(statements.some((sql) => sql.includes("mobile_fcm_push_tokens"))).toBe(false)
    await store.close()
  })

  it("keeps account deletion and explicit revocation available before expansion", async () => {
    const { conn, statements } = fixture()
    const store = await mysqlStore(conn)
    await store.deleteFcm("", "phone")
    await store.deleteOwner("owner", { space: "dev" })
    await store.deleteOwner("owner", "all")
    expect(statements.filter(sql => sql.includes("DELETE FROM mobile_fcm_push_tokens"))).toHaveLength(3)
    expect(statements.filter(sql => sql.includes("DELETE FROM mobile_devices"))).toHaveLength(2)
    await store.close()
  })

  it("refuses to hide a provider cleanup failure when the table exists", async () => {
    const { conn } = fixture()
    const store = await mysqlStore(conn)
    conn.query = async () => { throw Object.assign(new Error("connection lost"), { errno: 2013 }) }
    await expect(store.deleteFcm("", "phone")).rejects.toThrow("connection lost")
    await store.close()
  })

  it("reports the FCM migration only when FCM is enabled", async () => {
    const { conn } = fixture()
    const err = await mysqlStore(conn, { fcmEnabled: true }).catch((e: unknown) => e)
    expect(err).toBeInstanceOf(StoreSchemaError)
    expect((err as StoreSchemaError).migration).toBe("0007_mobile_fcm_push_tokens")
  })
})

describe("MySQL VoIP migration gate", () => {
  const TABLE = "mobile_voip_push_tokens"
  const PHONE = "7b0c1f7e-0000-4000-8000-000000000001"
  beforeEach(() => resetSchemaProbe())

  it("never names the VoIP table on a read while ringing is off", async () => {
    const { conn, statements } = fixture(TABLE)
    const store = await mysqlStore(conn)
    await expect(store.listOwnerDevices("", "owner")).resolves.toEqual([])
    await expect(store.listOwnerPush("", "owner")).resolves.toEqual([])
    await expect(store.listOwnerVoip("", "owner")).resolves.toEqual([])
    await store.dropVoipTokens("", ["token"])
    await expect(store.setVoip({ deviceId: PHONE, space: "", ownerUserId: "owner", token: "aa", environment: "sandbox", topic: "t", mutedMacs: [] })).rejects.toThrow("disabled")
    expect(statements.some((sql) => sql.includes(TABLE))).toBe(false)
  })

  it("keeps device deletion, account deletion and explicit revocation working without the table", async () => {
    const { conn, statements } = fixture(TABLE)
    const query = conn.query
    const row = { device_id: PHONE, space: "", owner_user_id: "owner", team_id: "t", kind: "phone", name: "p", wg_public_key: null, machine_id: null, model_kind: null, created_at: "2026-12-22 00:00:00.000", updated_at: "2026-12-22 00:00:00.000", last_seen_at: null }
    conn.query = async (sql, values) => {
      const answer = await query.call(conn, sql, values)
      if (sql.startsWith("SELECT * FROM mobile_devices")) return [[row], []]
      return sql.startsWith("DELETE FROM mobile_devices") ? [{ affectedRows: 1 }, []] : answer
    }
    const store = await mysqlStore(conn)
    await store.deleteVoip("", PHONE)
    expect(await store.deleteDevice("", PHONE, "owner")).toMatchObject({ deviceId: PHONE })
    await store.deleteOwner("owner", { space: "dev" })
    await store.deleteOwner("owner", "all")
    expect(statements.filter((sql) => sql.includes(`DELETE FROM ${TABLE}`))).toHaveLength(4)
    // The rows go wherever the table exists, though ringing is off; another error is never hidden.
    conn.query = async () => { throw Object.assign(new Error("connection lost"), { errno: 2013 }) }
    await expect(store.deleteVoip("", PHONE)).rejects.toThrow("connection lost")
  })

  it("names the VoIP migration only when ringing is on", async () => {
    const { conn } = fixture(TABLE)
    const err = await mysqlStore(conn, { voipEnabled: true }).catch((e: unknown) => e)
    expect(err).toBeInstanceOf(StoreSchemaError)
    expect((err as StoreSchemaError).migration).toBe("0008_mobile_voip_push_tokens")
    expect((err as Error).message).toContain("VOIP_PUSH_ENABLED")
  })
})
