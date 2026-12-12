#!/usr/bin/env bun
// Self-fork receipt on staging (cmuxterm-hq RFD 0168 piece 3, the self-fork right, and piece 8, the orphan reaper;
// cmux-platform#3018). Three receipts, each with its request, HTTP status and answer, tokens never printed:
//
//   (a) own:    inside Cloud machine P, P's own install token (the `vm` token the platform edge hands the machine at
//               POST https://platform.cmux.internal/v1/cloud/machine-identity/token, as cmux-host's CloudClient
//               takes it) calls POST {platform}/v1/machines/P/fork: 200, origin.kind "fork", origin.parent P.
//   (b) other:  the same token, same call, on machine Q of the same team and person: 404.
//   (c) orphan: the person deletes P; CloudDO's reaper deletes the fork child C (its parent gone), seen as C's
//               GET answering 404 or deleted within REAP_BUDGET_MS.
//
// The machine's token is fetched and used inside P only (one shell command); this job sees only statuses and
// answers. P, Q and C are deleted at the end whatever happened.
//
//   bun scripts/cmux-next/cloud-self-fork-receipt.ts [--backend staging] [--out FILE]
//
// Credentials: CMUX_DOGFOOD_STACK_EMAIL and CMUX_DOGFOOD_STACK_PASSWORD (the staging agent test account), as
// cloud-fork-placement.ts.

import { writeFileSync } from "node:fs";
import { Api, CHAT_START_SIZE, STACK, clientPlatformOrigin, directExec, http, passwordSignIn, resolveBackend, scrub, sleep, waitMachine } from "./cloud-journey.ts";
import { mintInstallToken } from "./cloud-fork-placement.ts";

const arg = (name: string, fallback?: string) => {
  const i = process.argv.indexOf(name);
  return i >= 0 ? process.argv[i + 1] : fallback;
};

export const EDGE_TOKEN_URL = "https://platform.cmux.internal/v1/cloud/machine-identity/token";
export const REAP_BUDGET_MS = 15 * 60_000;

/**
 * Runs inside the machine (as root: /var/lib/cmux is 0700 root). Takes the machine's own token as cmux-host's
 * CloudClient.token does: the platform edge when it answers (EDGE_TOKEN_URL), else the install key's challenge
 * (/var/lib/cmux/bound.json names user, install and api_origin; /var/lib/cmux/install/key.json holds the P-256 key,
 * which signs the server's prefix + nonce, raw r||s, base64url). Prints the token answer's non-secret fields and its
 * JWT claims (payload only), then one POST per target. The token and key never leave the machine.
 */
export const IN_VM_PY = String.raw`
import base64, json, os, subprocess, sys, tempfile, urllib.request, urllib.error
platform, targets = sys.argv[1], json.loads(sys.argv[2])
def say(k, v): print(k + "=" + (v if isinstance(v, str) else json.dumps(v, separators=(",", ":"))), flush=True)
def post(url, body, bearer=None, timeout=60):
    req = urllib.request.Request(url, data=json.dumps(body).encode(), method="POST", headers={"content-type": "application/json", "user-agent": "cmux-self-fork-receipt/1", **({"authorization": "Bearer " + bearer} if bearer else {})})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r: return r.status, r.read().decode()
    except urllib.error.HTTPError as e: return e.code, e.read().decode()
    except Exception as e: return 0, repr(e)[:300]
def b64u(b): return base64.urlsafe_b64encode(b).decode().rstrip("=")
def unb64u(t): return base64.urlsafe_b64decode(t + "=" * (-len(t) % 4))
def redact(text):
    try: d = json.loads(text)
    except Exception: return text[:300]
    if isinstance(d, dict) and "access_token" in d: d["access_token"] = "[redacted]"
    return d
tok, via = None, None
st, body = post("${EDGE_TOKEN_URL}", {}, timeout=20)
say("edge_status", str(st)); say("edge_body", redact(body) if st else body)
if st == 200: tok, via = json.loads(body).get("access_token"), "edge"
if not tok:
    bound = json.load(open("/var/lib/cmux/bound.json"))
    say("bound", {k: bound.get(k) for k in ("machine", "team", "install", "user", "grant", "env", "api_origin")})
    key = json.load(open("/var/lib/cmux/install/key.json"))
    api, ids = bound["api_origin"].rstrip("/"), {"user": bound["user"], "install": bound["install"]}
    st, ch = post(api + "/v1/auth/challenge", ids)
    say("challenge_status", str(st))
    ch = json.loads(ch)
    d = tempfile.mkdtemp()
    open(d + "/k.der", "wb").write(unb64u(key["pkcs8"]))
    subprocess.run(["openssl", "pkey", "-inform", "DER", "-in", d + "/k.der", "-out", d + "/k.pem"], check=True)
    der = subprocess.run(["openssl", "dgst", "-sha256", "-sign", d + "/k.pem"], input=(ch["message_prefix"] + ch["nonce"]).encode(), capture_output=True, check=True).stdout
    for f in ("k.der", "k.pem"): os.remove(d + "/" + f)
    os.rmdir(d)
    i = 2  # a P-256 signature is under 128 bytes: short-form length
    def intat(i):
        n = der[i + 1]; v = der[i + 2:i + 2 + n]; return v.lstrip(b"\0").rjust(32, b"\0"), i + 2 + n
    r, i = intat(i); s_, _ = intat(i)
    st, body = post(api + "/v1/auth/token", {**ids, "nonce": ch["nonce"], "signature": b64u(r + s_)})
    if st == 200: tok, via = json.loads(body).get("access_token"), "install-key"
say("token_status", str(st)); say("token_via", str(via)); say("token_fields", redact(body))
if not tok: sys.exit(0)
say("token_claims", json.loads(unb64u(tok.split(".")[1])))
for t in targets:
    st, body = post(platform + "/v1/machines/" + t["machine"] + "/fork", {"clientKey": t["clientKey"]}, tok, 180)
    say(t["label"] + "_status", str(st)); say(t["label"] + "_body", body.replace("\n", ""))
`;

export function selfForkCommand(platform: string, targets: { label: string; machine: string; clientKey: string }[]): string {
  const py = Buffer.from(IN_VM_PY).toString("base64");
  const args = JSON.stringify(targets).replace(/'/g, "");
  return [
    `echo "whoami=$(id -un)"`,
    `S=""; [ "$(id -u)" = 0 ] || S="sudo -n"`,
    `echo '${py}' | base64 -d > /tmp/sf-receipt.py`,
    `$S python3 /tmp/sf-receipt.py '${platform}' '${args}' 2>&1 | sed 's/^Traceback/py_error=Traceback/'`,
    `rm -f /tmp/sf-receipt.py`,
  ].join("\n");
}

export function facts(stdout: string): Record<string, string> {
  const out: Record<string, string> = {};
  for (const line of stdout.split("\n")) {
    const i = line.indexOf("=");
    if (i > 0) out[line.slice(0, i).trim()] = line.slice(i + 1).trim();
  }
  return out;
}

const json = (s: string | undefined): any => {
  try {
    return s ? JSON.parse(s) : null;
  } catch {
    return s ?? null;
  }
};

/** A machine the reaper has taken: its GET answers 404, or a row deleting or deleted. */
export const reaped = (status: number, body: any): boolean =>
  status === 404 || status === 410 || body?.status === "deleted" || body?.status === "deleting" || (body?.deleted !== undefined && body?.deleted !== null);

async function main(): Promise<number> {
  const backend = resolveBackend(arg("--backend", "staging")!);
  const secrets: string[] = [];
  const api = new Api(backend.api);
  const email = process.env.CMUX_DOGFOOD_STACK_EMAIL;
  const password = process.env.CMUX_DOGFOOD_STACK_PASSWORD;
  if (!email || !password) throw new Error("set CMUX_DOGFOOD_STACK_EMAIL and CMUX_DOGFOOD_STACK_PASSWORD (the staging agent test account)");
  secrets.push(password);
  const s = await passwordSignIn(STACK[backend.stack], email, password);
  secrets.push(s.access, s.refresh);
  api.bearer = s.access;
  const say = (v: unknown) => console.log(scrub(typeof v === "string" ? v : JSON.stringify(v), secrets));
  const platform = clientPlatformOrigin((await api.raw("GET", "/v1/client-config", undefined, 30_000)).body);
  const health = await http("GET", `${platform}/v1/health`, undefined, {}, 15_000);
  const tag = `sf-${Date.now().toString(36)}`;
  const user = await api.op("user.ensure", {}, `${tag}-ensure`);
  const install = await mintInstallToken(api, backend.api, String(user?.id ?? user?.user?.id ?? ""), tag);
  secrets.push(install.token);
  let bearer = install.token;
  const person = () => ({ authorization: `Bearer ${bearer}` });
  const renew = async () => {
    bearer = await install.renew();
    secrets.push(bearer);
  };

  const out: any = { platform, platform_commit: health.body?.commit ?? null, tag, machines: {}, own: null, other: null, orphan: null, cleanup: [], error: null };
  let P: string | null = null;
  let Q: string | null = null;
  let C: string | null = null;
  try {
    const create = async (which: string) => {
      const created = await api.op("cloud.machine.create", { name: `self-fork receipt ${tag} ${which}`, size: CHAT_START_SIZE }, `${tag}-${which}`);
      return String(created?.machine?.id ?? created?.machine ?? created?.id);
    };
    [P, Q] = await Promise.all([create("parent"), create("other")]);
    out.machines = { parent: P, other: Q };
    say({ created: out.machines });
    await Promise.all([P, Q].map((m) => waitMachine(api, m, (r) => r?.status === "running" && Boolean(r?.host), 300_000)));
    const exec = directExec(api, P, { secrets });
    for (let t0 = Date.now(); ; ) {
      const r = await exec("echo up", 30_000).catch((e) => ({ code: -1, stdout: "", stderr: String(e) }));
      if (r.stdout.includes("up")) break;
      if (Date.now() - t0 > 120_000) throw new Error(`no exec on the parent: ${r.stderr.slice(0, 200)}`);
      await sleep(1000);
    }
    const targets = [
      { label: "own", machine: P, clientKey: `${tag}-own` },
      { label: "other", machine: Q, clientKey: `${tag}-other` },
    ];
    // A machine the platform has not learned yet answers 404 to its own fork too (cloud-fork-placement.ts): ask again
    // (same clientKey, idempotent) for up to 60 s while the own call answers 404.
    let f: Record<string, string> = {};
    for (let t0 = Date.now(); ; ) {
      const r = await exec(selfForkCommand(platform, targets), 300_000);
      f = facts(scrub(r.stdout, secrets));
      say({ exec_code: r.code, whoami: f.whoami ?? null, edge_status: f.edge_status ?? null, edge_body: f.edge_body ?? null, bound: json(f.bound), challenge_status: f.challenge_status ?? null, token_status: f.token_status ?? null, token_via: f.token_via ?? null, py_error: f.py_error ?? null, tail: scrub(r.stdout, secrets).slice(-600), stderr: scrub(String(r.stderr ?? ""), secrets).slice(0, 300) });
      if (f.own_status !== "404" || Date.now() - t0 > 60_000) break;
      await sleep(5000);
    }
    out.token = {
      request: f.token_via === "edge" ? `POST ${EDGE_TOKEN_URL} {} inside ${P}` : `inside ${P}: POST {api}/v1/auth/challenge then /v1/auth/token signed with ${P}'s install key (/var/lib/cmux/install/key.json), as cmux-host does with no edge`,
      edge: { status: Number(f.edge_status), answer: json(f.edge_body) },
      bound: json(f.bound),
      via: f.token_via ?? null,
      status: Number(f.token_status),
      answer: json(f.token_fields),
      claims: json(f.token_claims),
    };
    say({ token: out.token });
    const ownBody = json(f.own_body);
    if (ownBody?.id) C = String(ownBody.id);
    out.own = {
      request: `POST ${platform}/v1/machines/${P}/fork {"clientKey":"${tag}-own"} with ${P}'s own token`,
      status: Number(f.own_status),
      answer: ownBody,
      pass: f.own_status === "200" && ownBody?.origin?.kind === "fork" && ownBody?.origin?.parent === P,
    };
    out.other = {
      request: `POST ${platform}/v1/machines/${Q}/fork {"clientKey":"${tag}-other"} with ${P}'s own token`,
      status: Number(f.other_status),
      answer: json(f.other_body),
      pass: f.other_status === "404",
    };
    say({ own: out.own, other: out.other });
    if (!C) throw new Error("no fork child to orphan");
    out.machines.child = C;
    const childRead = async () => http("GET", `${platform}/v1/machines/${encodeURIComponent(C!)}`, undefined, person(), 15_000);
    const before = await childRead();
    await renew();
    // (c) The person deletes the parent; the child's parent is then deleting, then gone, and the reaper takes it.
    const del0 = Date.now();
    const pd = await http("DELETE", `${platform}/v1/machines/${encodeURIComponent(P)}`, undefined, person(), 60_000, true);
    out.orphan = {
      child_before: { status: before.status, machine_status: before.body?.status ?? null, origin: before.body?.origin ?? null, expires_at: before.body?.expires_at ?? before.body?.expiresAt ?? null },
      parent_delete: { request: `DELETE ${platform}/v1/machines/${P} (person token)`, status: pd.status, answer: pd.body },
      polls: [] as unknown[],
      reaped_after_ms: null as number | null,
      pass: false,
    };
    if (pd.status < 300) P = null;
    let last = "";
    let renewed = Date.now();
    for (;;) {
      // The person's token lasts minutes only (cloud-fork-placement.ts mintInstallToken): renew it every 5.
      if (Date.now() - renewed > 5 * 60_000) {
        await renew();
        renewed = Date.now();
      }
      const r = await childRead();
      const seen = `${r.status}:${r.body?.status ?? r.body?.code ?? ""}`;
      if (seen !== last) out.orphan.polls.push({ at_ms: Date.now() - del0, request: `GET ${platform}/v1/machines/${C}`, status: r.status, answer: r.status === 200 ? { status: r.body?.status, deleted: r.body?.deleted ?? null } : r.body });
      last = seen;
      if (reaped(r.status, r.body)) {
        out.orphan.reaped_after_ms = Date.now() - del0;
        out.orphan.pass = true;
        if (r.status === 404) C = null;
        break;
      }
      if (Date.now() - del0 > REAP_BUDGET_MS) break;
      await sleep(10_000);
    }
    say({ orphan: out.orphan });
  } catch (e) {
    out.error = scrub(String((e as Error).message), secrets).slice(0, 500);
  } finally {
    await renew().catch(() => undefined);
    for (const [which, id] of [["child", C], ["other", Q], ["parent", P]] as const) {
      if (!id) continue;
      try {
        await api.deleteMachine(id, `${tag}-delete-${which}`);
        out.cleanup.push(`${which} ${id} deleted`);
      } catch (e) {
        const d = await http("DELETE", `${platform}/v1/machines/${encodeURIComponent(id)}`, undefined, person(), 60_000, true).catch(() => null);
        out.cleanup.push(d && (d.status < 300 || d.status === 404) ? `${which} ${id} deleted on the platform` : `${which} ${id} NOT deleted: ${String((e as Error).message).slice(0, 120)}`);
      }
    }
  }
  out.pass = Boolean(out.own?.pass && out.other?.pass && out.orphan?.pass);
  const line = scrub(JSON.stringify(out), secrets);
  console.log(line);
  const file = arg("--out");
  if (file) writeFileSync(file, line);
  return out.pass ? 0 : 1;
}

if (import.meta.main) process.exit(await main());
