import { describe, expect, it } from "vitest"
import { call, connect, register, token } from "./helpers.ts"

// PROTOCOL.md "Signed-out Mac": a Mac whose cmux lost its account says `signed_out` before its host stops, so the
// phone shows "signed out — sign in on the Mac" instead of "Last seen" (I29, 2026-12-03).
describe("signed_out", () => {
  it("marks the Mac signed out in presence, hello and /v1/me/macs, and clears it when the Mac connects again", async () => {
    const team = "personal-alice"
    const alice = await token("alice")
    const phone = await register(alice, "phone", team)
    const mac = await register(alice, "mac", team)
    const p = await connect(alice, team, phone)
    const m = await connect(alice, team, mac)
    await p.until((s) => s.frames.some((f) => f.type === "presence" && f.mac.deviceId === mac && f.mac.online))

    m.send({ type: "signed_out" })
    await p.until((s) => s.frames.some((f) => f.type === "presence" && f.mac.deviceId === mac && f.mac.signedOutAt))
    m.ws.close()
    await p.until((s) => s.frames.some((f) => f.type === "presence" && f.mac.deviceId === mac && !f.mac.online))
    const last = p.frames.filter((f) => f.type === "presence" && f.mac.deviceId === mac).at(-1)!.mac
    expect(last.online).toBe(false)
    expect(Date.parse(last.signedOutAt)).toBeGreaterThan(0)

    // A phone that connects later still reads it: in its hello and in the REST list.
    const late = await connect(alice, team, await register(alice, "phone", team))
    await late.until((s) => s.frames.some((f) => f.type === "hello"))
    expect(late.frames[0].macs.find((x: any) => x.deviceId === mac).signedOutAt).toBe(last.signedOutAt)
    late.ws.close()
    const listed = (await call("GET", "/v1/me/macs", alice)).json.macs.find((x: any) => x.deviceId === mac)
    expect(listed).toMatchObject({ online: false, signedOutAt: last.signedOutAt })

    // Signed in again: the host connects, and the mark is gone everywhere.
    const again = await connect(alice, team, mac)
    await p.until((s) => s.frames.filter((f) => f.type === "presence" && f.mac.deviceId === mac && f.mac.online).length >= 2)
    expect(p.frames.filter((f) => f.type === "presence" && f.mac.deviceId === mac).at(-1)!.mac.signedOutAt).toBeUndefined()
    expect((await call("GET", "/v1/me/macs", alice)).json.macs.find((x: any) => x.deviceId === mac).signedOutAt).toBeUndefined()
    again.ws.close()
    p.ws.close()
  })

  it("refuses a phone's signed_out", async () => {
    const team = "personal-alice"
    const alice = await token("alice")
    const phone = await connect(alice, team, await register(alice, "phone", team))
    phone.send({ type: "signed_out" })
    await phone.until((s) => s.frames.some((f) => f.type === "error" && /only a Mac/.test(f.message)))
    phone.ws.close()
  })
})
