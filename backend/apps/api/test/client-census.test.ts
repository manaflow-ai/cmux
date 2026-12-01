import { env } from "cloudflare:workers"
import { createExecutionContext, waitOnExecutionContext } from "cloudflare:test"
import { importJWK, SignJWT, type JWK } from "jose"
import { beforeEach, describe, expect, it } from "vitest"
import worker from "../src/index.ts"
import { censusKind, censusVersion, clearCensusBuffer, floorRefusal, MAX_ROWS_PER_DAY, type CensusEntry } from "../src/client-census.ts"

/**
 * RFD 0224 Phase 6: the client version census (`GET /v1/clients/census`, counts with no ids) and the global
 * floor `CLIENT_MINIMUM_VERSION` (unset: off; a missing header passes).
 */
const testEnv = env as unknown as { STACK_PROJECT_ID: string; STACK_TEST_PRIVATE_JWK: string; CLIENT_CENSUS_DO: DurableObjectNamespace }
type CensusStub = { record(rows: ReadonlyArray<CensusEntry>, now?: number): Promise<void>; read(): Promise<Array<CensusEntry>> }
const census = () => testEnv.CLIENT_CENSUS_DO.get(testEnv.CLIENT_CENSUS_DO.idFromName("global")) as unknown as CensusStub
const sessionToken = async (sub: string) =>
  new SignJWT({ email: `${sub}@example.com`, email_verified: true, name: sub })
    .setProtectedHeader({ alg: "ES256", kid: "stack-test" })
    .setIssuer(`https://api.stack-auth.com/api/v1/projects/${testEnv.STACK_PROJECT_ID}`)
    .setAudience(testEnv.STACK_PROJECT_ID)
    .setSubject(sub)
    .setIssuedAt()
    .setExpirationTime("10m")
    .sign(await importJWK(JSON.parse(testEnv.STACK_TEST_PRIVATE_JWK) as JWK, "ES256"))
const call = async (method: string, path: string, opts: { token?: string; body?: unknown; headers?: Record<string, string>; e?: Record<string, unknown> } = {}) => {
  const ctx = createExecutionContext()
  const headers = { "content-type": "application/json", ...(opts.token ? { authorization: `Bearer ${opts.token}` } : {}), ...opts.headers }
  const res = await worker.fetch!(new Request(`https://api.test${path}`, { method, headers, ...(opts.body !== undefined ? { body: JSON.stringify(opts.body) } : {}) }) as any, { ...env, ...opts.e } as any, ctx)
  const text = await res.text()
  await waitOnExecutionContext(ctx)
  return { status: res.status, json: (() => { try { return JSON.parse(text) } catch { return null } })() as any }
}
const b64u = (b: ArrayBuffer) => btoa(String.fromCharCode(...new Uint8Array(b))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "")

const installMinter = async (name: string) => {
  const session = await sessionToken(name)
  const op = (n: string, params: unknown) => call("POST", "/v1/ops", { token: session, body: { op: n, params, idempotency_key: crypto.randomUUID(), origin: "user" } })
  const user = (await op("user.ensure", {})).json.value.id as string
  const pair = (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"])) as CryptoKeyPair
  const jwk = (await crypto.subtle.exportKey("jwk", pair.publicKey)) as JsonWebKey
  const install = (await op("install.register", { public_jwk: { kty: "EC", crv: "P-256", x: jwk.x, y: jwk.y }, kind: "mac", name: "m", device_name: "m", platform: "macos" })).json.value.id as string
  return async (version: string | undefined, e: Record<string, unknown> = {}) => {
    const ch = await call("POST", "/v1/auth/challenge", { body: { user, install } })
    const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, pair.privateKey, new TextEncoder().encode(`${ch.json.message_prefix}${ch.json.nonce}`))
    return call("POST", "/v1/auth/token", { body: { user, install, nonce: ch.json.nonce, signature: b64u(sig) }, headers: version ? { "x-cmux-client-version": version } : {}, e })
  }
}

const row = (rows: Array<any>, version: string) => rows.find((r) => r.path === "mint" && r.version === version)

describe("client version census and global floor (RFD 0224 phase 6)", { timeout: 60_000 }, () => {
  beforeEach(() => clearCensusBuffer())

  it("names versions and kinds without letting a client invent rows", () => {
    expect(censusVersion("1.0.6")).toBe("1.0.6")
    expect(censusVersion(" 0.64.25 ")).toBe("0.64.25")
    expect(censusVersion(null)).toBe("none")
    expect(censusVersion("")).toBe("none")
    expect(censusVersion("1.0.0-nightly.1234")).toBe("1.0.0-nightly.1234")
    expect(censusVersion("0.65.0-staging")).toBe("0.65.0-staging")
    expect(censusVersion("1.0.0-nightly.1234.5")).toBe("invalid")
    expect(censusVersion("1.0.0-Nightly.1")).toBe("invalid")
    expect(censusVersion("1.0.6; rm -rf")).toBe("invalid")
    expect(censusVersion("x".repeat(200))).toBe("invalid")
    expect(censusKind("ios")).toBe("ios")
    expect(censusKind("Mac OS")).toBe("unknown")
    expect(censusKind(undefined)).toBe("unknown")
  })

  it("the floor is off when unset and never refuses a client that sends no version", () => {
    expect(floorRefusal({}, "0.0.1")).toBeUndefined()
    expect(floorRefusal({ CLIENT_MINIMUM_VERSION: "" }, "0.0.1")).toBeUndefined()
    expect(floorRefusal({ CLIENT_MINIMUM_VERSION: "1.0.4" }, null)).toBeUndefined()
    expect(floorRefusal({ CLIENT_MINIMUM_VERSION: "1.0.0" }, "1.0.0-nightly.1234")).toBeUndefined()
    expect(floorRefusal({ CLIENT_MINIMUM_VERSION: "1.0.1" }, "1.0.0-nightly.1234")?.code).toBe("client.too_old")
    expect(floorRefusal({ CLIENT_MINIMUM_VERSION: "1.0.4" }, "1.0.4")).toBeUndefined()
    expect(floorRefusal({ CLIENT_MINIMUM_VERSION: "1.0.4" }, "1.1.0")).toBeUndefined()
    expect(floorRefusal({ CLIENT_MINIMUM_VERSION: "1.0.4" }, "1.0.3")).toMatchObject({ code: "client.too_old", minimum_version: "1.0.4" })
    expect(floorRefusal({ CLIENT_MINIMUM_VERSION: "not a version" }, "0.0.1")).toBeUndefined()
  })

  it("token mint is counted by version; with the floor set an older client is refused and counted as refused", async () => {
    const mint = await installMinter("census-mint")
    expect((await mint("7.1.2")).status).toBe(200)
    clearCensusBuffer()
    expect((await mint(undefined, { CLIENT_MINIMUM_VERSION: "7.1.0" })).status).toBe(200)
    clearCensusBuffer()
    const old = await mint("7.0.9", { CLIENT_MINIMUM_VERSION: "7.1.0" })
    expect(old.status).toBe(403)
    expect(old.json).toMatchObject({ code: "client.too_old", minimum_version: "7.1.0" })
    const read = await call("GET", "/v1/clients/census")
    expect(read.status).toBe(200)
    expect(read.json.floor).toBeNull()
    expect(row(read.json.rows, "7.1.2")).toMatchObject({ seen: 1, refused: 0, kind: "unknown" })
    expect(row(read.json.rows, "7.0.9")).toMatchObject({ seen: 1, refused: 1 })
    expect(row(read.json.rows, "none")?.seen).toBeGreaterThanOrEqual(1)
    // No ids anywhere in the public answer.
    expect(JSON.stringify(read.json)).not.toMatch(/user_|team_|inst/)
    expect((await call("GET", "/v1/clients/census", { e: { CLIENT_MINIMUM_VERSION: "7.1.0" } })).json.floor).toBe("7.1.0")
  })

  it("a day holds at most MAX_ROWS_PER_DAY distinct rows; the rest count as other", async () => {
    const day = "2001-01-01"
    const at = Date.parse("2001-01-02T00:00:00Z")
    const rows = Array.from({ length: MAX_ROWS_PER_DAY + 3 }, (_, i) => ({ day, path: "connect" as const, kind: "ios", version: `9.${i}.0`, seen: 1, refused: 0 }))
    await census().record(rows, at)
    const mine = (await census().read()).filter((r: any) => r.day === day)
    expect(mine.length).toBe(MAX_ROWS_PER_DAY + 1)
    expect(mine.find((r: any) => r.version === "other")).toMatchObject({ seen: 3 })
  })
})
