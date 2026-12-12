import { exportJWK, generateKeyPair, jwtVerify, SignJWT, type JWK } from "jose"
import { describe, expect, it } from "vitest"
import { forwardedUnchecked, isUnchecked, LINK_KEYS_COOLDOWN_MS, LINK_KEYS_MAX_AGE_MS, LinkKeysUnreachable, LinkUnchecked, linkedStack, linkedVerifier, markUnchecked, type FrontLinkRpc } from "../src/front-link.ts"

// The front Worker's side of FRONT_LINK (src/front-link.ts): install tokens verified with the API's public keys only,
// and the Stack heal's reads answered by the API. Node: the module imports no Worker code.

const keyPair = async (kid: string) => {
  const { privateKey, publicKey } = await generateKeyPair("ES256", { extractable: true })
  // What auth.ts publicJwks serves: the public half, alg and use set.
  const pub = { ...(await exportJWK(publicKey)), kid, alg: "ES256", use: "sig" } as JWK
  const sign = (sub = "user_1") => new SignJWT({ team: "team_1" }).setProtectedHeader({ alg: "ES256", kid, typ: "JWT" }).setIssuer("https://cmux-api/test").setAudience("api").setSubject(sub).setIssuedAt().setExpirationTime("10m").sign(privateKey)
  return { pub, sign }
}

/** A stand-in for the API's FrontLink: serves `current` and counts its reads; `down` makes the binding fail. */
const fakeLink = (keys: Array<JWK>) => {
  const link = { current: keys, reads: 0, down: false, apiJwks: async () => {
    link.reads++
    if (link.down) throw new Error("binding unavailable")
    return { keys: link.current }
  } }
  return link
}

const clock = () => {
  const c = { t: 1_000_000, now: () => c.t }
  return c
}

const options = { algorithms: ["ES256"], issuer: "https://cmux-api/test", audience: "api" }

describe("install tokens on the front, with the API's public keys only", () => {
  it("verifies a token the API signed, holding no private key, and reads the keys once for many tokens", async () => {
    const k = await keyPair("k1")
    const link = fakeLink([k.pub])
    const verify = linkedVerifier(link, clock().now)
    for (const sub of ["user_1", "user_2", "user_3"]) {
      const { payload } = await verify(async (keys) => jwtVerify(await k.sign(sub), keys, options))
      expect(payload.sub).toBe(sub)
    }
    expect(link.reads).toBe(1)
    expect(JSON.stringify(link.current)).not.toContain('"d"')
  })

  it("refuses a token another key signed, as the API does", async () => {
    const [k, other] = [await keyPair("k1"), await keyPair("k1")]
    const c = clock()
    const verify = linkedVerifier(fakeLink([k.pub]), c.now)
    c.t += LINK_KEYS_COOLDOWN_MS
    await expect(verify(async (keys) => jwtVerify(await other.sign(), keys, options))).rejects.toThrow()
  })

  it("follows a key rotation that keeps the kid: a token the held key does not verify reads the keys again", async () => {
    const [old, next] = [await keyPair("k1"), await keyPair("k1")]
    const c = clock()
    const link = fakeLink([old.pub])
    const verify = linkedVerifier(link, c.now)
    await verify(async (keys) => jwtVerify(await old.sign(), keys, options))
    link.current = [next.pub]
    c.t += LINK_KEYS_COOLDOWN_MS
    const { payload } = await verify(async (keys) => jwtVerify(await next.sign(), keys, options))
    expect(payload.sub).toBe("user_1")
    expect(link.reads).toBe(2)
    // The dropped key: refused once the front reads the keys again, as the API refuses it at once.
    c.t += LINK_KEYS_MAX_AGE_MS
    await expect(verify(async (keys) => jwtVerify(await old.sign(), keys, options))).rejects.toThrow()
  })

  it("follows a rotation to a new kid", async () => {
    const [old, next] = [await keyPair("k1"), await keyPair("k2")]
    const c = clock()
    const link = fakeLink([old.pub])
    const verify = linkedVerifier(link, c.now)
    await verify(async (keys) => jwtVerify(await old.sign(), keys, options))
    link.current = [next.pub]
    c.t += LINK_KEYS_COOLDOWN_MS
    expect((await verify(async (keys) => jwtVerify(await next.sign(), keys, options))).payload.sub).toBe("user_1")
  })

  it("reads again for an unverified token at most once per cooldown", async () => {
    const [k, forged] = [await keyPair("k1"), await keyPair("k1")]
    const link = fakeLink([k.pub])
    const verify = linkedVerifier(link, clock().now)
    for (let i = 0; i < 5; i++) await expect(verify(async (keys) => jwtVerify(await forged.sign(), keys, options))).rejects.toThrow()
    expect(link.reads).toBe(1)
  })

  it("keeps the last keys through a failed read; with none held the token is unjudged, not refused", async () => {
    const k = await keyPair("k1")
    const c = clock()
    const link = fakeLink([k.pub])
    const verify = linkedVerifier(link, c.now)
    await verify(async (keys) => jwtVerify(await k.sign(), keys, options))
    link.down = true
    c.t += LINK_KEYS_MAX_AGE_MS
    expect((await verify(async (keys) => jwtVerify(await k.sign(), keys, options))).payload.sub).toBe("user_1")
    const cold = linkedVerifier(link, c.now)
    await expect(cold(async (keys) => jwtVerify(await k.sign(), keys, options))).rejects.toBeInstanceOf(LinkKeysUnreachable)
  })

  it("shares one read among concurrent tokens on a cold isolate", async () => {
    const k = await keyPair("k1")
    const link = fakeLink([k.pub])
    const verify = linkedVerifier(link, clock().now)
    await Promise.all([1, 2, 3, 4].map(async () => verify(async (keys) => jwtVerify(await k.sign(), keys, options))))
    expect(link.reads).toBe(1)
  })
})

describe("the Stack heal on the front, through the API", () => {
  const stub = (answer: Awaited<ReturnType<FrontLinkRpc["stackUserTeams"]>> | Error) => {
    const asked: Array<string> = []
    return { asked, link: { stackUserTeams: async (u: string) => (asked.push(u), answer instanceof Error ? Promise.reject(answer) : answer) } }
  }

  it("lists the teams the API's Stack server lists", async () => {
    const { asked, link } = stub(["0b7c9a2e-1111-4222-8333-944455556666"])
    expect(await linkedStack(link).listUserTeams("stack-user-1")).toEqual(["0b7c9a2e-1111-4222-8333-944455556666"])
    expect(asked).toEqual(["stack-user-1"])
  })

  it("lists none when the API has no Stack key, as a Worker without the key heals nothing", async () => {
    expect(await linkedStack(stub("no_stack").link).listUserTeams("stack-user-1")).toEqual([])
  })

  it("fails as LinkUnchecked when the binding fails: the API was not asked, so the front forwards (stack-team-heal.ts `unchecked`)", async () => {
    await expect(linkedStack(stub(new Error("binding unavailable")).link).listUserTeams("stack-user-1")).rejects.toBeInstanceOf(LinkUnchecked)
  })

  it("fails as a plain Stack read failure when Stack did not answer the API: the API's own heal answers the same pending", async () => {
    const read = linkedStack(stub("unread").link).listUserTeams("stack-user-1")
    await expect(read).rejects.toThrow("Stack did not answer the API")
    await expect(read).rejects.not.toBeInstanceOf(LinkUnchecked)
  })
})

describe("the front's unchecked outcome", () => {
  it("is unchecked while no key set is held and the API's cannot be read, and ready once one is (front.ts forwards before entry)", async () => {
    const k = await keyPair("k1")
    const link = fakeLink([k.pub])
    link.down = true
    const verify = linkedVerifier(link, clock().now)
    expect(await verify.ready()).toBe("unchecked")
    link.down = false
    expect(await verify.ready()).toBe("ready")
    // A held set stays ready through a failed read, so a verification after `ready` is always judged.
    link.down = true
    expect(await verify.ready()).toBe("ready")
    await expect(verify(async (keys) => jwtVerify(await k.sign(), keys, options))).resolves.toBeDefined()
  })

  it("marks only the responses a failed link call produced", () => {
    const refused = Response.json({ error: { code: "owner.unreachable" } }, { status: 503 })
    expect(isUnchecked(refused)).toBe(false)
    expect(isUnchecked(markUnchecked(refused))).toBe(true)
    expect(isUnchecked(Response.json({ error: { code: "owner.unreachable" } }, { status: 503 }))).toBe(false)
  })

  const socket = (protocols?: string, authorization?: string) =>
    new Request("https://api.example/v1/wire/team", { headers: { upgrade: "websocket", ...(protocols ? { "sec-websocket-protocol": protocols } : {}), ...(authorization ? { authorization } : {}) } })

  it("forwards a header-authenticated socket unchanged, issuing no ticket", async () => {
    let issued = 0
    const request = socket("cmux.wire.v1, team.t1", "Bearer abc")
    const forwarded = await forwardedUnchecked(request, async () => (issued++, "fresh"))
    expect(forwarded).toBe(request)
    expect(issued).toBe(0)
  })

  it("forwards a ticket socket with a fresh ticket in place of the spent one, the other subprotocols kept", async () => {
    const forwarded = await forwardedUnchecked(socket("cmux.wire.v1, ticket.spent, team.t1"), async () => "fresh")
    expect(forwarded?.headers.get("sec-websocket-protocol")).toBe("cmux.wire.v1, ticket.fresh, team.t1")
    expect(forwarded?.headers.get("upgrade")).toBe("websocket")
  })

  it("forwards nothing when a ticket was spent and none could be issued (the front's own answer stands)", async () => {
    expect(await forwardedUnchecked(socket("cmux.wire.v1, ticket.spent"), async () => undefined)).toBeUndefined()
  })
})
