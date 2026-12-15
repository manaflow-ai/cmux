import { env } from "cloudflare:workers"
import { describe, expect, it } from "vitest"
import { personalTeamIdFor, userIdFor } from "../src/domains/user.ts"
import type { Env } from "../src/env.ts"
import front, { type FrontEnv } from "../src/front.ts"
import { linkedStack, type FrontLinkRpc } from "../src/front-link.ts"
import { selectTeam } from "../src/team-select.ts"
import { reissueTicket, spendTicketAtEntry } from "../src/wire-ticket.ts"
import { PROJECT, teamIdOf } from "./team-stack-support.ts"

const workerEnv = env as unknown as Env

/**
 * The front Worker never answers differently from the API (front.ts): when a FRONT_LINK call fails, the front does
 * not know the API's answer, so it forwards the whole request over `API` instead of answering it itself.
 */
describe("the front forwards an unchecked request to the API", { timeout: 60_000 }, () => {
  const apiStub = () => {
    const seen: Array<Request> = []
    return { seen, API: { fetch: async (r: Request) => (seen.push(r), new Response("from the api", { status: 299 })) } as unknown as Fetcher }
  }

  it("forwards a ticket socket before spending its ticket when no key set is held and the API's cannot be read", async () => {
    const user = userIdFor(PROJECT, crypto.randomUUID())
    const ticket = await reissueTicket(workerEnv, { principal: { identity: `test:${user}`, kind: "session", user, team: personalTeamIdFor(user) }, scope: "user" })
    expect(ticket).toBeDefined()
    const { seen, API } = apiStub()
    const link: FrontLinkRpc = { apiJwks: () => Promise.reject(new Error("binding unavailable")), stackUserTeams: () => Promise.reject(new Error("binding unavailable")) }
    // A fresh ENVIRONMENT: this isolate's verifier for it has never held a key set (front-link.ts linkedVerifierFor).
    const raw = { ...workerEnv, ENVIRONMENT: `front-unchecked-${crypto.randomUUID()}`, JWT_PRIVATE_JWK: "", FRONT_LINK: link, API } as unknown as FrontEnv
    const request = new Request("https://api.example/v1/wire/user", { headers: { upgrade: "websocket", "sec-websocket-protocol": `cmux.wire.v1, ticket.${ticket}` } })
    const response = await front.fetch(request, raw)
    expect([response.status, await response.text()]).toEqual([299, "from the api"])
    expect(seen).toHaveLength(1)
    expect(seen[0]!.headers.get("sec-websocket-protocol")).toBe(`cmux.wire.v1, ticket.${ticket}`)
    // The API spends it as the first: the front spent nothing.
    expect((await spendTicketAtEntry(seen[0]!, workerEnv))?.principal?.user).toBe(user)
  })

  it("forwards the ticket mint, body unread, when no key set is held and the API's cannot be read", async () => {
    const { seen, API } = apiStub()
    const link: FrontLinkRpc = { apiJwks: () => Promise.reject(new Error("binding unavailable")), stackUserTeams: () => Promise.reject(new Error("binding unavailable")) }
    const raw = { ...workerEnv, ENVIRONMENT: `front-unchecked-${crypto.randomUUID()}`, JWT_PRIVATE_JWK: "", FRONT_LINK: link, API } as unknown as FrontEnv
    const response = await front.fetch(new Request("https://api.example/v1/wire/ticket", { method: "POST", headers: { authorization: "Bearer x" }, body: JSON.stringify({ scope: "user" }) }), raw)
    expect(response.status).toBe(299)
    expect(await seen[0]!.json()).toEqual({ scope: "user" })
  })

  const session = () => {
    const stackUser = crypto.randomUUID()
    const user = userIdFor(PROJECT, stackUser)
    return { identity: `test:${stackUser}`, kind: "session" as const, user, team: personalTeamIdFor(user), stack_user_id: stackUser }
  }
  const deps = (answer: () => ReturnType<FrontLinkRpc["stackUserTeams"]>) => ({ stack: linkedStack({ stackUserTeams: answer }), pace: async () => true, now: () => Date.now() })

  it("marks a team selection unchecked when the Stack read over FRONT_LINK failed (wire-entry.ts marks its 503, front.ts forwards)", async () => {
    const selected = await selectTeam(workerEnv, session(), teamIdOf(crypto.randomUUID()), deps(() => Promise.reject(new Error("binding unavailable"))))
    expect(selected).toMatchObject({ ok: false, code: "owner.unreachable", unchecked: true })
  })

  it("forwards a ticket socket whose Stack read over FRONT_LINK failed, with a fresh ticket in place of the one it spent", async () => {
    const principal = session()
    const ticket = await reissueTicket(workerEnv, { principal, scope: "team" })
    const { seen, API } = apiStub()
    const link: FrontLinkRpc = { apiJwks: () => Promise.reject(new Error("unused")), stackUserTeams: () => Promise.reject(new Error("binding unavailable")) }
    // The front's own keys stand in (frontKeys ready); no Stack server key, so the heal reads over FRONT_LINK.
    const raw = { ...workerEnv, STACK_SECRET_SERVER_KEY: "", FRONT_LINK: link, API } as unknown as FrontEnv
    const team = teamIdOf(crypto.randomUUID())
    const request = new Request("https://api.example/v1/wire/team", { headers: { upgrade: "websocket", "sec-websocket-protocol": `cmux.wire.v1, ticket.${ticket}, team.${team}` } })
    const response = await front.fetch(request, raw)
    expect(response.status).toBe(299)
    const offered = seen[0]!.headers.get("sec-websocket-protocol")!.split(", ")
    expect(offered).toHaveLength(3)
    expect(offered).toContain(`team.${team}`)
    const fresh = offered.find((p) => p.startsWith("ticket."))!
    expect(fresh).not.toBe(`ticket.${ticket}`)
    // The API spends the fresh ticket as the first, for the same person and scope; the front's is spent.
    expect(await spendTicketAtEntry(seen[0]!, workerEnv)).toMatchObject({ principal: { user: principal.user, stack_user_id: principal.stack_user_id }, scope: "team" })
    expect((await spendTicketAtEntry(request, workerEnv))?.principal).toBeNull()
  })

  it("does not mark it when Stack itself did not answer the API: the API's own heal answers the same 503", async () => {
    const selected = await selectTeam(workerEnv, session(), teamIdOf(crypto.randomUUID()), deps(async () => "unread"))
    expect(selected).toMatchObject({ ok: false, code: "owner.unreachable" })
    expect(selected).not.toHaveProperty("unchecked")
  })
})
