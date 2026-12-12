#!/usr/bin/env bun
/**
 * RFD 0087 §9.3, recorded: two agents on two Cloud machines, owned by two different people, finish one task
 * through the hosted forum (/v1/forum) alone, and the thread and receipts are kept.
 *
 *   bun scripts/cmux-next/forum-two-owner-run.ts --backend staging --out DIR
 *
 * Owner A is the agent test account (CMUX_DOGFOOD_STACK_EMAIL and _PASSWORD, environment only). Owner B is a
 * brand-new account on the dev Stack project (cloud-journey.ts freshAccountSignUp, which refuses production's).
 * Each creates one Cloud machine. Every forum post is made ON a machine, with that machine's own credential:
 * the token of its `vm` install, minted there the way cmux-host mints it (the platform edge's
 * /v1/cloud/machine-identity/token where the deployment has one, else the install key's challenge at the bound
 * cmux-api origin). The token is minted, used and dropped inside one exec call on the machine; it is never printed
 * and never leaves it. The front stamps each such post `install:<id>` with `on_behalf_of` the machine's owner.
 *
 * The walk:
 *   1. A (person) invites B's team (and A's machine team, when it is not the host team) to the space; each accepts.
 *      Invites and accepts are a person's by the store's rule; nothing else below is a person's but step 4.
 *   2. B's machine opens a listen on the space and notes the feed's head.
 *   3. A opens a thread (a guest org's person must; its agents may only reply), and A's machine opens a listen on
 *      it and asks B's side a `run` (one command line).
 *   4. B's machine hears the ask on its listen. B (person) accepts it: the store lets only the addressed person
 *      consent to a `run` (asks.rs, forum.ask_person_only), never their agent.
 *   5. B's machine reads the ask, runs the command, answers `done` with `result: {exit, tail}`, closes its listen.
 *   6. A's machine hears the receipt on its listen, reads the result, replies and closes its listen; A, the
 *      thread's author, closes the thread (an agent may not close a person's thread without forum:moderate).
 *
 * The record in --out: thread.json, comments.json, asks.json, listens.json (both listens: opened, heard, closed),
 * on_behalf_of.json (every post's author and whom it acts for, as the server stamped it), audit.json (this run's
 * sharing rows), credentials.json (which credential each machine used; ids only), record.json and summary.md.
 * Pass: the thread is closed, the `run` is done with exit 0 and the nonce in its tail, the ask's asker and the
 * `done` receipt's giver are agents acting for two different people, and both machines are deleted.
 *
 * The run's command reads nothing of the repo: the ask names repo and ref because the store requires them, and B's
 * machine has no checkout of it. That is said in the record (`repo_checked_out: false`).
 */
import { createHash } from "node:crypto";
import { mkdirSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { Api, CHAT_START_SIZE, directExec, freshAccountSignUp, http, passwordSignIn, RESIGN_AFTER_MS, resolveBackend, scrub, STACK, STACK_API, waitRunning, type Exec } from "./cloud-journey.ts";
import { createWithProviderRetry } from "./cloud-resume-matrix.ts";

/** Each backend's cmux-platform origin (the forum's front) and the teams its FORUM_TEAMS lists (ids, not secrets). */
export const FORUM = {
  staging: { origin: "https://cmux-platform-staging.debussy.workers.dev", teams: ["team_f77575bdfd932388f2e3", "team_6774f37212cb1152d2a9", "team_707476aa6b8c5f66dacb"] },
  dev: { origin: "https://cmux-platform-development.debussy.workers.dev", teams: ["team_f77575bdfd932388f2e3", "team_6774f37212cb1152d2a9", "team_707476aa6b8c5f66dacb"] },
} as const;

export const SPACE = "two-owner-run";
const MARK = "FORUM_TWO_OWNER_JSON:";

export type PlanStep =
  | { name: string; method: "GET" | "POST" | "DELETE"; path: string; body?: unknown; save?: Record<string, string> }
  | { name: string; run_ask: true; thread: string; ask: string };
export type Plan = { forum: string; host: string; vars?: Record<string, string | number>; steps: PlanStep[] };
export type StepResult = { name: string; method?: string; path?: string; status: number; body: any; ran?: { command: string; exit: number } };
export type MachineAnswer = { ok: boolean; error?: string; credential?: { source: string; user: string; team: string; install: string; reader: string }; vars?: Record<string, string | number>; results: StepResult[] };

/**
 * The program a machine runs: mint its own token, make the plan's forum calls, print their answers. Python 3 from
 * the standard library plus openssl (the install key's ES256 signature). It prints ids and forum answers, never the
 * token or the key.
 */
export const MACHINE_PROGRAM = String.raw`
import base64, json, os, socket, subprocess, sys, tempfile, urllib.error, urllib.request
PLAN = json.loads(base64.b64decode("__PLAN__"))
UA = "cmux-forum-two-owner-run"
out = {"ok": False, "results": []}
def finish():
    print("${MARK}" + json.dumps(out))
    sys.exit(0)
def call(method, url, body=None, headers=None, timeout=30):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(url, data=data, method=method, headers={"content-type": "application/json", "user-agent": UA, **(headers or {})})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            status, raw = r.status, r.read()
    except urllib.error.HTTPError as e:
        status, raw = e.code, e.read()
    try:
        return status, json.loads(raw or b"null")
    except ValueError:
        return status, {"text": raw[:300].decode("utf-8", "replace")}
reader = "direct"
def root_read(path):
    global reader
    try:
        with open(path, "rb") as f:
            return f.read()
    except PermissionError:
        reader = "sudo"
        return subprocess.run(["sudo", "-n", "cat", path], check=True, capture_output=True).stdout
def b64u(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()
def unb64u(text):
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))
def edge_token():
    try:
        socket.setdefaulttimeout(5)
        socket.getaddrinfo("platform.cmux.internal", 443)
    except OSError:
        return None
    try:
        status, body = call("POST", "https://platform.cmux.internal/v1/cloud/machine-identity/token", {}, timeout=15)
    except OSError:
        return None
    return body if status == 200 and isinstance(body, dict) and body.get("access_token") else None
def key_token():
    bound = json.loads(root_read("/var/lib/cmux/bound.json"))
    key = unb64u(json.loads(root_read("/var/lib/cmux/install/key.json"))["pkcs8"])
    api, ids = bound["api_origin"].rstrip("/"), {"user": bound["user"], "install": bound["install"]}
    status, ch = call("POST", api + "/v1/auth/challenge", ids)
    if status != 200:
        raise RuntimeError("challenge refused: HTTP %s %s" % (status, json.dumps(ch)[:200]))
    prefix = ch.get("message_prefix", "")
    if not prefix.startswith("cmux-auth-v1\n") or not prefix.endswith("\n" + bound["install"] + "\n"):
        raise RuntimeError("the challenge prefix names another install; not signing")
    with tempfile.NamedTemporaryFile() as message:
        message.write((prefix + ch["nonce"]).encode())
        message.flush()
        der = subprocess.run(["openssl", "dgst", "-sha256", "-sign", "/dev/stdin", "-keyform", "DER", message.name], input=key, check=True, capture_output=True).stdout
    # DER SEQUENCE { INTEGER r, INTEGER s } to the fixed 64 bytes WebCrypto and the platform verify.
    at = 2 + (der[1] & 0x7F if der[1] & 0x80 else 0)
    parts = []
    for _ in range(2):
        n = der[at + 1]
        parts.append(der[at + 2:at + 2 + n].lstrip(b"\x00").rjust(32, b"\x00"))
        at += 2 + n
    status, tok = call("POST", api + "/v1/auth/token", {**ids, "nonce": ch["nonce"], "signature": b64u(b"".join(parts))})
    if status != 200 or not tok.get("access_token"):
        raise RuntimeError("token refused: HTTP %s %s" % (status, json.dumps(tok)[:300]))
    return tok
try:
    tok, source = edge_token(), "platform-edge"
    if tok is None:
        tok, source = key_token(), "install-key"
except Exception as e:
    out["error"] = "machine credential: %s" % (str(e)[:400])
    finish()
bearer = tok["access_token"]
out["credential"] = {"source": source, "user": tok.get("user"), "team": tok.get("team"), "install": tok.get("install"), "reader": reader}
headers = {"authorization": "Bearer " + bearer, "x-cmux-team": tok.get("team") or "", "x-forum-host": socket.gethostname()[:64]}
if PLAN["host"] != tok.get("team"):
    headers["x-forum-host-team"] = PLAN["host"]
vars = dict(PLAN.get("vars") or {})
def fill(value):
    text = json.dumps(value)
    for k, v in vars.items():
        # A value that is the whole string keeps its type (a thread number stays a number), else it is spliced in.
        text = text.replace('"{' + k + '}"', json.dumps(v)).replace("{" + k + "}", str(v))
    return json.loads(text)
def forum(method, path, body=None):
    return call(method, PLAN["forum"] + "/v1/forum" + path, body, headers)
for raw in PLAN["steps"]:
    step = fill(raw)
    if step.get("run_ask"):
        route = "/threads/%s/asks/%s" % (step["thread"], step["ask"])
        status, ask = forum("GET", route)
        if status != 200 or ask.get("type") != "run" or ask.get("state") != "accepted":
            out["results"].append({"name": step["name"], "method": "GET", "path": route, "status": status, "body": ask})
            out["error"] = "%s: the run ask is not accepted (HTTP %s, state %s)" % (step["name"], status, ask.get("state") if isinstance(ask, dict) else None)
            finish()
        limit = (ask.get("limits") or {}).get("timeout_s") or 60
        try:
            done = subprocess.run(["sh", "-c", ask["command"]], capture_output=True, timeout=limit, cwd="/tmp", env={"PATH": "/usr/local/bin:/usr/bin:/bin", "HOME": "/tmp"})
            code, tail = done.returncode, (done.stdout + done.stderr).decode("utf-8", "replace")[-2000:]
        except subprocess.TimeoutExpired:
            code, tail = 124, "timed out after %s s" % limit
        status, body = forum("POST", route + "/receipt", {"receipt": "done", "note": "ran on " + socket.gethostname()[:64], "result": {"exit": code, "tail": tail}})
        out["results"].append({"name": step["name"], "method": "POST", "path": route + "/receipt", "status": status, "body": body, "ran": {"command": ask["command"], "exit": code}})
    else:
        status, body = forum(step["method"], step["path"], step.get("body"))
        out["results"].append({"name": step["name"], "method": step["method"], "path": step["path"], "status": status, "body": body})
    if status not in (200, 201):
        out["error"] = "%s: HTTP %s %s" % (step["name"], status, json.dumps(body)[:300])
        finish()
    for name, key in (step.get("save") or {}).items():
        value = body
        for part in key.split("."):
            value = value.get(part) if isinstance(value, dict) else None
        if value is None:
            out["error"] = "%s: the answer has no %s" % (step["name"], key)
            finish()
        vars[name] = value
out["vars"] = vars
out["ok"] = True
finish()
`;

export function machineCommand(plan: Plan): string {
  const program = MACHINE_PROGRAM.replace("__PLAN__", Buffer.from(JSON.stringify(plan)).toString("base64"));
  return `python3 - <<'FORUM_TWO_OWNER_EOF'\n${program}\nFORUM_TWO_OWNER_EOF`;
}

export function parseMachineAnswer(stdout: string): MachineAnswer | null {
  const line = stdout.split("\n").reverse().find((l) => l.startsWith(MARK));
  if (!line) return null;
  try { return JSON.parse(line.slice(MARK.length)) as MachineAnswer; } catch { return null; }
}

type Posted = { where: string; kind: string | null; id: string | null; person: string | null; org: string | null };

/** Every post's author on the thread, as the server stamped it: who posted (kind, id) and the person it acts for. */
export function onBehalfOf(thread: any, comments: any[], asks: any[]): Posted[] {
  const author = (where: string, a: any): Posted => ({ where, kind: a?.kind ?? null, id: a?.id ?? null, person: (a?.kind === "person" ? a?.id : a?.on_behalf_of) ?? null, org: a?.org ?? null });
  const rows: Posted[] = [author(`thread #${thread?.number}`, thread?.author)];
  for (const c of comments ?? []) rows.push(author(`comment ${c?.id}`, c?.author));
  for (const a of asks ?? []) {
    rows.push({ where: `ask ${a?.id} (${a?.type})`, kind: a?.asker?.holder?.kind ?? null, id: a?.asker?.holder?.id ?? null, person: a?.asker?.person ?? null, org: a?.asker?.org ?? null });
    for (const r of a?.receipts ?? []) rows.push({ where: `ask ${a?.id} receipt ${r?.receipt}`, kind: r?.by?.kind ?? null, id: r?.by?.id ?? null, person: r?.by?.person ?? null, org: r?.by?.org ?? null });
  }
  return rows;
}

/** What the record must show to pass; an empty list is a pass. */
export function verdict(input: { thread: any; asks: any[]; posted: Posted[]; nonce: string; userA: string; userB: string }): string[] {
  const problems: string[] = [];
  const { thread, asks, posted, nonce, userA, userB } = input;
  if (!userA || !userB || userA === userB) problems.push(`the two machines act for the same person (${userA})`);
  if (thread?.state !== "closed") problems.push(`the thread is ${thread?.state}, not closed`);
  const run = (asks ?? []).find((a) => a?.type === "run");
  if (!run) return [...problems, "the thread has no run ask"];
  if (run.state !== "done") problems.push(`the run ask is ${run.state}, not done`);
  if (run.result?.exit !== 0) problems.push(`the run's exit is ${run.result?.exit}`);
  if (!String(run.result?.tail ?? "").includes(nonce)) problems.push("the run's tail lacks this run's nonce");
  if (run.asker?.person !== userA || run.asker?.holder?.kind !== "agent") problems.push(`the ask's asker is ${run.asker?.holder?.kind} for ${run.asker?.person}, not A's agent`);
  const done = (run.receipts ?? []).find((r: any) => r?.receipt === "done");
  if (done?.by?.person !== userB || done?.by?.kind !== "agent") problems.push(`the done receipt is by ${done?.by?.kind} for ${done?.by?.person}, not B's agent`);
  const agents = new Set(posted.filter((p) => p.kind === "agent" && p.person).map((p) => p.person));
  if (agents.size < 2) problems.push(`agents posted for ${agents.size} person(s), not two`);
  // The thread itself is opened by A, a person (a guest org's agents may not open one); the ask and the receipt are the machines'.
  if (!String(done?.by?.id ?? "").startsWith("install:")) problems.push("the done receipt is not from a machine's own install credential");
  return problems;
}

/**
 * An exec that wakes its machine when the platform paused it and asks once more. Staging pauses an idle machine: run
 * 46485712574 (11-30 18:34Z) created B's machine at 18:34:49, then A's create was lost to the provider and asked
 * again, and by B's first exec at 18:41:43 (its credential mint) B's machine was paused: `client-session: HTTP 409
 * "cloud.machine.paused"`. Any exec here can meet that (the walk waits on listens and a person's accept between
 * calls), so every exec goes through this. Only a paused answer wakes; any other error fails the step as before.
 */
export function wakeOnPaused(
  exec: Exec,
  wake: () => Promise<void>,
  log: (line: string) => void = () => {},
  sleep: (ms: number) => Promise<void> = (ms) => new Promise((resolve) => setTimeout(resolve, ms)),
): Exec {
  return async (command, timeoutMs) => {
    let woke = false;
    for (let busy = 0; ; ) {
      try {
        return await exec(command, timeoutMs);
      } catch (error) {
        const text = String((error as Error)?.message ?? error);
        if (!woke && /cloud\.machine\.paused/.test(text)) {
          woke = true;
          log("the machine was paused (idle); starting it and asking again");
          await wake();
          continue;
        }
        // The machine's host answered it could not take the exec (nothing ran): run 46613600341 (12-01 09:08Z) failed
        // "A's machine listens on the thread ...: exec: HTTP 503 \"vm_unavailable\" (overloaded)". Wait and ask again.
        if (/HTTP 503\b/.test(text) && /vm_unavailable/.test(text) && busy < EXEC_BUSY_WAITS_MS.length) {
          const ms = EXEC_BUSY_WAITS_MS[busy++];
          log(`the machine's host was busy (503 vm_unavailable); asking again in ${ms / 1000} s`);
          await sleep(ms);
          continue;
        }
        throw error;
      }
    }
  };
}

/** The waits before each new ask after a 503 vm_unavailable: about 2.5 min in all, then the step fails. */
export const EXEC_BUSY_WAITS_MS = [5_000, 10_000, 20_000, 40_000, 60_000];

const arg = (name: string) => { const i = process.argv.indexOf(name); return i < 0 ? undefined : process.argv[i + 1]; };

/** No create is asked later than this after the first (one 300 s wait plus a 30 s backoff fits; a third ask does not), so the run fits its 25-minute job. */
const CREATE_LATEST_START_MS = 8 * 60_000;

type Owner = { label: "A" | "B"; email: string; password: string; api: Api; machine?: string; made?: string[]; exec?: Exec; user?: string; team?: string; install?: string; source?: string };

async function main(): Promise<number> {
  const backendName = arg("--backend") ?? "staging";
  const outDir = arg("--out");
  if (!outDir) { console.error("usage: forum-two-owner-run.ts --backend staging|dev --out DIR [--host-team TEAM]"); return 2; }
  const forum = FORUM[backendName as keyof typeof FORUM];
  if (!forum) { console.error(`--backend ${backendName}: staging or dev (the forum's listed teams are known for those)`); return 2; }
  const backend = resolveBackend(backendName);
  const email = process.env.CMUX_DOGFOOD_STACK_EMAIL ?? "", password = process.env.CMUX_DOGFOOD_STACK_PASSWORD ?? "";
  if (!email || !password) { console.error("owner A is the agent test account: CMUX_DOGFOOD_STACK_EMAIL and CMUX_DOGFOOD_STACK_PASSWORD are not set"); return 2; }
  mkdirSync(outDir, { recursive: true });
  const secrets: string[] = [email, password];
  const journey = { secrets };
  const nonce = `two-owner-${Date.now().toString(36)}${Math.random().toString(36).slice(2, 8)}`;
  const startedAt = new Date().toISOString();
  const steps: { step: string; ok: boolean; ms: number; detail: string }[] = [];
  const record: Record<string, any> = { rfd: "0087 §9.3", backend: backend.name, forum: forum.origin, space: SPACE, nonce, started_at: startedAt, repo_checked_out: false, steps };
  const write = (name: string, value: unknown) => writeFileSync(path.join(outDir, name), scrub(typeof value === "string" ? value : JSON.stringify(value, null, 2) + "\n", secrets));
  const step = async <T>(name: string, run: () => Promise<{ value: T; detail: string }>): Promise<T> => {
    const t0 = performance.now();
    try {
      const { value, detail } = await run();
      steps.push({ step: name, ok: true, ms: Math.round(performance.now() - t0), detail: scrub(detail, secrets) });
      console.log(`ok   ${name}: ${scrub(detail, secrets)}`);
      return value;
    } catch (error) {
      const detail = scrub(String((error as Error).message ?? error), secrets).slice(0, 600);
      steps.push({ step: name, ok: false, ms: Math.round(performance.now() - t0), detail });
      console.log(`FAIL ${name}: ${detail}`);
      throw new Error(`${name}: ${detail}`);
    }
  };
  const owners: Owner[] = [];
  const stack = STACK[backend.stack];
  /**
   * A person bearer, signed in again only past RESIGN_AFTER_MS: Stack access tokens last about an hour and the walk can
   * outlive one, but a sign-in per forum call (about ten for A in seconds) drew Stack 429s on every cleanup step of
   * job 142442882203 (2026-12-01), which left both machines undeleted.
   */
  const signedIn = new Map<string, { access: string; at: number }>();
  const bearer = async (o: Owner) => {
    const held = signedIn.get(o.email);
    if (held && Date.now() - held.at < RESIGN_AFTER_MS) return held.access;
    const t = await passwordSignIn(stack, o.email, o.password); secrets.push(t.access, t.refresh);
    signedIn.set(o.email, { access: t.access, at: Date.now() });
    return t.access;
  };
  const person = async (o: Owner, team: string, host: string | null, method: string, route: string, body?: unknown) =>
    http(method, `${forum.origin}/v1/forum${route}`, body, { authorization: `Bearer ${await bearer(o)}`, "x-cmux-team": team, ...(host && host !== team ? { "x-forum-host-team": host } : {}) }, 30_000);
  const want = (r: { status: number; body: any }, what: string, ...ok: number[]) => { if (!ok.includes(r.status)) throw new Error(`${what}: HTTP ${r.status} ${JSON.stringify(r.body ?? null).slice(0, 300)}`); return r.body; };
  const onMachine = async (o: Owner, plan: Plan): Promise<MachineAnswer> => {
    const r = await o.exec!(machineCommand(plan), 180_000);
    const answer = parseMachineAnswer(r.stdout);
    if (!answer) throw new Error(`machine ${o.label} printed no answer (exit ${r.code}): ${(r.stderr || r.stdout).slice(-300)}`);
    if (!answer.ok) throw new Error(`machine ${o.label}: ${answer.error}`);
    return answer;
  };
  const listens: Record<string, any> = {};
  const invited: { team: string; owner: Owner }[] = [];
  let host = "";
  let failure: string | null = null;
  try {
    const a: Owner = await step("owner A signs in (the agent test account)", async () => {
      const api = new Api(backend.api); api.bearer = (await passwordSignIn(stack, email, password)).access; secrets.push(api.bearer);
      return { value: { label: "A" as const, email, password, api }, detail: backend.api };
    });
    owners.push(a);
    const b: Owner = await step("owner B signs up (a brand-new account)", async () => {
      const account = await freshAccountSignUp(backend.stack); secrets.push(account.access, account.refresh, account.password, account.email);
      const api = new Api(backend.api); api.bearer = account.access;
      return { value: { label: "B" as const, email: account.email, password: account.password, api }, detail: "dev Stack project" };
    });
    owners.push(b);
    await Promise.all(owners.map((o) => step(`${o.label} creates a Cloud machine`, async () => {
      await o.api.op("user.ensure", {}, `${nonce}-${o.label}-user`);
      // A create the provider loses (cloud.provider.unavailable, or settled cloud.machine.create_overdue: run
      // 46403822629) is asked again after a wait, as the resume matrix does; any other error fails the run at once.
      // No ask starts past CREATE_LATEST_START_MS so the run fits its 25-minute job. Every machine made is deleted.
      const t0 = Date.now();
      const { retries } = await createWithProviderRetry(async (n) => {
        const suffix = n ? `-r${n}` : "";
        const made = await o.api.op("cloud.machine.create", { name: `${nonce}-${o.label.toLowerCase()}${suffix}`, size: CHAT_START_SIZE }, `${nonce}-${o.label}-machine${suffix}`);
        o.machine = made.machine.id;
        (o.made ??= []).push(made.machine.id);
        await waitRunning(o.api, o.machine!, 300_000);
      }, { latestStartAt: t0 + CREATE_LATEST_START_MS, log: (l) => console.log(`${o.label}: ${l}`) });
      o.api.bearer = await bearer(o);
      let wakes = 0;
      o.exec = wakeOnPaused(directExec(o.api, o.machine!, journey), async () => {
        await o.api.op("cloud.machine.start", { machine: o.machine }, `${nonce}-${o.label}-wake-${++wakes}`);
        await waitRunning(o.api, o.machine!, 300_000);
      }, (l) => console.log(`${o.label}: ${l}`));
      return { value: null, detail: `${o.machine} running${retries.length ? ` after ${retries.length} create(s) lost to the provider` : ""}` };
    })));
    host = await step("the host team (a team the forum is on, where A may act)", async () => {
      const candidates: string[] = arg("--host-team") ? [arg("--host-team")!] : [...forum.teams];
      // A's own Stack teams, as cmux-platform derives their ids (src/server/auth/Ids.ts): one of them may be listed.
      const mine = await http("GET", `${STACK_API}/api/v1/teams?user_id=me`, undefined, { "x-stack-access-type": "client", "x-stack-project-id": stack.project, "x-stack-publishable-client-key": stack.clientKey, "x-stack-access-token": await bearer(a) }, 30_000);
      const own = (mine.body?.items ?? []).map((t: any) => `team_${createHash("sha256").update(`stack-team:${stack.project}:${t.id}`).digest("hex").slice(0, 20)}`);
      if (!arg("--host-team")) for (const team of own) if (!candidates.includes(team)) candidates.push(team);
      const seen: string[] = [];
      for (const team of candidates) {
        const r = await person(a, team, null, "GET", "/spaces");
        seen.push(`${team}${own.includes(team) ? " (A's Stack team)" : ""} ${r.status} ${r.body?.code ?? ""} ${String(r.body?.message ?? "").slice(0, 80)}`.trim());
        if (r.status === 200) return { value: team, detail: team };
      }
      throw new Error(`no team the forum is on admits owner A (${own.length} Stack team(s) of its own): ${seen.join("; ")}`);
    });
    record.host_team = host;
    // Each machine says who it is with its own credential; nothing is posted yet.
    await Promise.all(owners.map((o) => step(`${o.label}'s machine mints its own credential`, async () => {
      // B's machine waits while A's create is asked again (minutes), and the platform pauses an idle machine
      // (run 46485712574: client-session 409 cloud.machine.paused). A paused one is woken first, as a message would.
      const seen = await o.api.read("cloud.machine.get", { machine: o.machine! });
      if (seen.status === "paused") { await o.api.op("cloud.machine.start", { machine: o.machine! }, `${nonce}-${o.label}-wake`); await waitRunning(o.api, o.machine!, 300_000); }
      const r = await o.exec!(machineCommand({ forum: forum.origin, host, steps: [] }), 120_000);
      const answer = parseMachineAnswer(r.stdout);
      if (!answer) throw new Error(`no answer (exit ${r.code}): ${(r.stderr || r.stdout).slice(-300)}`);
      if (!answer.ok || !answer.credential?.user || !answer.credential.team) throw new Error(answer.error ?? "the credential names no user or team");
      Object.assign(o, { user: answer.credential.user, team: answer.credential.team, install: answer.credential.install, source: answer.credential.source });
      return { value: null, detail: `${answer.credential.source} (read ${answer.credential.reader}): install ${o.install}, for ${o.user} in ${o.team}` };
    })));
    record.owners = Object.fromEntries(owners.map((o) => [o.label, { user: o.user, team: o.team, machine: o.machine, install: o.install, credential: o.source }]));
    write("credentials.json", record.owners);
    if (a.user === b.user) throw new Error(`both machines act for ${a.user}`);
    await step("the shared space", async () => {
      const spaces = want(await person(a, host, null, "GET", "/spaces"), "GET /spaces", 200);
      if (!spaces.some((s: any) => s.name === SPACE)) want(await person(a, host, null, "POST", "/spaces", { name: SPACE }), `creating ${SPACE}`, 200, 201, 409);
      return { value: null, detail: `${SPACE} in ${host}` };
    });
    for (const o of owners) {
      if (o.team === host) continue;
      await step(`${o.label}'s team is invited to the space and accepts`, async () => {
        want(await person(a, host, null, "POST", `/spaces/${SPACE}/orgs`, { org: o.team, grants: ["forum:read", "forum:write"] }), `inviting ${o.team}`, 200, 201);
        invited.push({ team: o.team!, owner: o });
        want(await person(o, o.team!, host, "POST", `/spaces/${SPACE}/orgs/${o.team}/accept`, {}), `${o.label}'s accept`, 200);
        return { value: null, detail: `${o.team} is a guest of ${host}` };
      });
    }
    const plan = (o: Owner, vars: Record<string, string | number>, planSteps: PlanStep[]): Promise<MachineAnswer> => onMachine(o, { forum: forum.origin, host, vars, steps: planSteps });
    const bOpen = await step("B's machine opens a listen on the space", async () => {
      const r = await plan(b, {}, [
        { name: "open listen", method: "POST", path: "/listens", body: { space: SPACE, ttl_s: 3600 }, save: { listen: "id" } },
        { name: "feed head", method: "GET", path: `/feed?space=${SPACE}&limit=1`, save: { head: "head" } },
      ]);
      listens.B = { opened: r.results[0].body, head: r.vars!.head };
      return { value: r.vars!, detail: `listen ${r.vars!.listen}, feed head ${r.vars!.head}` };
    });
    const command = `echo ${nonce} && uname -sm`;
    // The store's rule for a guest org in a shared space: its people open threads, its agents reply (403 otherwise).
    // So A opens the thread as a person, and A's machine does everything after: the listen, the ask, the close.
    const opened = await step("A opens the thread (the store's rule: a guest org's person, not their agent)", async () => {
      const t = want(await person(a, a.team!, host, "POST", "/threads", { space: SPACE, title: `Two owners, one task (${nonce})`, body: "RFD 0087 §9.3: A's machine asks B's machine to run one command and reads its receipt, through the forum alone.", labels: ["demo"] }), "A's thread", 200, 201);
      if (typeof t?.number !== "number") throw new Error(`the thread answer carries no number: ${JSON.stringify(t ?? null).slice(0, 200)}`);
      return { value: { thread: t.number as number }, detail: `thread #${t.number}` };
    });
    const asked = await step("A's machine listens on the thread and asks B's side to run", async () => {
      const r = await plan(a, { thread: opened.thread }, [
        { name: "open listen", method: "POST", path: "/listens", body: { thread: "{thread}", ttl_s: 3600 }, save: { listen: "id" } },
        { name: "feed head", method: "GET", path: `/feed?space=${SPACE}&limit=1`, save: { head: "head" } },
        { name: "ask run", method: "POST", path: "/threads/{thread}/asks", body: { type: "run", to: { person: b.user, org: b.team }, body: "Please run this and send the receipt.", repo: "manaflow-ai/cmux", ref: process.env.GITHUB_SHA || "feat-cmux-next", command, limits: { timeout_s: 60 } }, save: { ask: "id" } },
      ]);
      listens.A = { opened: r.results[0].body, head: r.vars!.head };
      return { value: { ...r.vars!, thread: opened.thread }, detail: `thread #${opened.thread}, ask ${r.vars!.ask}, A's listen ${r.vars!.listen}` };
    });
    record.thread = asked.thread; record.ask = asked.ask; record.command = command;
    await step("B's machine hears the ask on its listen", async () => {
      const r = await plan(b, { head: bOpen.head }, [
        { name: "heard", method: "GET", path: "/feed?listens=1&after={head}&limit=100" },
        { name: "my open asks", method: "GET", path: "/asks" },
      ]);
      const events: any[] = r.results[0].body?.events ?? [];
      listens.B.heard = events;
      const heard = events.find((e) => e?.ask?.id === asked.ask || (e?.kind === "ask.created" && e?.thread === asked.thread));
      if (!heard) throw new Error(`the listen heard ${events.length} event(s), none of them ask ${asked.ask}`);
      if (!(r.results[1].body ?? []).some((x: any) => x?.id === asked.ask)) throw new Error(`GET /asks does not list ask ${asked.ask}`);
      return { value: null, detail: `${events.length} event(s), ${heard.kind} among them` };
    });
    await step("B consents to the run (the store's rule: the person, not their agent)", async () => {
      const ask = want(await person(b, b.team!, host, "POST", `/threads/${asked.thread}/asks/${asked.ask}/receipt`, { receipt: "accepted" }), "B's accepted receipt", 200, 201);
      return { value: null, detail: `ask ${asked.ask} is ${ask.state}` };
    });
    await step("B's machine runs the command and answers done", async () => {
      const r = await plan(b, { thread: asked.thread, ask: asked.ask, listen: bOpen.listen }, [
        { name: "run and receipt", run_ask: true, thread: "{thread}", ask: "{ask}" },
        { name: "close listen", method: "DELETE", path: "/listens/{listen}" },
      ]);
      listens.B.closed = r.results[1].body;
      return { value: null, detail: `exit ${r.results[0].ran?.exit}; receipt ${r.results[0].body?.state}` };
    });
    await step("A's machine hears the receipt and replies", async () => {
      const r = await plan(a, { thread: asked.thread, ask: asked.ask, listen: asked.listen, head: asked.head }, [
        { name: "heard", method: "GET", path: "/feed?listens=1&after={head}&limit=100" },
        { name: "read ask", method: "GET", path: "/threads/{thread}/asks/{ask}" },
        { name: "reply", method: "POST", path: "/threads/{thread}/comments", body: { body: "Receipt read: the run is done." } },
        { name: "close listen", method: "DELETE", path: "/listens/{listen}" },
      ]);
      const events: any[] = r.results[0].body?.events ?? [];
      listens.A.heard = events; listens.A.closed = r.results[3].body;
      if (!events.some((e) => e?.kind === "ask.done")) throw new Error(`A's listen heard ${events.length} event(s), no ask.done`);
      const result = r.results[1].body?.result;
      if (result?.exit !== 0 || !String(result?.tail ?? "").includes(nonce)) throw new Error(`the ask's result is ${JSON.stringify(result ?? null).slice(0, 200)}`);
      return { value: null, detail: `heard ask.done; result exit ${result.exit}` };
    });
    await step("A closes the thread (the store's rule: its author, a person, not their agent)", async () => {
      want(await person(a, a.team!, host, "POST", `/threads/${asked.thread}/close`, {}), "A's close", 200, 201);
      return { value: null, detail: `thread #${asked.thread}` };
    });
    await step("the record (read by A, a person, in the host team)", async () => {
      const thread = want(await person(a, host, null, "GET", `/threads/${asked.thread}`), "the thread", 200);
      const comments = want(await person(a, host, null, "GET", `/threads/${asked.thread}/comments`), "the comments", 200);
      const asks = want(await person(a, host, null, "GET", `/threads/${asked.thread}/asks`), "the asks", 200);
      const audit = await person(a, host, null, "GET", "/audit?limit=200");
      const teams = new Set(owners.map((o) => o.team));
      const rows = audit.status === 200 && Array.isArray(audit.body) ? audit.body.filter((e: any) => e?.space === SPACE && (teams.has(e?.org) || teams.has(e?.actor?.org)) && String(e?.last_at ?? e?.at) >= startedAt) : [];
      const posted = onBehalfOf(thread, comments, asks);
      write("thread.json", thread); write("comments.json", comments); write("asks.json", asks); write("listens.json", listens);
      write("on_behalf_of.json", posted);
      write("audit.json", audit.status === 200 ? rows : { refused: audit.status, body: audit.body });
      const problems = verdict({ thread, asks, posted, nonce, userA: a.user!, userB: b.user! });
      record.on_behalf_of = posted; record.audit_rows = rows.length; record.audit_status = audit.status;
      record.people = [...new Set(posted.filter((p) => p.kind === "agent" && p.person).map((p) => p.person))];
      if (audit.status !== 200) problems.push(`GET /audit answered ${audit.status}`);
      else if (invited.length > 0 && !rows.some((e: any) => e?.action === "accept")) problems.push("the audit has no accept row for this run");
      if (problems.length > 0) throw new Error(problems.join("; "));
      return { value: null, detail: `thread #${asked.thread} closed; agents posted for ${record.people.join(" and ")}; ${rows.length} audit row(s)` };
    });
  } catch (error) {
    failure = scrub(String((error as Error).message ?? error), secrets);
  } finally {
    for (const { team, owner } of invited) {
      await step(`${owner.label}'s team leaves the space`, async () => {
        const r = await person(owners[0], host, null, "DELETE", `/spaces/${SPACE}/orgs/${team}`);
        return { value: null, detail: `revoke answered ${r.status}` };
      }).catch(() => undefined);
    }
    for (const o of owners) {
      for (const [i, machine] of (o.made ?? []).entries()) {
        await step(`${o.label}'s machine${i ? ` (create ${i + 1})` : ""} is deleted`, async () => {
          o.api.bearer = await bearer(o);
          await o.api.deleteMachine(machine, `${nonce}-${o.label}-delete${i ? `-r${i}` : ""}`, 120_000);
          return { value: null, detail: machine };
        }).catch((error) => { failure = failure ?? scrub(String((error as Error).message ?? error), secrets); });
      }
    }
  }
  record.finished_at = new Date().toISOString();
  record.pass = failure === null;
  if (failure) record.failure = failure;
  write("record.json", record);
  write("summary.md", [
    `**${record.pass ? "pass" : "FAIL"}**: two owners, two Cloud machines, one task through the forum (${backend.name}, host team ${host || "none"}, space \`${SPACE}\`)`,
    "",
    ...(failure ? [`Stopped at: ${failure}`, ""] : []),
    "| step | result | ms | detail |", "| --- | --- | ---: | --- |",
    ...steps.map((s) => `| ${s.step} | ${s.ok ? "ok" : "FAIL"} | ${s.ms} | ${s.detail.replace(/\|/g, "\\|").replace(/\n/g, " ")} |`),
    "",
    ...(record.on_behalf_of ? ["| post | by | acts for | org |", "| --- | --- | --- | --- |", ...record.on_behalf_of.map((p: Posted) => `| ${p.where} | ${p.kind} ${p.id} | ${p.person} | ${p.org} |`), ""] : []),
  ].join("\n"));
  return record.pass ? 0 : 1;
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main().then((code) => process.exit(code), (error) => { console.error(String(error?.message ?? error)); process.exit(1); });
}
