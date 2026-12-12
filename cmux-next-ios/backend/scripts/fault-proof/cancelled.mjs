#!/usr/bin/env node
/**
 * The 2026-12-10 failure, as the phone produces it: one HTTP/2 connection, a `GET /v1/me/macs` whose stream the
 * client resets while Stack is still answering, then more looks on the same connection (so the same isolate).
 *
 *   node scripts/fault-proof/cancelled.mjs --base https://<preview>.workers.dev --key /path/private.jwk [--out FILE]
 *
 * Node, not Bun: Bun's node:http2 client did not complete these requests. The preview is the one remote.ts
 * describes; the user is `slow1500-...`, so the stand-in for Stack answers after 1.5 s. Never prints the token.
 */
import { readFileSync, writeFileSync } from "node:fs"
import http2 from "node:http2"
import { importJWK, SignJWT } from "jose"

const arg = (name, fallback) => {
  const i = process.argv.indexOf(`--${name}`)
  return i > 0 ? process.argv[i + 1] : fallback
}
const base = arg("base", "")
const key = await importJWK(JSON.parse(readFileSync(arg("key", ""), "utf8")), "ES256")
const PROJECT = "454ecd03-1db2-4050-845e-4ce5b0cd9895"
const sleep = (ms) => new Promise((r) => setTimeout(r, ms))
const rounds = []
for (let round = 0; round < 3; round++) {
  const sub = `slow1500-${crypto.randomUUID().slice(0, 8)}`
  const tok = await new SignJWT({}).setProtectedHeader({ alg: "ES256", kid: "stack-test" }).setIssuer(`https://api.stack-auth.com/api/v1/projects/${PROJECT}`).setAudience(PROJECT).setSubject(sub).setIssuedAt().setExpirationTime("30m").sign(key)
  const headers = { authorization: `Bearer ${tok}`, "content-type": "application/json" }
  const reg = await fetch(`${base}/v1/devices`, { method: "POST", headers, body: JSON.stringify({ deviceId: crypto.randomUUID(), kind: "mac", name: "mac", teamId: sub }) })
  if (reg.status !== 200) throw new Error(`register: ${reg.status}`)
  const session = http2.connect(base)
  session.on("error", () => {})
  const look = (cancelAfterMs) =>
    new Promise((resolve) => {
      const started = performance.now()
      const req = session.request({ ":method": "GET", ":path": "/v1/me/macs", authorization: `Bearer ${tok}` })
      let status = 0
      let ray = null
      let body = ""
      req.on("response", (h) => {
        status = Number(h[":status"])
        ray = h["cf-ray"] ?? null
      })
      req.on("data", (d) => (body += d))
      const done = () => {
        let code = null
        try {
          code = JSON.parse(body).error?.code ?? null
        } catch {}
        resolve({ status, code, ms: Math.round(performance.now() - started), ray })
      }
      req.on("end", done)
      req.on("close", done)
      req.on("error", () => {})
      req.end()
      if (cancelAfterMs) setTimeout(() => req.close(http2.constants.NGHTTP2_CANCEL), cancelAfterMs)
    })
  await look(300)
  const looks = []
  let at = 0
  for (const wait of [100, 200, 500, 1000, 3000, 10_000, 20_000, 30_000]) {
    await sleep(wait)
    at += wait
    const r = await look()
    looks.push({ atMs: at, ...r })
    at += r.ms
  }
  session.close()
  await fetch(`${base}/v1/me`, { method: "DELETE", headers }).catch(() => {})
  rounds.push({ first: "stream reset by the client 300 ms in (Stack answers after 1500 ms)", looks })
}
const out = JSON.stringify({ label: arg("label", "run"), base, at: new Date().toISOString(), cancelled: rounds }, null, 2)
console.log(out)
if (arg("out", "")) writeFileSync(arg("out", ""), out + "\n")
