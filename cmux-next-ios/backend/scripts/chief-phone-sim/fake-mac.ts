#!/usr/bin/env bun
/**
 * A stand-in Mac for trying the carrier simulator end to end before the real host bridge exists: it registers
 * with `chief-phone-v1`, keeps its signaling socket open, answers each `chief_call` by joining the call room, and
 * after each caller line (energy VAD: speech, then 600 ms quiet) speaks a fixed reply with /usr/bin/say as 20 ms
 * μ-law frames in real time, a mark after it. It ends the call with `hangup` after --lines replies. On
 * `chief_voicemail` it lists, downloads (to --out) and deletes each voicemail.
 *
 *   bun scripts/chief-phone-sim/fake-mac.ts --api http://localhost:8787 --token-file /tmp/chief-sim/token --sub sim-user
 */

import { mkdirSync, readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { parseArgs } from "node:util"
import { decodeUlaw, encodeUlaw, FRAME, synthesize } from "./audio.ts"

const { values: o } = parseArgs({
  options: {
    api: { type: "string", default: "http://localhost:8787" },
    "token-file": { type: "string" },
    sub: { type: "string" },
    reply: { type: "string", default: "This is the stand in Mac. I heard you." },
    lines: { type: "string", default: "2" },
    out: { type: "string", default: "chief-phone-sim-out/voicemail" }
  }
})
if (!o["token-file"] || !o.sub) throw new Error("--token-file and --sub are required")
const api = o.api!.replace(/\/+$/, "")
const token = readFileSync(o["token-file"], "utf8").trim()
const team = `personal-${o.sub}`
const deviceId = crypto.randomUUID()
const log = (msg: string, data: Record<string, unknown> = {}) => console.log(JSON.stringify({ at: new Date().toISOString(), msg, ...data }))
const app = (method: string, path: string, body?: unknown) =>
  fetch(`${api}${path}`, { method, headers: { authorization: `Bearer ${token}`, "content-type": "application/json" }, ...(body ? { body: JSON.stringify(body) } : {}) })

const reg = await app("POST", "/v1/devices", { deviceId, kind: "mac", name: "Stand-in Mac", teamId: team, capabilities: ["chief-phone-v1"] })
if (!reg.ok) throw new Error(`register: ${reg.status} ${await reg.text()}`)
const signal = new WebSocket(`${api.replace(/^http/, "ws")}/v1/teams/${team}/signal?deviceId=${deviceId}`, ["cmux-mobile.v1", `bearer.${token}`])
signal.addEventListener("open", () => log("signaling open", { deviceId }))
signal.addEventListener("close", (e) => (log("signaling closed", { code: e.code }), process.exit(1)))
setInterval(() => signal.readyState === WebSocket.OPEN && signal.send("ping"), 15_000)
signal.addEventListener("message", (e) => {
  if (e.data === "pong") return
  const f = JSON.parse(String(e.data))
  if (f.type === "chief_call") answer(f)
  else if (f.type === "chief_voicemail") void takeVoicemail(f.waiting)
  else log("signal", { type: f.type })
})

const takeVoicemail = async (waiting: number) => {
  log("voicemail waiting", { waiting })
  mkdirSync(o.out!, { recursive: true })
  const list = (await (await app("GET", "/v1/me/chief-phone/voicemails")).json()) as Array<{ id: string; seconds: number; from_masked: string }>
  for (const v of list) {
    const audio = new Uint8Array(await (await app("GET", `/v1/me/chief-phone/voicemails/${v.id}/audio`)).arrayBuffer())
    writeFileSync(join(o.out!, `${v.id}.wav`), audio)
    await app("DELETE", `/v1/me/chief-phone/voicemails/${v.id}`)
    log("voicemail taken", { id: v.id, seconds: v.seconds, from: v.from_masked, bytes: audio.byteLength })
  }
}

const answer = (f: { callId: string; ticket: string; roomUrl: string; fromMasked: string }) => {
  log("ringing", { callId: f.callId, from: f.fromMasked })
  const room = new WebSocket(`${f.roomUrl}?ticket=${encodeURIComponent(f.ticket)}`)
  let streamSid = ""
  let speech = 0
  let quiet = 0
  let speaking = false
  let replies = 0
  const reply = synthesize(o.reply!)
  const speak = async () => {
    speaking = true
    const t0 = performance.now()
    for (let i = 0, n = 0; i < reply.length; i += FRAME, n++) {
      await new Promise((r) => setTimeout(r, Math.max(0, t0 + n * 20 - performance.now())))
      if (room.readyState !== WebSocket.OPEN) return
      const pcm = new Int16Array(FRAME)
      pcm.set(reply.subarray(i, i + FRAME))
      room.send(JSON.stringify({ event: "media", streamSid, media: { payload: Buffer.from(encodeUlaw(pcm)).toString("base64") } }))
    }
    room.send(JSON.stringify({ event: "mark", streamSid, mark: { name: `reply-${replies}` } }))
    speaking = false
    if (++replies >= Number(o.lines)) {
      log("hanging up", { callId: f.callId })
      room.send(JSON.stringify({ event: "hangup" }))
    }
  }
  room.addEventListener("open", () => log("joined the call room"))
  room.addEventListener("close", (e) => log("call room closed", { code: e.code }))
  room.addEventListener("message", (e) => {
    const m = JSON.parse(String(e.data))
    if (m.event === "start") streamSid = m.streamSid ?? m.start?.streamSid ?? ""
    if (m.event === "stop") log("caller hung up")
    if (m.event === "mark") log("mark played", { name: m.mark?.name })
    if (m.event !== "media" || speaking) return
    const pcm = decodeUlaw(new Uint8Array(Buffer.from(m.media.payload, "base64")))
    const rms = Math.sqrt(pcm.reduce((s, x) => s + x * x, 0) / pcm.length)
    if (rms > 500) {
      speech++
      quiet = 0
    } else if (speech >= 3) {
      if (++quiet >= 30) {
        speech = 0
        quiet = 0
        log("caller line settled")
        void speak()
      }
    } else speech = 0
  })
}
