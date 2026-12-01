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
 * The shell run inside the machine: take its own token from the edge, print the token answer's non-secret fields and
 * the JWT's claims (payload only, no signature), then one POST per target machine. Each answer prints as
 * `<label>_status=` and `<label>_body=`; the token itself is never echoed.
 */
export function selfForkCommand(platform: string, targets: { label: string; machine: string; clientKey: string }[]): string {
  const lines = [
    "set +e",
    `echo "edge_resolve=$(getent hosts platform.cmux.internal | head -n1 | tr -s ' ' ' ')"`,
    `ans=$(curl -sS -m 30 -X POST -H 'content-type: application/json' -d '{}' -w '\\n%{http_code}' ${EDGE_TOKEN_URL} 2>/tmp/sf-curl.err)`,
    `echo "token_curl_err=$(tr -d '\\n' < /tmp/sf-curl.err | cut -c1-300)"`,
    `echo "token_status=$(printf '%s' "$ans" | tail -n1)"`,
    `body=$(printf '%s' "$ans" | sed '$d')`,
    `tok=$(printf '%s' "$body" | sed -n 's/.*"access_token" *: *"\\([^"]*\\)".*/\\1/p')`,
    `echo "token_fields=$(printf '%s' "$body" | sed 's/"access_token" *: *"[^"]*"/"access_token":"[redacted]"/')"`,
    `p=$(printf '%s' "$tok" | cut -d. -f2 | tr '_-' '/+'); while [ $(( \${#p} % 4 )) -ne 0 ]; do p="$p="; done`,
    `echo "token_claims=$(printf '%s' "$p" | base64 -d 2>/dev/null | tr -d '\\n')"`,
    `[ -n "$tok" ] || { echo no_token=1; exit 0; }`,
  ];
  for (const t of targets) {
    lines.push(
      `r=$(curl -sS -m 180 -X POST -H "authorization: Bearer $tok" -H 'content-type: application/json' -d '{"clientKey":"${t.clientKey}"}' -w '\\n%{http_code}' ${platform}/v1/machines/${t.machine}/fork)`,
      `echo "${t.label}_status=$(printf '%s' "$r" | tail -n1)"`,
      `echo "${t.label}_body=$(printf '%s' "$r" | sed '$d' | tr -d '\\n')"`,
    );
  }
  return lines.join("\n");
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
      say({ exec_code: r.code, edge_resolve: f.edge_resolve ?? null, token_status: f.token_status ?? null, token_curl_err: f.token_curl_err ?? null, stderr: scrub(String(r.stderr ?? ""), secrets).slice(0, 300) });
      if (f.own_status !== "404" || Date.now() - t0 > 60_000) break;
      await sleep(5000);
    }
    out.token = { request: `POST ${EDGE_TOKEN_URL} {} (inside ${P}, no bearer: the edge names the machine)`, status: Number(f.token_status), curl_error: f.token_curl_err || null, edge_resolve: f.edge_resolve || null, answer: json(f.token_fields), claims: json(f.token_claims) };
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
