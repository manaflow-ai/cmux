import { describe, expect, it } from "vitest"
import { connect, register, token } from "./helpers.ts"

// Leo, 2026-11-30: a Mac whose app signed out read "offline" on the phone. Its host says `signed_out` on its socket
// before the app stops it; presence then says `signedOut` until the Mac connects again.
describe("signed_out", () => {
  it("lists a Mac signed out once it says so, through its socket closing, until it connects again", async () => {
    const team = "personal-alice"
    const alice = await token("alice")
    const phone = await register(alice, "phone", team)
    const mac = await register(alice, "mac", team)
    const p = await connect(alice, team, phone)
    const m = await connect(alice, team, mac)
    await p.until((s) => s.frames.some((f) => f.type === "presence" && f.mac.deviceId === mac && f.mac.online))
    expect(p.frames.find((f) => f.type === "presence" && f.mac.deviceId === mac)!.mac.signedOut).toBeUndefined()

    m.send({ type: "signed_out" })
    await p.until((s) => s.frames.some((f) => f.type === "presence" && f.mac.deviceId === mac && f.mac.signedOut === true))
    m.ws.close()
    await p.until((s) => s.frames.some((f) => f.type === "presence" && f.mac.deviceId === mac && !f.mac.online))
    expect(p.frames.filter((f) => f.type === "presence" && f.mac.deviceId === mac).at(-1)!.mac).toMatchObject({ online: false, signedOut: true })

    // A phone that connects now hears it in its hello.
    const late = await connect(alice, team, await register(alice, "phone", team))
    await late.until((s) => s.frames.some((f) => f.type === "hello"))
    expect(late.frames[0].macs.find((x: any) => x.deviceId === mac)).toMatchObject({ online: false, signedOut: true })
    late.ws.close()

    // Signed in again: the Mac connects, and the mark is gone.
    const before = p.frames.length
    const again = await connect(alice, team, mac)
    await p.until((s) => s.frames.slice(before).some((f) => f.type === "presence" && f.mac.deviceId === mac && f.mac.online))
    expect(p.frames.slice(before).filter((f) => f.type === "presence" && f.mac.deviceId === mac).at(-1)!.mac.signedOut).toBeUndefined()
    again.ws.close()
    p.ws.close()
  })

  it("refuses a phone's signed_out", async () => {
    const team = "personal-alice"
    const alice = await token("alice")
    const phone = await connect(alice, team, await register(alice, "phone", team))
    phone.send({ type: "signed_out" })
    await phone.until((s) => s.frames.some((f) => f.type === "error" && /only a Mac signs out/.test(f.message)))
    phone.ws.close()
  })
})
