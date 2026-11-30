import { describe, expect, it } from "vitest"
import { connect, register, token } from "./helpers.ts"

// RFD 0142 T-d: a Mac offers a peer relay with `peer_relay`; its presence carries the offer while its socket is open.
describe("peer_relay", () => {
  it("puts a Mac's offer in its presence, withdraws it on an empty url, and drops it with the socket", async () => {
    const team = "personal-alice"
    const alice = await token("alice")
    const phone = await register(alice, "phone", team)
    const mac = await register(alice, "mac", team)
    const p = await connect(alice, team, phone)
    const m = await connect(alice, team, mac)
    await p.until((s) => s.frames.some((f) => f.type === "presence" && f.mac.deviceId === mac && f.mac.online))
    const url = "https://mac.example/v1/relay"
    m.send({ type: "peer_relay", url })
    await p.until((s) => s.frames.some((f) => f.type === "presence" && f.mac.peerRelay?.url === url))
    const offered = p.frames.find((f) => f.type === "presence" && f.mac.peerRelay)!.mac.peerRelay
    expect(offered).toMatchObject({ deviceId: mac, url, atMs: expect.any(Number) })
    expect(typeof offered.userId).toBe("string")

    // A phone that connects now hears the offer in its hello.
    const late = await connect(alice, team, await register(alice, "phone", team))
    await late.until((s) => s.frames.some((f) => f.type === "hello"))
    expect(late.frames[0].macs.find((x: any) => x.deviceId === mac).peerRelay).toMatchObject({ url })
    late.ws.close()

    const before = p.frames.length
    m.send({ type: "peer_relay", url: "" })
    await p.until((s) => s.frames.slice(before).some((f) => f.type === "presence" && f.mac.deviceId === mac))
    expect(p.frames.slice(before).find((f) => f.type === "presence")!.mac.peerRelay).toBeUndefined()

    m.send({ type: "peer_relay", url })
    await p.until((s) => s.frames.filter((f) => f.type === "presence" && f.mac.peerRelay).length >= 2)
    m.ws.close()
    await p.until((s) => s.frames.some((f) => f.type === "presence" && f.mac.deviceId === mac && !f.mac.online))
    expect(p.frames.filter((f) => f.type === "presence").at(-1)!.mac.peerRelay).toBeUndefined()
    p.ws.close()
  })

  it("refuses a phone's offer and a url that is not https or too long", async () => {
    const team = "personal-alice"
    const alice = await token("alice")
    const phone = await connect(alice, team, await register(alice, "phone", team))
    phone.send({ type: "peer_relay", url: "https://phone.example/v1/relay" })
    await phone.until((s) => s.frames.some((f) => f.type === "error" && /only a Mac/.test(f.message)))
    const mac = await connect(alice, team, await register(alice, "mac", team))
    for (const url of ["http://mac.example/v1/relay", "not a url", `https://mac.example/${"a".repeat(600)}`, 7]) {
      mac.send({ type: "peer_relay", url })
    }
    await mac.until((s) => s.frames.filter((f) => f.type === "error" && /https URL/.test(f.message)).length === 4)
    phone.ws.close()
    mac.ws.close()
  })
})
