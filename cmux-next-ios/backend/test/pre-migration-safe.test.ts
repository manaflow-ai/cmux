import { beforeEach, describe, expect, it } from "vitest"
import { mysqlStore, resetSchemaProbe, StoreSchemaError, type MysqlConn } from "../src/store-mysql.ts"

const fixture = () => {
  const statements: string[] = []
  const conn: MysqlConn = {
    async query(sql) {
      statements.push(sql)
      if (sql.includes("mobile_fcm_push_tokens")) {
        throw Object.assign(new Error("Table 'mobile_fcm_push_tokens' doesn't exist"), { errno: 1146, code: "ER_NO_SUCH_TABLE" })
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
