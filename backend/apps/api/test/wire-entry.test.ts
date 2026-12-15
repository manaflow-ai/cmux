import { describe, expect, it } from "vitest"
import { frontServes, type FrontEnv } from "../src/front.ts"
import { apiHandler } from "../src/http.ts"
import { rootResponse, servedAtFront, wireRoute } from "../src/wire-entry.ts"

const req = (upgrade?: string) => new Request("https://api.example/", { headers: upgrade ? { Upgrade: upgrade } : {} })

describe("the front Worker's own paths", () => {
  it("serves the root, the ticket and each wire socket", () => {
    for (const p of ["/", "/v1/wire/ticket"]) expect(servedAtFront(req(), p)).toBe(true)
    for (const p of ["/v1/wire/user", "/v1/wire/team", "/v1/wire/feed", "/v1/wire/cloud", "/v1/wire/conv/conv_01HZZZZZZZZZZZZZZZZZZZZZZZ", "/v1/wire/mux/agent_a1", "/v1/wire/host/host_abcdefghij0123456789"])
      expect(servedAtFront(req("websocket"), p)).toBe(true)
  })

  it("forwards a wire path without an upgrade, and every other path", () => {
    expect(servedAtFront(req(), "/v1/wire/user")).toBe(false)
    for (const p of ["/v1/ops", "/v1/openapi.json", "/v1/model-gateway/x", "/v1/wire/conv/nope", "/v1/inference/models"]) expect(servedAtFront(req("websocket"), p)).toBe(false)
  })

  it("names the scope and id of each socket", () => {
    expect(wireRoute(req("websocket"), "/v1/wire/mux/agent_a1")).toEqual({ scope: "mux", id: "agent_a1" })
    expect(wireRoute(req("websocket"), "/v1/wire/team")).toEqual({ scope: "team" })
  })
})

describe("the front's root", () => {
  it("answers what the API router answers for a path it has no route for", async () => {
    const [api, front] = [await apiHandler(new Request("https://api.example/")), rootResponse()]
    expect([front.status, await front.text()]).toEqual([api.status, await api.text()])
  })
})

describe("the front without its secrets", () => {
  const env = (secrets: Partial<Record<"JWT_PRIVATE_JWK" | "STACK_SECRET_SERVER_KEY", string>>) => ({ ...secrets }) as unknown as FrontEnv
  const both = { JWT_PRIVATE_JWK: "{}", STACK_SECRET_SERVER_KEY: "k" }

  it("serves the ticket and the sockets only once both secrets are set", () => {
    expect(frontServes(req(), "/v1/wire/ticket", env(both))).toBe(true)
    expect(frontServes(req("websocket"), "/v1/wire/user", env(both))).toBe(true)
    for (const partial of <Array<Partial<Record<"JWT_PRIVATE_JWK" | "STACK_SECRET_SERVER_KEY", string>>>>[{}, { JWT_PRIVATE_JWK: "{}" }, { STACK_SECRET_SERVER_KEY: "k" }, { ...both, STACK_SECRET_SERVER_KEY: "" }]) {
      expect(frontServes(req(), "/v1/wire/ticket", env(partial))).toBe(false)
      expect(frontServes(req("websocket"), "/v1/wire/user", env(partial))).toBe(false)
    }
  })

  it("serves the ticket and the sockets with neither secret once FRONT_LINK is bound (front-link.ts)", () => {
    const linked = { FRONT_LINK: {} } as unknown as FrontEnv
    expect(frontServes(req(), "/v1/wire/ticket", linked)).toBe(true)
    expect(frontServes(req("websocket"), "/v1/wire/user", linked)).toBe(true)
    expect(frontServes(req(), "/v1/ops", linked)).toBe(false)
  })

  it("still answers the root, which reads no secret", () => {
    expect(frontServes(req(), "/", env({}))).toBe(true)
  })

  it("forwards every other path either way", () => {
    expect(frontServes(req(), "/v1/ops", env(both))).toBe(false)
  })
})
