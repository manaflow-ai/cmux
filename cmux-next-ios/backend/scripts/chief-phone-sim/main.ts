#!/usr/bin/env bun
/**
 * Chief phone carrier simulator (PROTOCOL.md "Chief phone"): a fake phone network that calls a Chief number on a
 * mobile-api Worker the way the carrier does. It signs each webhook like the carrier (X-Twilio-Signature with the
 * simulator key), follows the TwiML it gets back, and streams the call's audio over the media WebSocket. No real
 * call is placed anywhere.
 *
 *   bun scripts/chief-phone-sim/main.ts --api http://localhost:8787 --key local-chief-phone-sim-key \
 *     --to +15550101234 --from +14155550123 --say "What's on my calendar today?" --say "Thanks, bye"
 *
 * Caller script: `--say TEXT` (spoken with /usr/bin/say) and `--wav FILE` (any 16-bit WAV), in order, repeatable.
 * `--digits CODE` answers a <Gather> (owner verification). Output in --out (default ./chief-phone-sim-out/<time>):
 * call.wav (stereo: left the caller, right what the line played) and timeline.json (events, and per utterance the
 * time from its end to the first audio back).
 *
 * Setup helper (the app's routes, with a Stack bearer in a 0600 file):
 *   bun scripts/chief-phone-sim/main.ts --provision --api http://localhost:8787 --token-file /path/token [--owner +14155550123]
 * prints the number, and with --owner starts the owner check and prints the code to type on the call.
 *
 * Locally, against `wrangler dev` (the top-level config runs the sim carrier with key local-chief-phone-sim-key):
 *   bun scripts/chief-phone-sim/local-auth.ts --dir /tmp/chief-sim --sub sim-user
 *   bunx wrangler dev scripts/chief-phone-sim/worker-entry.ts --port 8799 --var ENVIRONMENT:test \
 *     --var "STACK_TEST_JWKS:$(cat /tmp/chief-sim/jwks.json)"
 *   bun scripts/chief-phone-sim/main.ts --provision --api http://127.0.0.1:8799 --token-file /tmp/chief-sim/token --owner +14155550123
 *   bun scripts/chief-phone-sim/main.ts --api http://127.0.0.1:8799 --to <number> --from +14155550123 --digits <code>
 *   bun scripts/chief-phone-sim/fake-mac.ts --api http://127.0.0.1:8799 --token-file /tmp/chief-sim/token --sub sim-user &
 *   bun scripts/chief-phone-sim/main.ts --api http://127.0.0.1:8799 --to <number> --from +14155550123 --say "What's on my calendar?"
 * (ENVIRONMENT=test is what lets the local Worker take the local key's tokens; fake-mac.ts stands in for the
 * Mac's host bridge, or run the real host against the same Worker.)
 */

import { mkdirSync, readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { parseArgs } from "node:util"
import { sha256Hex, sign } from "../../src/chief-phone/signature.ts"
import { beep, concat, RATE, readWav, synthesize, Track, writeWav } from "./audio.ts"
import { runStream, type Call } from "./stream.ts"
import { parseTwiml, type Verb } from "./twiml.ts"

const { values: o } = parseArgs({
  options: {
    api: { type: "string", default: "http://localhost:8787" },
    key: { type: "string", default: process.env.CHIEF_PHONE_SIM_KEY ?? "local-chief-phone-sim-key" },
    to: { type: "string" },
    from: { type: "string" },
    say: { type: "string", multiple: true },
    wav: { type: "string", multiple: true },
    digits: { type: "string" },
    voice: { type: "string" },
    out: { type: "string" },
    "gap-ms": { type: "string", default: "1200" },
    "reply-wait-ms": { type: "string", default: "20000" },
    "quiet-ms": { type: "string", default: "1200" },
    "max-ms": { type: "string", default: "300000" },
    provision: { type: "boolean", default: false },
    "token-file": { type: "string" },
    owner: { type: "string" }
  },
  allowPositionals: false
})

const api = o.api!.replace(/\/+$/, "")

if (o.provision) {
  if (!o["token-file"]) throw new Error("--provision needs --token-file (a Stack access token in a 0600 file)")
  const token = readFileSync(o["token-file"], "utf8").trim()
  const app = async (method: string, path: string, body?: unknown) => {
    const r = await fetch(`${api}${path}`, { method, headers: { authorization: `Bearer ${token}`, "content-type": "application/json" }, ...(body ? { body: JSON.stringify(body) } : {}) })
    const json = (await r.json().catch(() => null)) as any
    if (!r.ok && !(r.status === 409 && json?.error?.code === "chief_phone.has_number")) throw new Error(`${method} ${path}: ${r.status} ${JSON.stringify(json?.error ?? json)}`)
    return json
  }
  await app("POST", "/v1/me/chief-phone/number", {})
  const state = await app("GET", "/v1/me/chief-phone")
  console.log(`number: ${state.number} (provider ${state.provider}, state ${state.state}, mac ${state.mac.online ? "online" : `offline: ${state.mac.reason}`})`)
  if (o.owner) {
    const v = await app("POST", "/v1/me/chief-phone/owner", { number: o.owner })
    console.log(`owner check: call ${state.number} from ${o.owner} and type ${v.verify.code} (until ${v.verify.expires_at}):`)
    console.log(`  bun scripts/chief-phone-sim/main.ts --api ${api} --to ${state.number} --from ${o.owner} --digits ${v.verify.code}`)
  }
  process.exit(0)
}

if (!o.to || !o.from) throw new Error("--to (the Chief number) and --from (the caller) are required")
const accountSid = `AC${"5".repeat(32)}`
const callSid = `CA${crypto.randomUUID().replace(/-/g, "")}`
const outDir = o.out ?? join("chief-phone-sim-out", new Date().toISOString().replace(/[:.]/g, "-"))
mkdirSync(outDir, { recursive: true })
const started = performance.now()
const events: Array<Record<string, unknown>> = []
const utterances = [
  ...(o.say ?? []).map((text, i) => ({ label: `say ${i + 1}: ${text.slice(0, 40)}`, pcm: synthesize(text, o.voice) })),
  ...(o.wav ?? []).map((file) => ({ label: `wav: ${file}`, pcm: readWav(new Uint8Array(readFileSync(file))) }))
]
const allUtterances = [...utterances]
const call: Call = {
  callSid,
  accountSid,
  caller: new Track(),
  line: new Track(),
  pos: 0,
  utterances,
  gapMs: Number(o["gap-ms"]),
  replyWaitMs: Number(o["reply-wait-ms"]),
  quietMs: Number(o["quiet-ms"]),
  maxMs: Number(o["max-ms"]),
  latencies: [],
  event(kind, data = {}) {
    const e = { kind, callMs: Math.round((call.pos * 1000) / RATE), wallMs: Math.round(performance.now() - started), ...data }
    events.push(e)
    console.log(JSON.stringify(e))
  }
}

const params = (extra: Record<string, string> = {}) => ({ AccountSid: accountSid, CallSid: callSid, From: o.from!, To: o.to!, Direction: "inbound", CallStatus: "in-progress", ApiVersion: "2010-04-01", ...extra })

/** A signed form webhook; answers its TwiML. */
const webhook = async (url: string, form: Record<string, string>): Promise<string> => {
  const res = await fetch(url, { method: "POST", headers: { "content-type": "application/x-www-form-urlencoded", "x-twilio-signature": await sign(o.key!, url, Object.entries(form)) }, body: new URLSearchParams(form).toString() })
  const text = await res.text()
  call.event("webhook", { url: url.replace(api, ""), status: res.status })
  if (res.status !== 200) throw new Error(`${url} answered ${res.status}`)
  return text
}

/** Plays line audio (a <Say>, the tone) without waiting: the call's clock moves by its length. */
const play = (pcm: Int16Array) => {
  call.line.write(call.pos, pcm)
  call.pos += pcm.length
}

/** Follows one TwiML document; answers the next document, or null when the call ends. */
const follow = async (doc: string): Promise<string | null> => {
  for (const verb of parseTwiml(doc)) {
    const next = await perform(verb)
    if (next !== undefined) return next
  }
  call.event("twiml_ended")
  return null
}

const perform = async (v: Verb): Promise<string | null | undefined> => {
  switch (v.name) {
    case "Say":
      call.event("say", { text: v.text })
      play(synthesize(v.text, o.voice))
      return undefined
    case "Pause":
      play(new Int16Array(RATE * Number(v.attrs.length ?? "1")))
      return undefined
    case "Gather": {
      for (const c of v.children) await perform(c)
      if (!o.digits) {
        call.event("gather_no_input")
        return undefined
      }
      call.event("digits", { digits: o.digits })
      return webhook(v.attrs.action!, params({ Digits: o.digits }))
    }
    case "Record": {
      call.event("record_start", { maxLength: v.attrs.maxLength })
      play(beep())
      const said = (utterances.length ? utterances : allUtterances).splice(0)
      const maxSamples = RATE * Number(v.attrs.maxLength ?? "120")
      const recording = concat(said.map((u) => u.pcm)).subarray(0, maxSamples)
      call.caller.write(call.pos, recording)
      call.pos += recording.length
      const wav = writeWav([recording])
      const q = new URLSearchParams(
        params({ RecordingUrl: `sim://recordings/${callSid}`, RecordingSid: `RE${callSid.slice(2)}`, RecordingDuration: String(Math.round(recording.length / RATE)), bodySHA256: await sha256Hex(wav) })
      )
      const url = `${v.attrs.action!}?${q}`
      const res = await fetch(url, { method: "POST", headers: { "content-type": "audio/wav", "x-twilio-signature": await sign(o.key!, url) }, body: wav })
      call.event("webhook", { url: v.attrs.action!.replace(api, ""), status: res.status, recordedMs: Math.round((recording.length * 1000) / RATE) })
      if (res.status !== 200) throw new Error(`voicemail answered ${res.status}`)
      return res.text()
    }
    case "Connect": {
      const stream = v.children.find((c) => c.name === "Stream")
      if (!stream?.attrs.url) throw new Error("<Connect> without <Stream url>")
      const ended = await runStream(stream.attrs.url, call)
      call.event("stream_ended", { by: ended })
      return v.attrs.action ? webhook(v.attrs.action, params({ CallStatus: "in-progress" })) : null
    }
    case "Hangup":
    case "Reject":
      call.event(v.name.toLowerCase())
      return null
    default:
      call.event("unknown_verb", { verb: v.name })
      return undefined
  }
}

call.event("dial", { to: o.to, from: o.from, utterances: utterances.map((u) => u.label) })
let doc: string | null = await webhook(`${api}/v1/chief-phone/hooks/voice`, params({ CallStatus: "ringing" }))
for (let hops = 0; doc !== null && hops < 10; hops++) doc = await follow(doc)

const length = Math.max(call.caller.length, call.line.length, call.pos)
writeFileSync(join(outDir, "call.wav"), writeWav([call.caller.samples(length), call.line.samples(length)]))
writeFileSync(join(outDir, "timeline.json"), JSON.stringify({ callSid, to: o.to, from: o.from, lengthMs: Math.round((length * 1000) / RATE), latencies: call.latencies, events }, null, 2))
console.log(`wrote ${join(outDir, "call.wav")} and ${join(outDir, "timeline.json")}`)
