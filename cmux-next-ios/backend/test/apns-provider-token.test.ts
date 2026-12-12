import { env } from "cloudflare:workers"
import { exportPKCS8, generateKeyPair } from "jose"
import { afterEach, describe, expect, it, vi } from "vitest"
import type { Env } from "../src/env.ts"
import { apnsTokenStore } from "../src/index.ts"
import {
  forgetProviderToken,
  keepProviderToken,
  mayRetireProviderToken,
  providerToken,
  PROVIDER_TOKEN_MIN_AGE_MS,
  PROVIDER_TOKEN_REUSE_MS,
  sendApns
} from "../src/push.ts"
import type { PushRegistration } from "../src/store.ts"

// APNs answered 429 TooManyProviderTokenUpdates: each Worker isolate signed its own provider token, so the key's
// token changed once per isolate. One token per key is shared by every isolate now, for its whole reuse age.

const config = async () => {
  const { privateKey } = await generateKeyPair("ES256", { extractable: true })
  return { keyP8: await exportPKCS8(privateKey), keyId: "KEY123", teamId: "TEAM123" }
}
const store = () => apnsTokenStore({ ...env, ENVIRONMENT: `test-${crypto.randomUUID()}` } as unknown as Env)
const target = (tok: string): PushRegistration => ({
  deviceId: crypto.randomUUID(),
  space: "",
  ownerUserId: "o",
  token: tok,
  environment: "production",
  topic: "dev.cmux.mobile",
  kinds: ["completed"],
  mutedMacs: [],
  previews: true,
  updatedAt: ""
})
afterEach(() => forgetProviderToken())

describe("APNs provider token", () => {
  it("is one token for every isolate until its reuse age", async () => {
    const c = await config()
    const shared = store()
    const now = Date.now()
    const first = await providerToken(c, now, shared)
    // A fresh isolate (its own copy forgotten) reads the shared token, never signs its own.
    for (const later of [1_000, 60_000, PROVIDER_TOKEN_REUSE_MS - 1]) {
      forgetProviderToken()
      expect(await providerToken(c, now + later, shared)).toBe(first)
    }
    forgetProviderToken()
    const renewed = await providerToken(c, now + PROVIDER_TOKEN_REUSE_MS + 1_000, shared)
    expect(renewed).not.toBe(first)
    forgetProviderToken()
    expect(await providerToken(c, now + PROVIDER_TOKEN_REUSE_MS + 2_000, shared)).toBe(renewed)
  })

  it("keeps the first of two isolates' racing tokens", async () => {
    const c = await config()
    const shared = store()
    const now = Date.now()
    const tokens = await Promise.all(
      Array.from({ length: 8 }, async () => {
        forgetProviderToken()
        return providerToken(c, now, shared)
      })
    )
    expect(new Set(tokens).size).toBe(1)
  })

  it("replaces a refused token no sooner than 20 minutes after it was signed", async () => {
    const c = await config()
    const shared = store()
    const signedAt = Date.now() - 60_000
    const first = await providerToken(c, signedAt, shared)
    const refused = (async () => Response.json({ reason: "ExpiredProviderToken" }, { status: 403 })) as unknown as typeof fetch
    // Refused a minute after: the key keeps its token (a new one so soon is what APNs answers 429 to).
    await sendApns(c, [target("a")], { eventId: "e1", kind: "completed", macId: "m", macName: "Mac" }, signedAt + 60_000, refused, shared)
    expect(await providerToken(c, signedAt + 61_000, shared)).toBe(first)
    // Refused after 20 minutes: the next send signs a new one, and every isolate gets it.
    const later = signedAt + PROVIDER_TOKEN_MIN_AGE_MS + 1_000
    await sendApns(c, [target("a")], { eventId: "e2", kind: "completed", macId: "m", macName: "Mac" }, later, refused, shared)
    const renewed = await providerToken(c, later, shared)
    expect(renewed).not.toBe(first)
    forgetProviderToken()
    expect(await providerToken(c, later + 1_000, shared)).toBe(renewed)
  })

  it("signs its own token when the store is unreachable", async () => {
    const c = await config()
    const log = vi.spyOn(console, "log").mockImplementation(() => {})
    const down = { read: async () => Promise.reject(new Error("overloaded")), offer: async () => Promise.reject(new Error("x")), retire: async () => {} }
    expect(await providerToken(c, Date.now(), down)).toMatch(/^ey/)
    expect(log.mock.calls.some((call) => String(call[0]).includes("apns token store failed"))).toBe(true)
  })

  it("keeps and retires by age", () => {
    const at = 1_000_000
    const current = { token: "a", at }
    const offered = { token: "b", at: at + 1 }
    expect(keepProviderToken(undefined, offered, at + 1)).toBe(offered)
    expect(keepProviderToken(current, offered, at + PROVIDER_TOKEN_REUSE_MS - 1)).toBe(current)
    expect(keepProviderToken(current, offered, at + PROVIDER_TOKEN_REUSE_MS)).toBe(offered)
    expect(mayRetireProviderToken(current, "a", at + PROVIDER_TOKEN_MIN_AGE_MS - 1)).toBe(false)
    expect(mayRetireProviderToken(current, "a", at + PROVIDER_TOKEN_MIN_AGE_MS)).toBe(true)
    expect(mayRetireProviderToken(current, "other", at + PROVIDER_TOKEN_MIN_AGE_MS)).toBe(false)
  })
})
