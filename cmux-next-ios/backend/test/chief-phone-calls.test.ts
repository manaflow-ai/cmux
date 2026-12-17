import { runDurableObjectAlarm } from "cloudflare:test"
import { env } from "cloudflare:workers"
import { describe, expect, it } from "vitest"
import type { ChiefCallRoom } from "../src/chief-phone/room.ts"
import { DAY_MS } from "../src/chief-phone/rules.ts"
import { userHubName, type TeamHub } from "../src/team-hub.ts"
import { call, connect, worker } from "./helpers.ts"
import { BASE, callMacOf, hook, OWNER_PHONE, openSocket, streamUrlOf, verifiedUser, voicemail, wavOf } from "./chief-phone-helpers.ts"

// A call to the Chief: the Mac answers through the call room, or the caller leaves a voicemail the Mac picks up
// (PROTOCOL.md "Chief phone").

const rooms = (env as unknown as { CHIEF_CALL_ROOM: DurableObjectNamespace<ChiefCallRoom> }).CHIEF_CALL_ROOM
const hubs = (env as unknown as { TEAM_HUB: DurableObjectNamespace<TeamHub> }).TEAM_HUB

const ring = async (u: { number: string }, sid = `CA${crypto.randomUUID().replace(/-/g, "")}`) => ({ sid, ...(await hook("voice", { To: u.number, From: OWNER_PHONE, CallSid: sid })) })

describe("Mac offline", () => {
  it("goes to voicemail, which the Mac lists, downloads and deletes", async () => {
    const u = await verifiedUser()
    const r = await ring(u)
    expect(r.text).toContain("<Say>Your Mac isn&apos;t available right now, so Chief can&apos;t pick up. Leave a message after the tone and Chief will get it when your Mac is back.</Say>")
    expect(r.text).toContain(`<Record maxLength="120" playBeep="true" action="${BASE}/v1/chief-phone/hooks/voicemail" method="POST"/>`)
    const wav = wavOf(1500)
    const left = await voicemail({ To: u.number, From: OWNER_PHONE, CallSid: r.sid, RecordingDuration: "2" }, wav)
    expect(left.text).toContain("<Say>Got it. Goodbye.</Say><Hangup/>")

    const state = (await call("GET", "/v1/me/chief-phone", u.tok)).json
    expect(state.voicemail).toEqual({ waiting: 1 })
    expect(state.recent[0]).toMatchObject({ kind: "voicemail", seconds: 2 })
    const list = (await call("GET", "/v1/me/chief-phone/voicemails", u.tok)).json
    expect(list).toEqual([{ id: expect.stringMatching(/^[0-9a-f]{32}$/), at: expect.any(String), seconds: 2, from_masked: "+14••• ••0123" }])
    const audio = await worker.fetch(`${BASE}/v1/me/chief-phone/voicemails/${list[0].id}/audio`, { headers: { authorization: `Bearer ${u.tok}` } })
    expect(audio.headers.get("content-type")).toBe("audio/wav")
    expect(new Uint8Array(await audio.arrayBuffer())).toEqual(wav)

    // The Mac that comes back hears it on its hello.
    const mac = await callMacOf(u)
    await mac.sock.until((s) => s.frames.some((f) => f.type === "chief_voicemail"))
    expect(mac.sock.frames.find((f) => f.type === "chief_voicemail")).toEqual({ type: "chief_voicemail", waiting: 1 })

    expect((await call("DELETE", `/v1/me/chief-phone/voicemails/${list[0].id}`, u.tok)).json).toEqual({ deleted: true, id: list[0].id })
    expect((await call("DELETE", `/v1/me/chief-phone/voicemails/${list[0].id}`, u.tok)).status).toBe(404)
    expect((await call("GET", "/v1/me/chief-phone/voicemails", u.tok)).json).toEqual([])
    mac.sock.ws.close()
  })

  it("a Mac without chief-phone-v1 counts as offline", async () => {
    const u = await verifiedUser()
    const mac = await callMacOf(u, [])
    expect((await call("GET", "/v1/me/chief-phone", u.tok)).json.mac).toEqual({ online: false, reason: "not_supported" })
    expect((await ring(u)).text).toContain("<Record")
    expect(mac.sock.frames.some((f) => f.type === "chief_call")).toBe(false)
    mac.sock.ws.close()
  })

  it("keeps 20 voicemails at most, and none past 7 days", async () => {
    const u = await verifiedUser()
    for (let i = 0; i < 21; i++) await voicemail({ To: u.number, From: OWNER_PHONE, CallSid: `CAvm${i}`, RecordingDuration: String(i + 1) }, wavOf(20))
    const list = (await call("GET", "/v1/me/chief-phone/voicemails", u.tok)).json
    expect(list).toHaveLength(20)
    expect(list[0].seconds).toBe(2)
    const hub = hubs.get(hubs.idFromName(userHubName(u.sub)))
    expect(await hub.chiefPhone({ ownerKey: u.sub, space: "" }).voicemails(Date.now() + 7 * DAY_MS + 1)).toEqual([])
    expect((await call("GET", "/v1/me/chief-phone", u.tok)).json.voicemail).toEqual({ waiting: 0 })
  })

  it("refuses a voicemail upload whose body is not the signed one", async () => {
    const u = await verifiedUser()
    const url = `${BASE}/v1/chief-phone/hooks/voicemail?To=${encodeURIComponent(u.number)}&CallSid=CAz&bodySHA256=${"0".repeat(64)}`
    const { sign } = await import("../src/chief-phone/signature.ts")
    const { SIM_KEY } = await import("./chief-phone-helpers.ts")
    const res = await worker.fetch(url, { method: "POST", headers: { "content-type": "audio/wav", "x-twilio-signature": await sign(SIM_KEY, url) }, body: wavOf(20) })
    expect(res.status).toBe(403)
  })
})

describe("Mac online", () => {
  it("streams the call to the Mac, relays both ways verbatim and ends on the Mac's hangup", async () => {
    const u = await verifiedUser()
    const mac = await callMacOf(u)
    expect((await call("GET", "/v1/me/chief-phone", u.tok)).json.mac).toEqual({ online: true, reason: null })
    const r = await ring(u)
    expect(r.text).toMatch(new RegExp(`<Connect action="${BASE}/v1/chief-phone/hooks/after" method="POST"><Stream url="wss://api\\.test/v1/chief-phone/calls/[0-9a-f]{32}/media/\\d{13}\\.[A-Za-z0-9_-]{43}"/></Connect>`))

    await mac.sock.until((s) => s.frames.some((f) => f.type === "chief_call"))
    const ringFrame = mac.sock.frames.find((f) => f.type === "chief_call")
    expect(ringFrame).toEqual({ type: "chief_call", callId: expect.stringMatching(/^[0-9a-f]{32}$/), ticket: expect.stringContaining(mac.deviceId), roomUrl: `wss://api.test/v1/chief-phone/calls/${ringFrame.callId}/mac`, fromMasked: "+14••• ••0123", startedAt: expect.any(String) })

    // The carrier joins first and sends its opening frames and some audio before the Mac is there.
    const carrier = (await openSocket(streamUrlOf(r.text))).sock!
    const connected = JSON.stringify({ event: "connected", protocol: "Call", version: "1.0.0" })
    const start = JSON.stringify({ event: "start", streamSid: "MZ1", start: { streamSid: "MZ1", mediaFormat: { encoding: "audio/x-mulaw", sampleRate: 8000, channels: 1 } } })
    const media = (n: number) => JSON.stringify({ event: "media", streamSid: "MZ1", media: { track: "inbound", chunk: String(n), payload: "//////////8=" } })
    carrier.ws.send(connected)
    carrier.ws.send(start)
    for (let i = 0; i < 3; i++) carrier.ws.send(media(i))
    // The same media token never opens a second carrier socket.
    expect((await openSocket(streamUrlOf(r.text))).status).not.toBe(101)

    expect((await openSocket(`${ringFrame.roomUrl}?ticket=x`)).status).toBe(403)
    const room = (await openSocket(`${ringFrame.roomUrl}?ticket=${encodeURIComponent(ringFrame.ticket)}`)).sock!
    await room.until((s) => s.frames.length >= 5)
    expect(room.frames.map((f) => JSON.stringify(f))).toEqual([connected, start, media(0), media(1), media(2)])
    carrier.ws.send(media(3))
    await room.until((s) => s.frames.length >= 6)

    const out = { event: "media", streamSid: "MZ1", media: { payload: "f39/fw==" } }
    room.send(out)
    room.send({ event: "mark", streamSid: "MZ1", mark: { name: "s1" } })
    room.send({ event: "start", streamSid: "nope" })
    room.send({ event: "clear", streamSid: "MZ1" })
    await carrier.until((s) => s.frames.length >= 3)
    expect(carrier.frames.map((f) => f.event)).toEqual(["media", "mark", "clear"])
    expect(carrier.frames[0]).toEqual(out)

    room.send({ event: "hangup" })
    await carrier.until((s) => s.closed)
    await room.until((s) => s.closed)
    const after = await hook("after", { To: u.number, From: OWNER_PHONE, CallSid: r.sid })
    expect(after.text).toBe(`<?xml version="1.0" encoding="UTF-8"?><Response><Hangup/></Response>`)
    expect((await call("GET", "/v1/me/chief-phone", u.tok)).json.recent[0]).toMatchObject({ kind: "answered", id: ringFrame.callId })
    mac.sock.ws.close()
  })

  it("a second call while one is live goes to voicemail with the busy line", async () => {
    const u = await verifiedUser()
    const mac = await callMacOf(u)
    expect((await ring(u)).text).toContain("<Connect")
    expect((await ring(u)).text).toContain("<Say>Chief is on another call.")
    mac.sock.ws.close()
  })

  it("goes to voicemail when the Mac never joins", async () => {
    const u = await verifiedUser()
    const mac = await callMacOf(u)
    const r = await ring(u)
    await mac.sock.until((s) => s.frames.some((f) => f.type === "chief_call"))
    const callId = mac.sock.frames.find((f) => f.type === "chief_call").callId
    const carrier = (await openSocket(streamUrlOf(r.text))).sock!
    // The 5 s join window ends.
    expect(await runDurableObjectAlarm(rooms.get(rooms.idFromName(callId)))).toBe(true)
    await carrier.until((s) => s.closed)
    const after = await hook("after", { To: u.number, From: OWNER_PHONE, CallSid: r.sid })
    expect(after.text).toContain("<Record")
    expect(after.text).toContain("Your Mac isn&apos;t available right now")
    // A late Mac finds the call over.
    const ticket = mac.sock.frames.find((f) => f.type === "chief_call").ticket
    expect((await openSocket(`${BASE}/v1/chief-phone/calls/${callId}/mac?ticket=${encodeURIComponent(ticket)}`)).status).toBe(410)
    expect((await call("GET", "/v1/me/chief-phone", u.tok)).json.recent[0]).toMatchObject({ kind: "missed", seconds: 0 })
    // The busy rule lets the next call through.
    expect((await ring(u)).text).toContain("<Connect")
    mac.sock.ws.close()
  })

  it("a Mac that drops before answering sends the caller to voicemail", async () => {
    const u = await verifiedUser()
    const mac = await callMacOf(u)
    const r = await ring(u)
    await mac.sock.until((s) => s.frames.some((f) => f.type === "chief_call"))
    const f = mac.sock.frames.find((x) => x.type === "chief_call")
    const carrier = (await openSocket(streamUrlOf(r.text))).sock!
    const room = (await openSocket(`${f.roomUrl}?ticket=${encodeURIComponent(f.ticket)}`)).sock!
    room.ws.close(1000)
    await carrier.until((s) => s.closed)
    expect((await hook("after", { To: u.number, From: OWNER_PHONE, CallSid: r.sid })).text).toContain("<Record")
    mac.sock.ws.close()
  })

  it("a ticket for another Mac is refused", async () => {
    const u = await verifiedUser()
    const mac = await callMacOf(u)
    await ring(u)
    await mac.sock.until((s) => s.frames.some((f) => f.type === "chief_call"))
    const f = mac.sock.frames.find((x) => x.type === "chief_call")
    const forged = f.ticket.replace(mac.deviceId, crypto.randomUUID())
    expect((await openSocket(`${f.roomUrl}?ticket=${encodeURIComponent(forged)}`)).status).toBe(403)
    mac.sock.ws.close()
  })
})

describe("account deletion", () => {
  it("releases the number", async () => {
    const u = await verifiedUser()
    const sock = await connect(u.tok, u.team, (await callMacOf(u)).deviceId)
    expect((await call("DELETE", "/v1/me", u.tok)).status).toBe(200)
    expect((await hook("voice", { To: u.number, From: OWNER_PHONE, CallSid: "CAd" })).text).toContain("isn&apos;t taking calls")
    sock.ws.close()
  })
})
