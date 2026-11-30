#!/usr/bin/env bun
/**
 * RFD 0223 rows 5 and 8: the direct share of the acpmux hub carrier's punch, a Mac joined to staging dialing one
 * staging AutoCloud machine, with ACPMUX_PUNCH_POP_STUN=1 (the PoPs only from the register answer's `stun`, staging's
 * CLOUD_POP_STUN, cmux-platform#2809).
 *
 *   bun scripts/measure/punch-pair-staging.ts --acpmux PATH/acpmux --dials 20 --out DIR
 *   bun scripts/measure/punch-pair-staging.ts --cleanup DIR
 *
 * Steps: sign in to staging (the agent test Stack pair, CMUX_DOGFOOD_STACK_EMAIL/_PASSWORD), create a machine and
 * wait for it to run; mint a join token at the staging platform (POST /v1/machines/join-tokens, the person's access
 * token) and `acpmux machine join --hub` in a scratch HOME (token on stdin); then per dial a fresh `acpmux daemon run`
 * (a fresh process has no punch hold, PUNCH_HOLD in hub_carrier_punch.rs) that dials the machine once, and its log is
 * read for the outcome. Writes punch-pair.json (counts, first-byte ms per path, the PoP's reflexive addresses) and
 * punch-lines.txt (scrubbed hub carrier lines). The machine is deleted at the end and by --cleanup.
 */
import { spawn, spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { Api, CHAT_START_SIZE, STACK, http, passwordSignIn, resolveBackend, scrub, sleep, waitRunning } from "../cmux-next/cloud-journey.ts";

export const PLATFORM_STAGING = "https://cmux-platform-staging.debussy.workers.dev";

export type Outcome = "direct" | "relay" | "none";
export type Dial = { n: number; outcome: Outcome; first_byte_ms: number | null; reflexive: string[]; why: string };

/** One dial's outcome from its daemon log's hub carrier lines. */
export function classify(lines: string[]): { outcome: Outcome; reflexive: string[]; why: string } {
  const reflexive = [...new Set(lines.flatMap((l) => [...l.matchAll(/hub carrier punch: public address (\S+)/g)].map((m) => m[1])))];
  const connected = lines.find((l) => /hub carrier punch: \S+ connected|hub carrier punched from|reached this listener/.test(l));
  if (connected) return { outcome: "direct", reflexive, why: connected.slice(0, 200) };
  const relay = lines.find((l) => /hub carrier punch: none|; the relay/.test(l));
  if (relay) return { outcome: "relay", reflexive, why: relay.slice(0, 200) };
  return { outcome: "none", reflexive, why: "no hub carrier outcome line" };
}

export function summarize(dials: Dial[]) {
  const p50 = (xs: number[]) => (xs.length ? [...xs].sort((a, b) => a - b)[Math.floor((xs.length - 1) / 2)] : null);
  const ms = (o: Outcome) => dials.filter((d) => d.outcome === o && d.first_byte_ms !== null).map((d) => d.first_byte_ms as number);
  const direct = dials.filter((d) => d.outcome === "direct").length;
  const relay = dials.filter((d) => d.outcome === "relay").length;
  return { n: dials.length, direct, relay, none: dials.length - direct - relay, direct_share: dials.length ? direct / dials.length : null, p50_first_byte_ms: { direct: p50(ms("direct")), relay: p50(ms("relay")) }, reflexive: [...new Set(dials.flatMap((d) => d.reflexive))] };
}

type Owned = { machine?: string; install?: string };

/** A refusal's body, scrubbed and cut to 300 characters, so the next failure says why. */
export function why(body: unknown, secrets: string[]): string {
  const text = typeof body === "string" ? body : JSON.stringify(body ?? null);
  return scrub(text, secrets).slice(0, 300);
}

/** A cmux access token for a throwaway install of the signed-in user (revoked in cleanup via `owned.install`). */
async function installAccess(api: Api, origin: string, tag: string, owned: Owned): Promise<string> {
  const user = String((await api.op("user.ensure", {}, `${tag}-user`))?.id ?? "");
  if (!user) throw new Error("user.ensure: no id");
  const keys = (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, false, ["sign", "verify"])) as CryptoKeyPair;
  const jwk = (await crypto.subtle.exportKey("jwk", keys.publicKey)) as JsonWebKey;
  const reg = await api.op("install.register", { public_jwk: { kty: "EC", crv: "P-256", x: jwk.x, y: jwk.y }, kind: "cli", name: `punch pair ${tag}`, device_name: "punch-pair runner", platform: "darwin" }, `${tag}-install`);
  owned.install = String(reg?.id ?? "");
  if (!owned.install) throw new Error("install.register: no id");
  const ch = await http("POST", `${origin}/v1/auth/challenge`, { user, install: owned.install }, {}, 30_000);
  if (ch.status !== 200 || typeof ch.body?.nonce !== "string") throw new Error(`auth challenge: HTTP ${ch.status}: ${why(ch.body, [])}`);
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, keys.privateKey, new TextEncoder().encode(`${ch.body.message_prefix}${ch.body.nonce}`));
  const tok = await http("POST", `${origin}/v1/auth/token`, { user, install: owned.install, nonce: ch.body.nonce, signature: Buffer.from(sig).toString("base64url") }, {}, 30_000);
  const access = typeof tok.body?.access_token === "string" ? tok.body.access_token : "";
  if (tok.status !== 200 || !access) throw new Error(`auth token: HTTP ${tok.status}: ${why(tok.body, access ? [access] : [])}`);
  return access;
}

const arg = (k: string) => { const i = process.argv.indexOf(k); return i > 0 ? process.argv[i + 1] : undefined; };

async function main(): Promise<number> {
  const email = process.env.CMUX_DOGFOOD_STACK_EMAIL ?? "";
  const password = process.env.CMUX_DOGFOOD_STACK_PASSWORD ?? "";
  if (!email || !password) { console.error("CMUX_DOGFOOD_STACK_EMAIL/_PASSWORD unset"); return 2; }
  const backend = resolveBackend("staging");
  const api = new Api(backend.api);
  const session = await passwordSignIn(STACK[backend.stack], email, password);
  api.bearer = session.access;
  const cleanup = arg("--cleanup");
  if (cleanup) {
    const owned = JSON.parse(readFileSync(path.join(cleanup, "owned.json"), "utf8"));
    if (owned.machine) await api.deleteMachine(owned.machine, `pp-cleanup-${owned.machine}`).catch((e: unknown) => console.log(`cleanup: ${e}`));
    if (owned.install) await api.op("install.revoke", { install: owned.install }, `pp-revoke-${owned.install}`).catch((e: unknown) => console.log(`cleanup: ${e}`));
    return 0;
  }
  const acpmux = arg("--acpmux") ?? "acpmux";
  const dials = Math.max(1, Math.min(60, Number(arg("--dials") ?? 20)));
  const out = arg("--out") ?? mkdtempSync(path.join(os.tmpdir(), "punch-pair-"));
  mkdirSync(out, { recursive: true });
  const tag = `pp-${Date.now().toString(36)}`;
  const secrets = [session.access];
  const owned: Owned = {};
  try {
    const v = await api.op("cloud.machine.create", { name: `punch pair ${tag}`, size: CHAT_START_SIZE }, `${tag}-create`);
    owned.machine = String(v.machine.id);
    writeFileSync(path.join(out, "owned.json"), JSON.stringify(owned));
    await waitRunning(api, owned.machine, 300_000);
    console.log(`machine ${owned.machine} running`);

    // The platform checks cmux-API-signed access tokens (backend.yml keeps cmux-platform-staging's JWT_PRIVATE_JWK
    // equal to cmux-api-staging's), not the Stack session: a Stack bearer answers 401 (run 46327253997). So, as
    // machine-join-e2e.ts does: a throwaway install, its challenge signed, its access token.
    const access = await installAccess(api, backend.api, tag, owned);
    secrets.push(access);
    writeFileSync(path.join(out, "owned.json"), JSON.stringify(owned));
    const mint = await http("POST", `${PLATFORM_STAGING}/v1/machines/join-tokens`, { label: `punch pair ${tag}`, ttlSeconds: 600 }, { authorization: `Bearer ${access}` }, 30_000);
    const token = String(mint.body?.token ?? "");
    if (mint.status !== 200 || !token) throw new Error(`join-token mint: HTTP ${mint.status}: ${why(mint.body, secrets)}`);
    secrets.push(token);
    const home = mkdtempSync(path.join(os.tmpdir(), "pp-home-"));
    const env = { ...process.env, HOME: home, ACPMUX_PUNCH_POP_STUN: "1", CMUX_PLATFORM_ORIGIN: PLATFORM_STAGING };
    const join = spawnSync(acpmux, ["machine", "join", "--hub", PLATFORM_STAGING, "--name", tag], { env, input: `${token}\n`, encoding: "utf8", timeout: 120_000 });
    if (join.status !== 0) throw new Error(`machine join: ${scrub(join.stderr + join.stdout, secrets).slice(-400)}`);

    const rows: Dial[] = [];
    const allLines: string[] = [];
    for (let n = 1; n <= dials; n++) {
      // A fresh daemon per dial: the punch hold (PUNCH_HOLD) lives in the process.
      const log = path.join(out, `daemon-${n}.log`);
      const d = spawn(acpmux, ["daemon", "run", "--log", "acpmux=debug"], { env, stdio: ["ignore", "pipe", "pipe"] });
      const chunks: string[] = [];
      d.stdout.on("data", (c) => chunks.push(String(c)));
      d.stderr.on("data", (c) => chunks.push(String(c)));
      const t0 = Date.now();
      // DRAFT: the call that dials the machine over the hub carrier (a peer link to owned.machine's daemon). Until
      // the right client call is wired, the daemon's own carrier register + kept circuit is what is read.
      const r = spawnSync(acpmux, ["ls", "--machine", owned.machine], { env, encoding: "utf8", timeout: 60_000 });
      const firstByte = r.status === 0 ? Date.now() - t0 : null;
      await sleep(5_000);
      d.kill("SIGTERM");
      await sleep(1_000);
      const lines = chunks.join("").split("\n").filter((l) => l.includes("hub carrier")).map((l) => scrub(l, secrets));
      writeFileSync(log, lines.join("\n"));
      allLines.push(...lines.map((l) => `[${n}] ${l}`));
      const c = classify(lines);
      rows.push({ n, ...c, first_byte_ms: firstByte });
      console.log(`dial ${n}: ${c.outcome} ${firstByte ?? "-"} ms (${c.why})`);
    }
    const summary = { tag, machine: owned.machine, at: new Date().toISOString(), ...summarize(rows), dials: rows };
    writeFileSync(path.join(out, "punch-pair.json"), JSON.stringify(summary, null, 2));
    writeFileSync(path.join(out, "punch-lines.txt"), allLines.join("\n"));
    console.log(`direct ${summary.direct}/${summary.n}, p50 first byte direct ${summary.p50_first_byte_ms.direct} relay ${summary.p50_first_byte_ms.relay}`);
    return 0;
  } finally {
    if (owned.machine) await api.deleteMachine(owned.machine, `${tag}-delete`).catch((e: unknown) => console.log(`delete: ${e}`));
    if (owned.install) await api.op("install.revoke", { install: owned.install }, `pp-revoke-${owned.install}`).catch((e: unknown) => console.log(`install revoke: ${e}`));
  }
}

if (import.meta.main) process.exit(await main());
