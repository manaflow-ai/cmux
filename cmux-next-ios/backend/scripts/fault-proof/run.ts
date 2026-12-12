#!/usr/bin/env bun
/**
 * Fault-injection proof for the mobile Worker's membership check and offline grace, on workerd (`wrangler dev`,
 * the local top-level config: memory store, no cloud resource, nothing deployed).
 *
 *   bun scripts/fault-proof/run.ts [--worker DIR] [--label NAME] [--out FILE] [--stale-ok MS] [--grace MS]
 *
 * It starts a stand-in for Stack's `GET /teams` that is slow or fails on cue (`STACK_TEST_API`), starts the Worker
 * of DIR (default: this checkout) with ENVIRONMENT=test and a throwaway signing key, and runs:
 *   cancelled   request A to /v1/me/macs is cancelled by its client while Stack is slow; request B follows.
 *   flaky       Stack answers 503 once, then 200.
 *   outage      Stack is down for a user it answered for 61 s ago (the old answer is past its minute).
 *   unknown     Stack is down for a user it never answered for.
 *   refused     Stack answers 401 for a user it answered for before.
 *   blip        a Mac's signaling socket is killed and reconnects 1.0 s, 2.6 s and 5 s later: offline frames a
 *               phone on the same hub hears.
 *   gone        the Mac's socket is killed and stays away: when the phone hears offline.
 * Prints one JSON object (and writes it to --out). Tokens are signed with a key made for the run and never printed.
 */
import { spawn } from "node:child_process"
import { createServer } from "node:http"
import { connect as connectTcp } from "node:net"
import { mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { dirname, join, resolve } from "node:path"
import { fileURLToPath } from "node:url"
import { exportJWK, generateKeyPair, SignJWT } from "jose"

const arg = (name: string, fallback: string) => {
  const i = process.argv.indexOf(`--${name}`)
  return i > 0 ? process.argv[i + 1]! : fallback
}
const here = dirname(fileURLToPath(import.meta.url))
const workerDir = resolve(arg("worker", join(here, "../..")))
const label = arg("label", "after")
const staleOk = arg("stale-ok", "")
const grace = arg("grace", "")
const stackPort = Number(arg("stack-port", "18790"))
const port = Number(arg("port", "18791"))
const PROJECT = "454ecd03-1db2-4050-845e-4ce5b0cd9895"
const sleep = (ms: number) => new Promise<void>((r) => setTimeout(r, ms))

// ---- the stand-in for Stack ------------------------------------------------------------------------------------
type Mode = { kind: "ok" } | { kind: "slow"; ms: number } | { kind: "status"; status: number; times?: number } | { kind: "hang" }
let mode: Mode = { kind: "ok" }
let stackCalls = 0
const teamsOf = new Map<string, Array<string>>()
const stack = createServer((req, res) => {
  void (async () => {
    stackCalls++
    const m = mode
    if (m.kind === "hang") return
    if (m.kind === "slow") await sleep(m.ms)
    if (m.kind === "status") {
      if (m.times !== undefined) {
        if (m.times <= 0) mode = { kind: "ok" }
        else m.times--
      }
      res.writeHead(m.status, { "content-type": "text/plain" }).end("stand-in failure")
      return
    }
    // The client API path: the caller's own token names the user (its `sub`); no signature check in a stand-in.
    const tok = String(req.headers["x-stack-access-token"] ?? "")
    const sub = JSON.parse(Buffer.from(tok.split(".")[1] ?? "", "base64url").toString() || "{}").sub as string | undefined
    res.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify({ items: (teamsOf.get(sub ?? "") ?? []).map((id) => ({ id })) }))
  })()
})
await new Promise<void>((r) => stack.listen(stackPort, "127.0.0.1", r))

// ---- the Worker ------------------------------------------------------------------------------------------------
const key = await generateKeyPair("ES256", { extractable: true })
const jwk = { ...(await exportJWK(key.publicKey)), kid: "stack-test", alg: "ES256" }
const dir = mkdtempSync(join(tmpdir(), "fault-proof-"))
const vars = join(dir, "vars.env")
writeFileSync(
  vars,
  [
    `ENVIRONMENT=test`,
    `STACK_TEST_API=http://127.0.0.1:${stackPort}`,
    `STACK_TEST_JWKS='${JSON.stringify({ keys: [jwk] })}'`,
    `TEAM_HUB_RETIRE_RETRY_MS=0`,
    ...(staleOk ? [`MEMBERSHIP_STALE_OK_MS=${staleOk}`] : []),
    ...(grace ? [`OFFLINE_GRACE_MS=${grace}`] : [])
  ].join("\n") + "\n",
  { mode: 0o600 }
)
// workerd refuses a main module whose named exports include plain values (scripts/pair-matrix-entry.ts): start from
// the handler and the Durable Object classes only.
const entry = join(workerDir, ".fault-proof-entry.ts")
writeFileSync(entry, `export { default, CloudAttentionPush, ChunkCache, ConnectivityAlertDesk, HubRelay, LinkRelay, TeamHub, TelemetryDedupe } from "./src/index.ts"\n`)
const wrangler = spawn(join(workerDir, "node_modules/.bin/wrangler"), ["dev", entry, "--port", String(port), "--inspector-port", String(port + 5), "--ip", "127.0.0.1", "--env-file", vars, "--persist-to", join(dir, "state"), "--show-interactive-dev-session=false", "--log-level", "log"], {
  cwd: workerDir,
  env: { ...process.env, WRANGLER_SEND_METRICS: "false", CI: "1" },
  stdio: ["ignore", "pipe", "pipe"]
})
let workerLog = ""
wrangler.stdout.on("data", (d) => (workerLog += d))
wrangler.stderr.on("data", (d) => (workerLog += d))
const base = `http://127.0.0.1:${port}`
const stop = () => {
  wrangler.kill("SIGTERM")
  rmSync(entry, { force: true })
  stack.close()
  stack.closeAllConnections()
}
process.on("exit", stop)
for (let i = 0; ; i++) {
  if (i > 240) throw new Error(`the Worker did not start:\n${workerLog.slice(-2000)}`)
  const up = await fetch(`${base}/v1/health`).then((r) => r.status > 0, () => false)
  if (up) break
  await sleep(250)
}

const token = (sub: string) =>
  new SignJWT({})
    .setProtectedHeader({ alg: "ES256", kid: "stack-test" })
    .setIssuer(`https://api.stack-auth.com/api/v1/projects/${PROJECT}`)
    .setAudience(PROJECT)
    .setSubject(sub)
    .setIssuedAt()
    .setExpirationTime("30m")
    .sign(key.privateKey)
const call = async (method: string, path: string, tok: string, body?: unknown, signal?: AbortSignal) => {
  const started = performance.now()
  const r = await fetch(`${base}${path}`, { method, headers: { authorization: `Bearer ${tok}`, "content-type": "application/json" }, ...(body === undefined ? {} : { body: JSON.stringify(body) }), signal })
  const json = (await r.json().catch(() => null)) as any
  return { status: r.status, code: json?.error?.code ?? json?.code ?? null, ms: Math.round(performance.now() - started), json }
}
/** A user in one Stack team with one Mac registered there (so /v1/me/macs has a team to check). */
const user = async (name: string) => {
  const sub = crypto.randomUUID()
  const team = crypto.randomUUID()
  teamsOf.set(sub, [team])
  const tok = await token(sub)
  const mac = crypto.randomUUID()
  const phone = crypto.randomUUID()
  mode = { kind: "ok" }
  for (const [deviceId, kind] of [[mac, "mac"], [phone, "phone"]] as const) {
    const r = await call("POST", "/v1/devices", tok, { deviceId, kind, name: `${name}-${kind}`, teamId: team })
    if (r.status !== 200) {
      await sleep(1000)
      throw new Error(`register ${kind}: ${r.status} ${JSON.stringify(r.json)}\n${workerLog.split("\n").filter((l) => l.includes("unhandled")).join("\n").slice(0, 1200)}`)
    }
  }
  return { sub, team, tok, mac, phone }
}
const logSince = (from: number) => workerLog.slice(from).split("\n").filter((l) => l.includes("membership check failed") || l.includes("stack teams answered")).map((l) => l.replace(/\u001b\[[0-9;]*m/g, "").trim().slice(0, 300))

const results: Record<string, unknown> = { label, workerDir, staleOkMs: staleOk || "unset", graceMs: grace || "default" }

console.error('step cancelled')
// ---- cancelled: the production failure of 2026-12-10 -------------------------------------------------------------
{
  const u = await user("cancelled")
  const at = workerLog.length
  mode = { kind: "slow", ms: 1500 }
  // A raw connection that the client tears down mid-request (a phone cancelling its discovery look), so the
  // Worker's request really ends while its Stack lookup is still out.
  const raw = connectTcp(port, "127.0.0.1")
  await new Promise<void>((r) => raw.once("connect", () => r()))
  raw.write(`GET /v1/me/macs HTTP/1.1\r\nHost: 127.0.0.1:${port}\r\nAuthorization: Bearer ${u.tok}\r\nConnection: close\r\n\r\n`)
  await sleep(300)
  raw.destroy()
  const first = "cancelled by the client 300 ms in (Stack answers after 1500 ms)"
  mode = { kind: "ok" }
  const looks = []
  for (const wait of [200, 500, 1500, 3000]) {
    await sleep(wait)
    const r = await call("GET", "/v1/me/macs", u.tok)
    looks.push({ afterMs: wait, status: r.status, code: r.code, ms: r.ms, macs: r.json?.macs?.length ?? null })
  }
  results.cancelled = { first, looks, log: logSince(at) }
}

console.error('step flaky')
// ---- flaky: one 503, then fine -----------------------------------------------------------------------------------
{
  const u = await user("flaky")
  const at = workerLog.length
  mode = { kind: "status", status: 503, times: 0 }
  stackCalls = 0
  const r = await call("GET", "/v1/me/macs", u.tok)
  results.flaky = { status: r.status, code: r.code, ms: r.ms, stackCalls, log: logSince(at) }
  mode = { kind: "ok" }
}

console.error('step outage')
// ---- outage: Stack down for a user it answered for 61 s ago ------------------------------------------------------
{
  const u = await user("outage")
  const warm = await call("GET", "/v1/me/macs", u.tok)
  const within = await (async () => {
    mode = { kind: "status", status: 503 }
    const r = await call("GET", "/v1/me/macs", u.tok)
    return { status: r.status, code: r.code, note: "5 s after Stack's answer (inside the minute it is cached)" }
  })()
  await sleep(61_000)
  const at = workerLog.length
  stackCalls = 0
  const r = await call("GET", "/v1/me/macs", u.tok)
  const signal = await call("GET", `/v1/teams/${u.team}/macs`, u.tok)
  results.outage = { warm: warm.status, within, after61s: { status: r.status, code: r.code, ms: r.ms, stackCalls, macs: r.json?.macs?.length ?? null }, teamMacsAfter61s: { status: signal.status, code: signal.code }, log: logSince(at) }

  // refused: Stack answers 401 for the same user (it did answer: an old yes must not stand in).
  mode = { kind: "status", status: 401 }
  const at2 = workerLog.length
  const refused = await call("GET", "/v1/me/macs", u.tok)
  results.refused = { status: refused.status, code: refused.code, log: logSince(at2) }
  mode = { kind: "ok" }
}

console.error('step unknown')
// ---- unknown: Stack down for a user it never answered for --------------------------------------------------------
{
  const sub = crypto.randomUUID()
  const tok = await token(sub)
  mode = { kind: "status", status: 503 }
  const team = crypto.randomUUID()
  const r = await call("GET", `/v1/teams/${team}/macs`, tok)
  const reg = await call("POST", "/v1/devices", tok, { deviceId: crypto.randomUUID(), kind: "phone", name: "stranger", teamId: team })
  results.unknown = { teamMacs: { status: r.status, code: r.code }, register: { status: reg.status, code: reg.code } }
  mode = { kind: "ok" }
}

console.error('step blip')
// ---- blip and gone: the Mac's signaling socket is killed ---------------------------------------------------------
type Sock = { ws: WebSocket; frames: Array<{ at: number; f: any }>; open: Promise<void> }
const connect = (tok: string, team: string, deviceId: string): Sock => {
  const ws = new WebSocket(`ws://127.0.0.1:${port}/v1/teams/${team}/signal?deviceId=${deviceId}`, { headers: { authorization: `Bearer ${tok}` } } as any)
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
  const u = await user("blip")
  const phone = connect(u.tok, u.team, u.phone)
  await phone.open
  const blips = []
  for (const awayMs of [1000, 2600, 5000]) {
    let mac = connect(u.tok, u.team, u.mac)
    await mac.open
    await sleep(500)
    const from = phone.frames.length
    const killedAt = performance.now()
    kill(mac)
    await sleep(awayMs)
    mac = connect(u.tok, u.team, u.mac)
    await mac.open
    // Long enough for a held word to be said had the Mac not come back.
    await sleep(9500)
    const heard = phone.frames.slice(from).filter((x) => x.f.type === "presence" && x.f.mac.deviceId === u.mac)
    blips.push({ awayMs, offlineFramesHeardByPhone: heard.filter((x) => x.f.mac.online === false).length, frames: heard.map((x) => ({ online: x.f.mac.online, atMs: Math.round(x.at - killedAt) })) })
    kill(mac)
    await sleep(10_000)
  }
  results.blip = blips

  const mac = connect(u.tok, u.team, u.mac)
  await mac.open
  await sleep(500)
  const from = phone.frames.length
  const killedAt = performance.now()
  kill(mac)
  const listedAt2s = await sleep(2000).then(() => call("GET", "/v1/me/macs", u.tok)).then((r) => r.json?.macs?.find((m: any) => m.deviceId === u.mac)?.online ?? null)
  await sleep(13_000)
  const off = phone.frames.slice(from).find((x) => x.f.type === "presence" && x.f.mac.deviceId === u.mac && x.f.mac.online === false)
  const listedAfter = await call("GET", "/v1/me/macs", u.tok).then((r) => r.json?.macs?.find((m: any) => m.deviceId === u.mac)?.online ?? null)
  results.gone = { offlineHeardAfterMs: off ? Math.round(off.at - killedAt) : null, listedOnline2sAfterKill: listedAt2s, listedOnline15sAfterKill: listedAfter }
}

const out = JSON.stringify(results, null, 2)
console.log(out)
const outFile = arg("out", "")
if (outFile) writeFileSync(outFile, out + "\n")
stop()
process.exit(0)
