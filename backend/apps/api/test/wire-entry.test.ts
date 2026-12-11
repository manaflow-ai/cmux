import { describe, expect, it } from "vitest"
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
