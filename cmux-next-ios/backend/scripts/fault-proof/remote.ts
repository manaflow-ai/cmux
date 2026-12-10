#!/usr/bin/env bun
/**
 * The fault proof against a Worker on Cloudflare (a preview deploy made for the run: ENVIRONMENT=test, memory store,
 * `STACK_TEST_API` = the stand-in in ./standin, `STACK_TEST_JWKS` = the public half of a key made for the run, the
 * shared `development` database as every preview has, and `global_fetch_strictly_public` so it can reach the stand-in).
 *
 *   bun scripts/fault-proof/remote.ts --base https://<preview>.workers.dev --key /path/private.jwk [--label NAME] [--out FILE]
 *
 * cancelled  a phone cancels its /v1/me/macs look while Stack is slow; the looks that follow.
 * outage     Stack goes down for a user it answered for; a look 65 s after its last answer.
 * unknown    Stack is down for a user it never answered for.
 * blip/gone  a Mac's signaling socket is killed and is back 1.0 s, 2.6 s, 5 s later, or never.
 * Never prints a token or the key.
 */
import { readFileSync, writeFileSync } from "node:fs"
import { connect as connectTls } from "node:tls"
import { importJWK, SignJWT, type JWK } from "jose"

const arg = (name: string, fallback: string) => {
  const i = process.argv.indexOf(`--${name}`)
  return i > 0 ? process.argv[i + 1]! : fallback
}
const base = arg("base", "")
if (!base) throw new Error("--base is required")
const host = new URL(base).host
const key = await importJWK(JSON.parse(readFileSync(arg("key", ""), "utf8")) as JWK, "ES256")
const PROJECT = "454ecd03-1db2-4050-845e-4ce5b0cd9895"
const sleep = (ms: number) => new Promise<void>((r) => setTimeout(r, ms))
const token = (sub: string) =>
  new SignJWT({}).setProtectedHeader({ alg: "ES256", kid: "stack-test" }).setIssuer(`https://api.stack-auth.com/api/v1/projects/${PROJECT}`).setAudience(PROJECT).setSubject(sub).setIssuedAt().setExpirationTime("30m").sign(key)
const call = async (method: string, path: string, tok: string, body?: unknown) => {
  const started = performance.now()
  const r = await fetch(`${base}${path}`, { method, headers: { authorization: `Bearer ${tok}`, "content-type": "application/json" }, ...(body === undefined ? {} : { body: JSON.stringify(body) }) })
  const json = (await r.json().catch(() => null)) as any
  return { status: r.status, code: json?.error?.code ?? null, ms: Math.round(performance.now() - started), ray: r.headers.get("cf-ray"), json }
}
const id = () => crypto.randomUUID().slice(0, 8)
/** Every user the run made, so its rows are deleted at the end (`DELETE /v1/me`): previews share one database. */
const made: Array<string> = []
const cleanup = async () => {
  for (const tok of made) await call("DELETE", "/v1/me", tok).catch(() => {})
}
/** Registers a Mac and a phone for `sub` in its one team (the stand-in's answer: the team is the sub). */
const devices = async (sub: string, tok: string) => {
  made.push(tok)
  const mac = crypto.randomUUID()
  const phone = crypto.randomUUID()
  for (const [deviceId, kind] of [[mac, "mac"], [phone, "phone"]] as const) {
    const r = await call("POST", "/v1/devices", tok, { deviceId, kind, name: kind, teamId: sub })
    if (r.status !== 200) throw new Error(`register ${kind}: ${r.status} ${r.code}`)
  }
  return { mac, phone }
}
const results: Record<string, unknown> = { label: arg("label", "run"), base, at: new Date().toISOString() }
/** Written after each part, so a later part's failure loses nothing. */
const save = () => void (arg("out", "") && writeFileSync(arg("out", ""), JSON.stringify(results, null, 2) + "\n"))

const only = arg("only", "")
if (!only || only === "http") {
// ---- cancelled -----------------------------------------------------------------------------------------------------
{
  const rounds = []
  for (let round = 0; round < 3; round++) {
    const sub = `slow1500-${id()}`
    const tok = await token(sub)
    await devices(sub, tok)
    // Let the registrations' own membership answers (cached 60 s in the hub, not in the isolate) settle; the isolate
    // has no answer for this user yet, so the look below asks Stack and waits 1.5 s.
    const raw = connectTls({ host, port: 443, servername: host, ALPNProtocols: ["http/1.1"] })
    await new Promise<void>((res, rej) => {
      raw.once("secureConnect", () => res())
      raw.once("error", rej)
    })
    raw.write(`GET /v1/me/macs HTTP/1.1\r\nHost: ${host}\r\nAuthorization: Bearer ${tok}\r\n\r\n`)
    await sleep(400)
    raw.destroy()
    const looks = []
    for (const wait of [100, 300, 1000, 2000, 5000]) {
      await sleep(wait)
      const r = await call("GET", "/v1/me/macs", tok)
      looks.push({ afterMs: wait, status: r.status, code: r.code, ms: r.ms, macs: r.json?.macs?.length ?? null, ray: r.ray })
    }
    rounds.push({ first: "cancelled by the client 400 ms in (Stack answers after 1500 ms)", looks })
  }
  results.cancelled = rounds
  save()
  console.error("cancelled done")
}

// ---- outage and unknown --------------------------------------------------------------------------------------------
{
  const until = Date.now() + 8_000
  const sub = `okuntil${until}-${id()}`
  const tok = await token(sub)
  await devices(sub, tok)
  const warm = await call("GET", "/v1/me/macs", tok)
  await sleep(Math.max(0, until - Date.now()) + 65_000)
  const after = await call("GET", "/v1/me/macs", tok)
  results.outage = { warm: { status: warm.status, macs: warm.json?.macs?.length ?? null }, look65sAfterStackWentDown: { status: after.status, code: after.code, ms: after.ms, macs: after.json?.macs?.length ?? null, ray: after.ray } }
  const stranger = `fail503-${id()}`
  const stok = await token(stranger)
  const s = await call("GET", `/v1/teams/${stranger}/macs`, stok)
  const reg = await call("POST", "/v1/devices", stok, { deviceId: crypto.randomUUID(), kind: "phone", name: "stranger", teamId: stranger })
  results.unknown = { teamMacs: { status: s.status, code: s.code, ms: s.ms }, register: { status: reg.status, code: reg.code } }
  save()
  console.error("outage done")
}

}
if (only === "http") {
  await cleanup()
  console.log(JSON.stringify(results, null, 2))
  process.exit(0)
}
// ---- blip and gone -------------------------------------------------------------------------------------------------
type Sock = { ws: WebSocket; frames: Array<{ at: number; f: any }>; open: Promise<void> }
const connect = (tok: string, team: string, deviceId: string): Sock => {
  const ws = new WebSocket(`${base.replace(/^http/, "ws")}/v1/teams/${team}/signal?deviceId=${deviceId}`, { headers: { authorization: `Bearer ${tok}` } } as any)
  const frames: Sock["frames"] = []
  ws.addEventListener("message", (e) => {
    if (typeof e.data === "string" && e.data !== "pong") frames.push({ at: performance.now(), f: JSON.parse(e.data) })
  })
  const open = new Promise<void>((res, rej) => {
    ws.addEventListener("open", () => res())
    ws.addEventListener("error", () => rej(new Error("socket error")))
  })
  return { ws, frames, open }
}
const kill = (s: Sock) => ((s.ws as any).terminate ? (s.ws as any).terminate() : s.ws.close())
{
  const sub = `user-${id()}`
  const tok = await token(sub)
  const { mac, phone } = await devices(sub, tok)
  const p = connect(tok, sub, phone)
  await p.open
  const blips = []
  for (const awayMs of [1000, 2600, 5000]) {
    let m = connect(tok, sub, mac)
    await m.open
    await sleep(1000)
    const from = p.frames.length
    const killedAt = performance.now()
    kill(m)
    await sleep(awayMs)
    m = connect(tok, sub, mac)
    await m.open
    await sleep(10_000)
    const heard = p.frames.slice(from).filter((x) => x.f.type === "presence" && x.f.mac.deviceId === mac)
    blips.push({ awayMs, offlineFramesHeardByPhone: heard.filter((x) => x.f.mac.online === false).length, frames: heard.map((x) => ({ online: x.f.mac.online, atMs: Math.round(x.at - killedAt) })) })
    kill(m)
    await sleep(12_000)
  }
  results.blip = blips
  const m = connect(tok, sub, mac)
  await m.open
  await sleep(1000)
  const from = p.frames.length
  const killedAt = performance.now()
  kill(m)
  await sleep(2000)
  const listed2s = (await call("GET", "/v1/me/macs", tok)).json?.macs?.find((x: any) => x.deviceId === mac)?.online ?? null
  await sleep(14_000)
  const off = p.frames.slice(from).find((x) => x.f.type === "presence" && x.f.mac.deviceId === mac && x.f.mac.online === false)
  const listedLater = (await call("GET", "/v1/me/macs", tok)).json?.macs?.find((x: any) => x.deviceId === mac)?.online ?? null
  results.gone = { offlineHeardAfterMs: off ? Math.round(off.at - killedAt) : null, listedOnline2sAfterKill: listed2s, listedOnline16sAfterKill: listedLater }
  kill(p)
}

await cleanup()
const out = JSON.stringify(results, null, 2)
console.log(out)
if (arg("out", "")) writeFileSync(arg("out", ""), out + "\n")
process.exit(0)
