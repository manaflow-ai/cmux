#!/usr/bin/env bun
/**
 * Local sign-in for the carrier simulator against `wrangler dev`, with no Stack account: makes a throwaway ES256
 * key in --dir, prints the JWKS for the local Worker (ENVIRONMENT=test reads STACK_TEST_JWKS) and writes a token
 * for --sub (0600). Never for a deployed Worker: only ENVIRONMENT=test takes a local key.
 *
 *   bun scripts/chief-phone-sim/local-auth.ts --dir /tmp/chief-sim --sub sim-user
 *   -> /tmp/chief-sim/jwks.json, /tmp/chief-sim/token
 */

import { exportJWK, generateKeyPair, importJWK, SignJWT, type JWK } from "jose"
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { parseArgs } from "node:util"

const { values: o } = parseArgs({ options: { dir: { type: "string" }, sub: { type: "string", default: "sim-user" }, project: { type: "string", default: "454ecd03-1db2-4050-845e-4ce5b0cd9895" } } })
if (!o.dir) throw new Error("--dir is required")
mkdirSync(o.dir, { recursive: true, mode: 0o700 })
const keyFile = join(o.dir, "key.json")
if (!existsSync(keyFile)) {
  const k = await generateKeyPair("ES256", { extractable: true })
  const pub = { ...(await exportJWK(k.publicKey)), kid: "stack-test", alg: "ES256" }
  const priv = { ...(await exportJWK(k.privateKey)), kid: "stack-test" }
  writeFileSync(keyFile, JSON.stringify(priv), { mode: 0o600 })
  writeFileSync(join(o.dir, "jwks.json"), JSON.stringify({ keys: [pub] }))
}
const priv = JSON.parse(readFileSync(keyFile, "utf8")) as JWK
const token = await new SignJWT({})
  .setProtectedHeader({ alg: "ES256", kid: "stack-test" })
  .setIssuer(`https://api.stack-auth.com/api/v1/projects/${o.project}`)
  .setAudience(o.project!)
  .setSubject(o.sub!)
  .setIssuedAt()
  .setExpirationTime("12h")
  .sign(await importJWK(priv, "ES256"))
writeFileSync(join(o.dir, "token"), token, { mode: 0o600 })
console.log(`jwks: ${join(o.dir, "jwks.json")}\ntoken (sub ${o.sub}, personal space personal-${o.sub}): ${join(o.dir, "token")}`)
