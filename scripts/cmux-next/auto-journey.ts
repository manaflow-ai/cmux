#!/usr/bin/env bun
/**
 * Auto mode's real journey against staging: one chat goes Mac -> Cloud -> Mac (.github/workflows/auto-journey.yml).
 *
 * The script is the FakeAutoCloud journey (cmux-tui/crates/acpmux/tests/auto_journey, `journey.rs` and `steps.rs`)
 * run on real pieces: this Mac's acpmux daemon, built from the dispatched commit, is the laptop; a fresh Cloud
 * machine of the agent test account is the Auto machine; the store is staging's /v1/auto-sessions
 * (backend/apps/api/src/auto-sessions/routes.ts). The person's moves are the owner's routes, as the app's banner
 * sends them.
 *
 *   1. sign in        Stack password sign-in as the agent test account; a `cli` install of its own, whose token the
 *                     daemon gets the way it gets the app's (`cmux --json auth token`, a stub that mints it here).
 *   2. store          GET /v1/auto-sessions answers. A 404 is expected since cmux#76577 (2026-12-08) retired the
 *                     Auto store (AUTO_SESSION_DO unbound, routes deleted; Leo, 2026-12-07: "we dont need to serve
 *                     autocloud"): not a staging outage.
 *   3. machine        a new Cloud machine for this run, running, and the owner's Auto machine
 *                     (GET/PUT /v1/auto-sessions/machine). The same stand-in harness is installed on it.
 *   4. Mac daemon     `cmux-tui acp daemon run` in a fresh HOME with AutoCloud's switch `cloud.autoCloud` on (this
 *                     run's settings file only: the test account on this ephemeral VM), the stand-in harness, and
 *                     the install's sign-in.
 *   5. chat on Mac    a checkout with a local commit and uncommitted work; `session/new`, Auto on
 *                     (`_acpmux/auto_session/set`), a prompt answered on the Mac; the store holds it as
 *                     `device:<id>` with a snapshot that covers its last event.
 *   6. to the Cloud   POST /v1/auto-sessions/:id/move {to: "cloud"}; the holder becomes `vm:<machine>`; S4 with the Mac
 *                     daemon stopped (auto-journey-s4.ts: the phone's read, then timed inbox sends that each run once on
 *                     the machine; OUT/s4.json); the machine's
 *                     folder has the Mac's commit and uncommitted work; a message sent to the chat
 *                     (POST /v1/auto-sessions/:id/inbox) is answered by the harness on the machine.
 *   7. back home      POST /v1/auto-sessions/:id/move {to: "local", device}; the holder becomes `device:<id>`; the
 *                     Mac's folder has the machine's file change; the Mac's transcript (`session/load`) has the
 *                     Mac's prompt and the Cloud's, once each; the next prompt runs on the Mac.
 *
 * The stand-in harness is acpmux's own `cli-agent` over a shell script that answers `side=mac` or `side=vm` and
 * writes one line to `auto-journey-ran.txt` in the chat's folder: it needs no model login on either side, and its
 * answer says where the turn ran.
 *
 * Writes OUT/auto-journey.json (steps) and OUT/summary.md; never a token. The machine and the install are removed
 * at the end (also by `--cleanup` from an always() step).
 *
 *   bun scripts/cmux-next/auto-journey.ts --backend staging --cmux PATH/cmux-tui --out DIR
 *   bun scripts/cmux-next/auto-journey.ts --mint-token STATE_FILE     (the daemon's `cmux --json auth token`)
 *   bun scripts/cmux-next/auto-journey.ts --backend staging --cleanup DIR
 */
import { spawn, type ChildProcess } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

import { phoneSends, s4Detail, type S4Result } from "./auto-journey-s4.ts";
import { Api, CHAT_START_SIZE, STACK, directExec, http, listAllMachines, passwordSignIn, resolveBackend, scrub, sleep, staleJourneyInstalls, staleJourneyMachines, waitRunning } from "./cloud-journey.ts";
import { guestScript, writeGuestHarnessProfile } from "./guest-harness-profile";

type Step = { step: string; status: "pass" | "fail" | "skip"; ms: number; detail: string };
type View = { id: string; holder: string; epoch: number; version: number; lastSeq: number; snapshot: number; standby: string[]; auto: boolean; move?: unknown; leaseExpiresAt?: number };

const MOVE_BUDGET_MS = 6 * 60_000;
const TURN_BUDGET_MS = 4 * 60_000;
const HARNESS = "auto-journey";
/** The Mac stops with no move, this many times (auto-journey-sleep.ts); 0, the default, skips the leg. */
const SLEEP_TRIES = Math.max(0, Math.min(20, Number(process.env.AUTO_JOURNEY_SLEEP_TRIES) || 0));
/** S4's phone sends a run (auto-journey-s4.ts); AUTO_JOURNEY_S4_SENDS changes it. */
const S4_SENDS = Math.max(1, Math.min(100, Number(process.env.AUTO_JOURNEY_S4_SENDS) || 20));
/** cmux NEXT's config folder on this side: `cmux-next` on macOS (cmux-config NEXT_DIR, location.rs; #53567), where the
 * daemon reads harness profiles. The Linux guest keeps `cmux`. */
const NEXT_DIR = process.platform === "darwin" ? "cmux-next" : "cmux";
const RAN_FILE = "auto-journey-ran.txt";
/** The move to the Cloud: `store` (the owner's POST move, as the app's banner sends it) or `chat` (`_acpmux/chat_move
 * {on: cloud}` on the Mac daemon, what `cmux chat move SESSION --on cloud` sends; ask-9337ad71cb). */
const MOVE_VIA = process.env.AUTO_JOURNEY_MOVE === "chat" ? "chat" : "store";

const argValue = (name: string, argv = process.argv): string | undefined => {
  const i = argv.indexOf(name);
  return i >= 0 ? argv[i + 1] : undefined;
};
const shq = (s: string) => `'${s.replace(/'/g, `'\\''`)}'`;
const short = (v: unknown) => JSON.stringify(v ?? null).slice(0, 300);
/** The guest's shell prelude (cloud-journey.ts GUEST): HOME, and `$c` the guest's cmux-tui. */
const GUEST = 'export HOME="${HOME:-/home/cmux}"; cd "$HOME" 2>/dev/null || cd /; c=cmux-tui; [ -x "$HOME/.cmux/bin/cmux-tui" ] && c="$HOME/.cmux/bin/cmux-tui"; c="$(command -v "$c" || echo "$c")"; ';

/** A failed turn's records in full (the error, stop reason or failed status), not the last 400 characters of all of them. */
const turnFailure = (records: Array<{ seq: number; record: unknown }>): string => {
  const said = records.map((e) => `seq ${e.seq} ${JSON.stringify(e.record)}`).filter((t) => /error|fail|stopReason|stop_reason|turn_result|refus/i.test(t));
  return (said.length ? said.slice(-6).map((t) => t.slice(0, 600)).join(" | ") : `no error record in ${records.length} event(s)`).slice(-3000);
};

/** The stand-in agent: answers where it ran and leaves a line in the chat's folder. */
const agentScript = (side: "mac" | "vm") => `#!/bin/sh
p="$(cat | tr '\\n' ' ' | cut -c1-200)"
printf '%s\\n' "side=${side} prompt=$p" >> ${RAN_FILE}
${side === "mac" ? 'case "$p" in *slow*) sleep 150;; esac\n' : ""}echo "AUTO_JOURNEY_REPLY side=${side} prompt=$p host=$(hostname -s 2>/dev/null || hostname)"
`;
const harnessProfile = (cmuxTui: string, script: string) =>
  `schema = 1\nid = "${HARNESS}"\nprotocol = "acp"\ncommand = ${JSON.stringify(cmuxTui)}\nargs = ["acp", "cli-agent", "--", ${JSON.stringify(script)}]\n`;

// ---------------------------------------------------------------- the install's token, for the Mac daemon

export type InstallState = { api: string; user: string; install: string; jwk: JsonWebKey; team?: string };

export async function mintInstallToken(state: InstallState): Promise<{ access_token: string; expires_in?: number }> {
  const key = await crypto.subtle.importKey("jwk", state.jwk, { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
  const ch = await http("POST", `${state.api}/v1/auth/challenge`, { user: state.user, install: state.install }, {});
  if (ch.status !== 200) throw new Error(`challenge HTTP ${ch.status} ${short(ch.body)}`);
  const message = new TextEncoder().encode(`${ch.body.message_prefix}${ch.body.nonce}`);
  const signature = Buffer.from(new Uint8Array(await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, message))).toString("base64url");
  const tok = await http("POST", `${state.api}/v1/auth/token`, { user: state.user, install: state.install, nonce: ch.body.nonce, signature }, {});
  if (tok.status !== 200 || typeof tok.body.access_token !== "string") throw new Error(`token HTTP ${tok.status} ${short(tok.body?.error ?? tok.body)}`);
  return { access_token: tok.body.access_token, expires_in: typeof tok.body.expires_in === "number" ? tok.body.expires_in : undefined };
}

/** `--mint-token STATE`: what `cmux --json auth token` prints for the daemon's sign-in (laptop/sign_in.rs). */
async function mintMode(stateFile: string): Promise<number> {
  const state = JSON.parse(readFileSync(stateFile, "utf8")) as InstallState;
  const t = await mintInstallToken(state);
  process.stdout.write(JSON.stringify({ access_token: t.access_token, expires_in: t.expires_in ?? 600, api_origin: state.api, team: state.team ?? null }));
  return 0;
}

// ---------------------------------------------------------------- the Mac daemon's socket (ACP + acpmux methods)

export class Socket {
  private buf = "";
  private next = 1;
  private waiting = new Map<number, { ok: (v: any) => void; err: (e: Error) => void }>();
  readonly notes: any[] = [];
  private changes = new Set<() => void>();
  private closeWaiters = new Set<() => void>();
  private closed = false;
  private markClosed() {
    if (this.closed) return;
    this.closed = true;
    for (const w of this.waiting.values()) w.err(new Error("the daemon's socket closed"));
    this.waiting.clear();
    for (const changed of this.changes) changed();
    for (const closed of this.closeWaiters) closed();
  }
  private constructor(private conn: net.Socket) {
    conn.setEncoding("utf8");
    conn.on("data", (chunk: string) => {
      this.buf += chunk;
      for (let nl = this.buf.indexOf("\n"); nl >= 0; nl = this.buf.indexOf("\n")) {
        const line = this.buf.slice(0, nl).trim();
        this.buf = this.buf.slice(nl + 1);
        if (!line) continue;
        let msg: any;
        try { msg = JSON.parse(line); } catch { continue; }
        if (msg.id !== undefined && this.waiting.has(msg.id) && (msg.result !== undefined || msg.error !== undefined)) {
          const w = this.waiting.get(msg.id)!;
          this.waiting.delete(msg.id);
          if (msg.error) w.err(new Error(`${msg.error.code}: ${msg.error.message}`));
          else w.ok(msg.result);
        } else if (msg.method) {
          this.notes.push(msg);
          for (const changed of this.changes) changed();
          // A permission request: the stand-in never asks, but a request left unanswered would hang the turn.
          if (msg.id !== undefined && msg.method === "session/request_permission") {
            const allow = (msg.params?.options ?? []).find((o: any) => /allow/.test(String(o.kind ?? "")))?.optionId;
            conn.write(`${JSON.stringify({ jsonrpc: "2.0", id: msg.id, result: { outcome: allow ? { outcome: "selected", optionId: allow } : { outcome: "cancelled" } } })}\n`);
          }
        }
      }
    });
    conn.on("close", () => {
      this.markClosed();
    });
  }
  static open(socketPath: string): Promise<Socket> {
    return new Promise((ok, err) => {
      const c = net.createConnection(socketPath);
      c.once("connect", () => ok(new Socket(c)));
      c.once("error", err);
    });
  }
  call(method: string, params: unknown, timeoutMs = 60_000): Promise<any> {
    if (this.closed) return Promise.reject(new Error("the daemon's socket closed"));
    const id = this.next++;
    return new Promise((ok, err) => {
      const timer = setTimeout(() => { this.waiting.delete(id); err(new Error(`${method}: no answer in ${timeoutMs} ms`)); }, timeoutMs);
      this.waiting.set(id, { ok: (v) => { clearTimeout(timer); ok(v); }, err: (e) => { clearTimeout(timer); err(e); } });
      this.conn.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
    });
  }
  /** Wait on socket notifications, not a repeated status read. Register before reading so
   * a change between the read and wait cannot be lost. */
  async waitUntil(read: () => Promise<boolean>, timeoutMs: number): Promise<boolean> {
    const deadline = Date.now() + timeoutMs;
    for (;;) {
      if (this.closed) throw new Error("the daemon's socket closed");
      let wake!: () => void;
      const changed = new Promise<void>(resolve => { wake = resolve; });
      this.changes.add(wake);
      let closeWake!: () => void;
      const closed = new Promise<void>(resolve => { closeWake = resolve; });
      this.closeWaiters.add(closeWake);
      const timers = new Set<ReturnType<typeof setTimeout>>();
      const timeout = (ms: number) => new Promise<"timeout">(resolve => {
        const timer = setTimeout(() => { timers.delete(timer); resolve("timeout"); }, ms);
        timers.add(timer);
      });
      try {
        if (Date.now() >= deadline) return false;
        const first = await Promise.race([
          Promise.resolve().then(read).then(value => ({ kind: "read" as const, value })),
          closed.then(() => ({ kind: "closed" as const })),
          timeout(deadline - Date.now()),
        ]);
        if (first === "timeout") return false;
        if (first.kind === "closed") throw new Error("the daemon's socket closed");
        if (first.value) return Date.now() < deadline;
        const left = deadline - Date.now();
        if (left <= 0) return false;
        const next = await Promise.race([changed.then(() => "changed" as const), closed.then(() => "closed" as const), timeout(left)]);
        if (next === "closed") throw new Error("the daemon's socket closed");
        if (next === "timeout") return false;
      } finally {
        for (const timer of timers) clearTimeout(timer);
        this.changes.delete(wake);
        this.closeWaiters.delete(closeWake);
      }
    }
  }
  close() { this.markClosed(); this.conn.destroy(); }
}

/** The text of every agent_message_chunk and user_message_chunk the socket saw for `session` since `from`. */
function transcript(notes: any[], session: string, from = 0): { user: string[]; agent: string } {
  const user: string[] = [];
  let agent = "";
  for (const n of notes.slice(from)) {
    if (n.method !== "session/update" || n.params?.sessionId !== session) continue;
    const u = n.params.update ?? {};
    const text = typeof u.content?.text === "string" ? u.content.text : "";
    if (u.sessionUpdate === "user_message_chunk") user.push(text);
    if (u.sessionUpdate === "agent_message_chunk") agent += text;
  }
  return { user, agent };
}

// ---------------------------------------------------------------- the journey

class Journey {
  readonly steps: Step[] = [];
  readonly secrets: string[] = [];
  constructor(readonly out: string) {}
  async step<T>(name: string, run: () => Promise<{ value: T; detail: string }>): Promise<T> {
    const t0 = Date.now();
    try {
      const r = await run();
      this.record({ step: name, status: "pass", ms: Date.now() - t0, detail: r.detail });
      return r.value;
    } catch (e) {
      this.record({ step: name, status: "fail", ms: Date.now() - t0, detail: String((e as Error)?.message ?? e) });
      throw e;
    }
  }
  record(s: Step) {
    s.detail = scrub(s.detail, this.secrets).slice(0, 600);
    this.steps.push(s);
    console.log(JSON.stringify(s));
  }
  write(meta: Record<string, string>) {
    writeFileSync(path.join(this.out, "auto-journey.json"), JSON.stringify({ meta, steps: this.steps }, null, 2));
    const rows = this.steps.map((s) => `| ${s.status === "pass" ? "pass" : s.status} | ${s.step} | ${(s.ms / 1000).toFixed(1)} s | ${s.detail.replace(/\|/g, "\\|").replace(/\n/g, " ")} |`);
    writeFileSync(path.join(this.out, "summary.md"), [
      "| | step | time | detail |", "|---|---|---|---|", ...rows, "",
      ...Object.entries(meta).map(([k, v]) => `- ${k}: \`${v}\``), "",
    ].join("\n"));
  }
}

async function main(): Promise<number> {
  const minting = argValue("--mint-token", process.argv);
  if (minting) return mintMode(minting);
  const backend = resolveBackend(argValue("--backend", process.argv) ?? "staging");
  if (backend.name !== "staging") throw new Error(`auto-journey runs against staging only (got ${backend.name})`);
  const email = process.env.CMUX_DOGFOOD_STACK_EMAIL;
  const password = process.env.CMUX_DOGFOOD_STACK_PASSWORD;
  if (!email || !password) throw new Error("set CMUX_DOGFOOD_STACK_EMAIL and CMUX_DOGFOOD_STACK_PASSWORD (the staging agent test account)");
  const cleanupDir = argValue("--cleanup", process.argv);
  if (cleanupDir) return cleanupMode(backend.api, backend.stack, email, password, cleanupDir);
  const cmuxTui = path.resolve(argValue("--cmux", process.argv) ?? "");
  if (!existsSync(cmuxTui)) throw new Error("--cmux PATH: this commit's cmux-tui");
  const out = path.resolve(argValue("--out", process.argv) ?? "auto-journey-out");
  mkdirSync(out, { recursive: true });

  const J = new Journey(out);
  J.secrets.push(password);
  const tag = `aj-${Date.now().toString(36)}`;
  const meta: Record<string, string> = { tag, api: backend.api };
  const owned: { machine?: string; install?: string } = {};
  writeFileSync(path.join(out, "owned.json"), JSON.stringify(owned));
  const keep = () => writeFileSync(path.join(out, "owned.json"), JSON.stringify(owned));
  const api = new Api(backend.api);
  let daemon: ChildProcess | null = null;
  let s4Failed = false;
  let sock: Socket | null = null;
  const store = async (method: string, route: string, body?: unknown, timeoutMs = 30_000) => {
    const r = await http(method, `${backend.api}/v1/auto-sessions${route}`, body, { authorization: `Bearer ${api.bearer}` }, timeoutMs, method === "GET");
    return r;
  };
  const view = async (id: string): Promise<View> => {
    const r = await store("GET", `/${encodeURIComponent(id)}`);
    if (r.status !== 200) throw new Error(`GET /v1/auto-sessions/${id}: HTTP ${r.status} ${short(r.body?.error ?? r.body)}`);
    return r.body.session as View;
  };
  /** The store's own long poll (`/wait`, at most 25 s a call) until `want`, or the budget. */
  const until = async (id: string, what: string, want: (v: View) => boolean, budgetMs = MOVE_BUDGET_MS): Promise<View> => {
    const deadline = Date.now() + budgetMs;
    let v = await view(id);
    while (!want(v)) {
      if (Date.now() > deadline) throw new Error(`${what}: not in ${budgetMs / 1000} s; the store has holder ${v.holder} epoch ${v.epoch} lastSeq ${v.lastSeq} snapshot ${v.snapshot} standby ${v.standby.join(",") || "none"} move ${short(v.move)}`);
      const r = await store("GET", `/${encodeURIComponent(id)}/wait?after=${v.version}&timeoutMs=20000`, undefined, 30_000);
      v = r.status === 200 ? (r.body.session as View) : (await sleep(2000), await view(id));
    }
    return v;
  };
  const events = async (id: string): Promise<Array<{ seq: number; record: any }>> => {
    const all: Array<{ seq: number; record: any }> = [];
    for (let after = 0; ;) {
      const r = await store("GET", `/${encodeURIComponent(id)}/events?after=${after}`);
      if (r.status !== 200) throw new Error(`events: HTTP ${r.status} ${short(r.body?.error ?? r.body)}`);
      all.push(...r.body.events);
      if (!r.body.events.length || r.body.events.at(-1).seq >= r.body.lastSeq) return all;
      after = r.body.events.at(-1).seq;
    }
  };

  try {
    // 1. Sign in, and an install of this run's own for the Mac daemon.
    const s = await J.step("sign in (Stack password, agent test account)", async () => {
      const s = await passwordSignIn(STACK[backend.stack], email, password);
      J.secrets.push(s.access, s.refresh);
      api.bearer = s.access;
      return { value: s, detail: `Stack project ${STACK[backend.stack].project.slice(0, 8)}` };
    });
    void s;
    const installState = await J.step("cli install for the Mac daemon", async () => {
      const user = await api.op("user.ensure", {}, `${tag}-ensure`);
      const pair = (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"])) as CryptoKeyPair;
      const pub = await crypto.subtle.exportKey("jwk", pair.publicKey);
      const inst = await api.op("install.register", { public_jwk: { kty: "EC", crv: "P-256", x: pub.x, y: pub.y }, kind: "cli", name: `auto journey ${tag}`, device_name: "auto journey", platform: "macos" }, `${tag}-install`);
      owned.install = inst.id;
      keep();
      const state: InstallState = { api: backend.api, user: inst.user ?? user.id ?? user.user?.id, install: inst.id, jwk: await crypto.subtle.exportKey("jwk", pair.privateKey), ...(typeof inst.team === "string" ? { team: inst.team } : {}) };
      const t = await mintInstallToken(state);
      J.secrets.push(t.access_token);
      return { value: state, detail: `install ${inst.id} (kind cli); its token mints` };
    });

    // 2. The store.
    await J.step("store answers (GET /v1/auto-sessions)", async () => {
      const r = await store("GET", "?limit=1");
      if (r.status === 404) throw new Error("HTTP 404: the Auto store is retired (cmux#76577 removed AUTO_SESSION_DO and /v1/auto-sessions on 2026-12-08); this journey tests a removed feature, not a staging outage");
      if (r.status !== 200) throw new Error(`HTTP ${r.status} ${short(r.body?.error ?? r.body)}`);
      return { value: null, detail: `${r.body.sessions?.length ?? 0} session(s) on the first page` };
    });

    // 3. A Cloud machine of this run's own, as the owner's Auto machine, with the stand-in harness.
    // Machines and installs that killed or timed-out runs left (each journey's own name only) hold the test team's
    // 300-machine cap: run 45562698608's create got cloud.quota.vm_limit. A sweep error never fails the journey.
    {
      const t0 = Date.now();
      const err = (e: unknown) => String((e as Error)?.message ?? e).slice(0, 300);
      try {
        const rows = await listAllMachines((params) => api.read("cloud.machine.list", params), 20, { partial: true });
        const stale = staleJourneyMachines(rows, Date.now());
        const failed: string[] = [];
        for (const m of stale) {
          console.log(`sweep: deleting ${m.id} "${m.name}" status ${m.status} created ${m.created}`);
          await api.deleteMachine(m.id, `${tag}-sweep-${m.id}`).catch((e) => failed.push(`${m.id}: ${err(e)}`));
        }
        const v = await api.read("install.list", {}).catch(() => null);
        const installs = staleJourneyInstalls(Array.isArray(v?.installs) ? v.installs : [], Date.now());
        let revoked = 0;
        for (const id of installs) await api.op("install.revoke", { install: id }, `${tag}-sweep-install-${id}`).then(() => revoked++, (e) => failed.push(`${id}: ${err(e)}`));
        J.record({ step: "sweep leaked journey machines and installs", status: failed.length ? "skip" : "pass", ms: Date.now() - t0, detail: `${stale.length} of ${rows.length} machines leaked, ${revoked} of ${installs.length} installs revoked${failed.length ? `; failed ${failed.join("; ")}` : ""}` });
      } catch (e) {
        J.record({ step: "sweep leaked journey machines and installs", status: "skip", ms: Date.now() - t0, detail: `list failed: ${err(e)}` });
      }
    }
    const machine = await J.step("Cloud machine for this run (create, running)", async () => {
      const name = `auto journey ${tag}`;
      const v = await api.op("cloud.machine.create", { name, size: CHAT_START_SIZE }, `${tag}-create`).catch(async (e) => {
        // A create that errored or timed out may still have made the machine: find it by this run's name so cleanup deletes it.
        const rows = await listAllMachines((params) => api.read("cloud.machine.list", params)).catch(() => []);
        const made = rows.find((r: any) => r?.name === name && r.status !== "deleted" && r.status !== "deleting");
        if (made) { owned.machine = String(made.id ?? made.machine_id); keep(); }
        throw e;
      });
      owned.machine = v.machine.id as string;
      keep();
      const m = await waitRunning(api, owned.machine, 300_000);
      return { value: owned.machine, detail: `${owned.machine} running, daemon ${m.image?.daemon_version ?? "?"}` };
    });
    meta.machine = machine;
    await J.step("the run's machine is the owner's Auto machine (/v1/auto-sessions/machine)", async () => {
      let r = await store("GET", "/machine");
      if (r.status !== 200) throw new Error(`GET: HTTP ${r.status} ${short(r.body?.error ?? r.body)}`);
      if (r.body.machine !== machine) {
        const put = await store("PUT", "/machine", { team: r.body.team, machine });
        if (put.status !== 200) throw new Error(`PUT {team ${r.body.team}, machine ${machine}}: HTTP ${put.status} ${short(put.body?.error ?? put.body)}`);
        r = await store("GET", "/machine");
      }
      if (r.body.machine !== machine) throw new Error(`the store picks ${r.body.machine}, not ${machine}`);
      meta.team = String(r.body.team);
      return { value: null, detail: `team ${r.body.team}, machine ${machine}` };
    });
    const exec = directExec(api, machine, J);
    /** The guest daemon's last words about importing a chat (auto_session/import), for a failure's message. */
    const importLines = async (): Promise<string> => {
      const r = await exec(`${GUEST}{ sudo -n journalctl -u acpmux.service --since '15 min ago' --no-pager -o cat 2>/dev/null; tail -n 2000 "$HOME"/.acpmux/daemon.log "$HOME"/.cmux/acpmux/daemon.log 2>/dev/null; } | grep -iE 'auto.session|import|mirror|folder' | tail -n 8 | cut -c1-300`, 60_000).catch((e: unknown) => ({ stdout: `unread: ${String(e)}`, stderr: "" }));
      return r.stdout.trim().split("\n").join(" / ").slice(-1500) || "no import lines";
    };
    /** The guest daemon's last words about running a turn (harness, cli-agent, a failed turn), for a failure's message:
     * on 11-29 (run 46277684701) the turn ended `status: failed` and the message kept only the record's tail, not why. */
    const turnLines = async (): Promise<string> => {
      const r = await exec(`${GUEST}{ journalctl -u acpmux.service --since '15 min ago' --no-pager -o cat 2>/dev/null; tail -n 4000 "$HOME"/.acpmux/daemon.log "$HOME"/.cmux/acpmux/daemon.log 2>/dev/null; } | grep -iE 'harness|${HARNESS}|cli.agent|turn|prompt|spawn|error|fail' | tail -n 12 | cut -c1-300`, 60_000).catch((e: unknown) => ({ stdout: `unread: ${String(e)}`, stderr: "" }));
      return r.stdout.trim().split("\n").join(" / ").slice(-2500) || "no turn lines";
    };
    await J.step("stand-in harness on the machine", async () => {
      const scriptRel = ".cmux/auto-journey-agent.sh";
      const script = guestScript(scriptRel);
      const cmd = `${GUEST}set -e; mkdir -p "$HOME/.cmux"; cat > "${script}" <<'AJ_AGENT'\n${agentScript("vm")}AJ_AGENT\nchmod 755 "${script}"; ` +
        writeGuestHarnessProfile(HARNESS, scriptRel) +
        `"$c" acp daemon reload >/dev/null 2>&1 || true; "$c" --version 2>/dev/null | head -1; echo "@@ok"`;
      const r = await exec(cmd, 120_000);
      if (!/@@ok/.test(r.stdout)) throw new Error(`exit ${r.code}: ${(r.stdout + r.stderr).slice(-400)}`);
      return { value: null, detail: `${HARNESS} profile written; guest ${r.stdout.replace("@@ok", "").trim().slice(0, 120)}` };
    });

    // 4. The Mac daemon: a fresh HOME, AutoCloud on, the stand-in harness, the install's sign-in.
    const home = path.join(out, "home");
    // The daemon refuses a state directory under a writable, non-sticky ancestor (the runner's _temp is one), so the
    // socket lives in its own 0700 folder under /tmp, which is sticky.
    const socketPath = path.join(mkdtempSync(path.join("/tmp", "aj-")), "d.sock");
    const env: Record<string, string> = { ...(process.env as Record<string, string>) };
    for (const k of ["CMUX_DOGFOOD_STACK_EMAIL", "CMUX_DOGFOOD_STACK_PASSWORD"]) delete env[k];
    const work = path.join(home, "work");
    await J.step("Mac daemon (cloud.autoCloud on, this run's HOME)", async () => {
      mkdirSync(path.join(home, ".config", NEXT_DIR, "harnesses"), { recursive: true });
      const settings = path.join(home, ".config", "cmux", "cmux-next.json");
      // The settings folder is not the profile folder on macOS (`cmux` vs `cmux-next`), so make it on its own.
      mkdirSync(path.dirname(settings), { recursive: true });
      // AutoCloud is behind the labs.autoCloud flag (#74266, off by default): this run's daemon opts in, as the
      // acpmux auto_journey tests do with CMUX_LABS_AUTOCLOUD=1.
      writeFileSync(settings, JSON.stringify({ labs: { autoCloud: true }, cloud: { autoCloud: true } }, null, 2));
      const script = path.join(home, "auto-journey-agent.sh");
      writeFileSync(script, agentScript("mac"));
      chmodSync(script, 0o755);
      writeFileSync(path.join(home, ".config", NEXT_DIR, "harnesses", `${HARNESS}.toml`), harnessProfile(cmuxTui, script));
      const state = path.join(out, "install-state.json");
      writeFileSync(state, JSON.stringify(installState), { mode: 0o600 });
      const stub = path.join(home, "bin", "cmux");
      mkdirSync(path.dirname(stub), { recursive: true });
      writeFileSync(stub, `#!/bin/sh\n# The app's \`cmux --json auth token\`, for this run's install.\n[ "$1 $2 $3" = "--json auth token" ] || exit 2\nexec ${shq(process.execPath)} ${shq(fileURLToPath(import.meta.url))} --mint-token ${shq(state)}\n`);
      chmodSync(stub, 0o755);
      Object.assign(env, { HOME: home, CMUX_BIN: stub, CMUX_NEXT_CONFIG_FILE: settings, ACPMUX_SOCKET: socketPath, PATH: `${path.dirname(stub)}:${env.PATH ?? "/usr/bin:/bin"}` });
      delete env.ACPMUX_HOME;
      const log = path.join(out, "daemon.log");
      writeFileSync(log, "");
      const fd = (await import("node:fs")).openSync(log, "a");
      daemon = spawn(cmuxTui, ["acp", "daemon", "run"], { env, stdio: ["ignore", fd, fd], detached: false });
      const deadline = Date.now() + 120_000;
      while (!existsSync(socketPath)) {
        if (daemon.exitCode !== null) throw new Error(`the daemon exited ${daemon.exitCode}: ${readFileSync(log, "utf8").slice(-400)}`);
        if (Date.now() > deadline) throw new Error(`no socket at ${socketPath} in 120 s`);
        await sleep(250);
      }
      sock = await Socket.open(socketPath);
      await sock.call("initialize", { protocolVersion: 1, clientCapabilities: {} });
      return { value: null, detail: `pid ${daemon.pid}, socket up` };
    });
    const S = sock as unknown as Socket;

    // 5. A chat on the Mac with Auto on, a turn answered here, copied to the store.
    const id = await J.step("chat on the Mac with Auto on", async () => {
      const git = (args: string[], cwd = work) => {
        const r = Bun.spawnSync(["git", "-c", "user.name=Auto Journey", "-c", "user.email=auto-journey@example.com", "-c", "commit.gpgsign=false", ...args], { cwd, env });
        if (r.exitCode !== 0) throw new Error(`git ${args.join(" ")}: ${r.stderr.toString().slice(-300)}`);
        return r.stdout.toString().trim();
      };
      git(["clone", "--quiet", "--depth", "5", "https://github.com/octocat/Hello-World.git", work], home);
      writeFileSync(path.join(work, "local.txt"), "a local commit\n");
      git(["add", "local.txt"]);
      git(["commit", "--quiet", "-m", "auto journey local commit"]);
      writeFileSync(path.join(work, "uncommitted.txt"), "uncommitted on the Mac\n");
      meta.mac_head = git(["rev-parse", "HEAD"]);
      const created = await S.call("session/new", { cwd: work, mcpServers: [], _meta: { acpmux: { harness: HARNESS, policy: "approve-all" } } }).catch((e: unknown) => {
        // The daemon's own words about the profile folder, so a refused harness names its cause.
        const harnessLines = readFileSync(path.join(out, "daemon.log"), "utf8").split("\n").filter((l) => /harness|profile/i.test(l)).slice(-6).join(" / ").slice(0, 700);
        const folder = path.join(home, ".config", NEXT_DIR, "harnesses");
        throw new Error(`${e instanceof Error ? e.message : String(e)}; ${folder}: [${existsSync(folder) ? readdirSync(folder).join(",") : "missing"}]; daemon log: ${harnessLines || "no harness lines"}`);
      });
      const sid = String(created.sessionId);
      const set = await S.call("_acpmux/auto_session/set", { sessionId: sid, auto: true });
      if (set?.autoSession?.auto !== true) throw new Error(`Auto did not go on: ${short(set)}`);
      return { value: sid, detail: `${sid}; row ${short(set.autoSession)}` };
    });
    meta.chat = id;
    const device = await J.step("the store holds it as this Mac (device:<id>, a snapshot)", async () => {
      const v = await until(id, "registered and copied", (v) => v.holder.startsWith("device:") && v.snapshot >= 1);
      return { value: v.holder, detail: `holder ${v.holder} epoch ${v.epoch} snapshot ${v.snapshot}` };
    });
    meta.device = device;
    await J.step("a turn on the Mac", async () => {
      const mark = S.notes.length;
      const r = await S.call("session/prompt", { sessionId: id, prompt: [{ type: "text", text: "mac-1" }] }, TURN_BUDGET_MS);
      const t = transcript(S.notes, id, mark);
      if (!/side=mac prompt=mac-1/.test(t.agent)) throw new Error(`the reply was not the Mac's: ${short(t.agent)} (stop ${r?.stopReason})`);
      const v = await until(id, "the turn's copy reaches the store", (v) => v.holder === device && v.lastSeq > 0, TURN_BUDGET_MS);
      return { value: null, detail: `answered side=mac; store lastSeq ${v.lastSeq}` };
    });

    // 5b. Opt-in: the Mac stops with no move, before any explicit move, so a red move leg does not hide it.
    if (SLEEP_TRIES > 0) {
      const { sleepTries } = await import("./auto-journey-sleep.ts");
      const r = await sleepTries({ id, device, machine, work, tag, ranFile: RAN_FILE, out, daemon: daemon as unknown as ChildProcess, sock: S, store, view, until, events, record: (s) => J.record(s), sleep }, SLEEP_TRIES);
      Object.assign(meta, r.summary);
      if (r.rows.some((x) => !x.ok)) s4Failed = true;
    }

    // 6. To the Cloud, and a turn there.
    await J.step(MOVE_VIA === "chat" ? "move to the Cloud (cmux chat move --on cloud: _acpmux/chat_move)" : "move to the Cloud (POST move {to: cloud})", async () => {
      if (MOVE_VIA === "chat") {
        // Leo, 2026-12-01 (ask-9337ad71cb): "i supposed a hard move to cloud is doable".
        const r = await S.call("_acpmux/chat_move", { sessionId: id, on: "cloud", reason: "auto-journey" }, MOVE_BUDGET_MS);
        if (!["moved", "moving"].includes(r?.status)) throw new Error(`chat_move answered ${short(r)}`);
        return { value: null, detail: `${r.status} ${r.from}->${r.to}; row ${short(r.autoSession)}` };
      }
      const r = await store("POST", `/${encodeURIComponent(id)}/move`, { to: "cloud" });
      if (r.status !== 200) throw new Error(`HTTP ${r.status} ${short(r.body?.error ?? r.body)}`);
      return { value: null, detail: `wish ${short(r.body.session?.move)} keepInCloud ${r.body.session?.keepInCloud}` };
    });
    const inCloud = await J.step("holder becomes vm:<machine>", async () => {
      const v = await until(id, "the chat moves to the Cloud", (v) => v.holder === `vm:${machine}`);
      if (!v.standby.includes(device)) console.log(`note: the Mac is not listed standby yet (${v.standby.join(",") || "none"})`);
      return { value: v, detail: `holder ${v.holder} epoch ${v.epoch} standby ${v.standby.join(",") || "none"}` };
    });
    // S4 (the slice's phone step): the Mac asleep, the phone reads and sends to the chat on the machine. It runs here,
    // before the folder check, so its numbers come in even when a later step fails; a failure still fails the run.
    await J.step(`S4: the phone reads and sends ${S4_SENDS} messages with the Mac asleep`, async () => {
      const mac = daemon as ChildProcess | null;
      if (!mac?.pid || mac.exitCode !== null) throw new Error("the Mac daemon is not running, so it cannot be put to sleep");
      process.kill(mac.pid, "SIGSTOP");
      let r: S4Result;
      try {
        r = await phoneSends({
          store, now: () => performance.now(), sleep,
          ranOnMachine: async () => {
            const got = await exec(`${GUEST}cat "$HOME/Projects/auto/${id}/${RAN_FILE}" 2>/dev/null; echo "@@done"`, 60_000);
            if (!/@@done/.test(got.stdout)) throw new Error(`reading the machine's ${RAN_FILE}: exit ${got.code}`);
            return got.stdout;
          },
        }, id, machine, tag, S4_SENDS);
      } finally {
        process.kill(mac.pid, "SIGCONT");
      }
      writeFileSync(path.join(out, "s4.json"), JSON.stringify(r, null, 2));
      for (const [k, l] of [["post", r.post], ["ack", r.ack], ["vm_answer", r.turn]] as const) if (l) meta[`s4_${k}_ms`] = `p50 ${l.p50} p99 ${l.p99} max ${l.max} n ${r.n}`;
      meta.s4_read_ms = String(Math.round(r.readMs));
      if (!r.ok) throw new Error(s4Detail(r));
      return { value: null, detail: s4Detail(r) };
    }).catch(() => { s4Failed = true; });
    // The store moves the holder at once (`assign`, leaseExpiresAt 0); the machine lays the folder out after that (git
    // init, fetch the base, the bundle, the patch: import/folder.rs) and acks the assignment only once the import is
    // done (holder/machine.rs `ImportDone` -> AckAssignment), which is when the store first gives it a lease. A folder
    // that merely exists may be mid-layout (an unborn HEAD, no files yet), so the check waits on that ack, not on the folder.
    await J.step("the machine takes the chat in (assignment acked, a lease)", async () => {
      const v = await until(id, "the machine acks its import", (v) => v.epoch !== inCloud.epoch || (v.leaseExpiresAt ?? 0) > 0, TURN_BUDGET_MS).catch(async (e: unknown) => {
        throw new Error(`${e instanceof Error ? e.message : String(e)}; the machine's import: ${await importLines()}`);
      });
      if (v.epoch !== inCloud.epoch || v.holder !== `vm:${machine}`) throw new Error(`the chat left the machine before its import was acked: holder ${v.holder} epoch ${v.epoch}`);
      return { value: null, detail: `holder ${v.holder} epoch ${v.epoch} lease to ${new Date(v.leaseExpiresAt ?? 0).toISOString()}` };
    });
    await J.step("the machine's folder has the Mac's commit and uncommitted work", async () => {
      const r = await exec(`${GUEST}d="$HOME/Projects/auto/${id}"; [ -d "$d" ] || { echo "@@missing"; exit 0; }; git -C "$d" rev-parse HEAD; cat "$d/local.txt" "$d/uncommitted.txt" "$d/${RAN_FILE}" 2>&1; echo "@@done"`, 60_000);
      const o = r.stdout;
      if (!/@@done/.test(o)) throw new Error(`no folder for the chat on the machine after its import was acked: ${(o + r.stderr).slice(-300)}; the machine's import: ${await importLines()}`);
      for (const want of [meta.mac_head, "a local commit", "uncommitted on the Mac", "side=mac prompt=mac-1"]) if (!o.includes(want)) throw new Error(`the machine's folder lacks ${JSON.stringify(want)}: ${o.slice(-400)}; the machine's import: ${await importLines()}`);
      return { value: null, detail: `~/Projects/auto/${id} at ${meta.mac_head.slice(0, 12)} with the uncommitted file and the Mac's line` };
    });
    await J.step("the chat runs on the machine (inbox message answered side=vm)", async () => {
      const posted = await store("POST", `/${encodeURIComponent(id)}/inbox`, { id: `${tag}-cloud-1`, text: "cloud-1" });
      if (posted.status !== 200) throw new Error(`inbox: HTTP ${posted.status} ${short(posted.body?.error ?? posted.body)}`);
      const deadline = Date.now() + TURN_BUDGET_MS;
      for (;;) {
        const all = await events(id);
        const text = all.filter((e) => e.seq > inCloud.lastSeq).map((e) => JSON.stringify(e.record)).join("\n");
        if (/side=vm prompt=cloud-1/.test(text) && /turn_result/.test(text)) {
          if (/side=mac prompt=cloud-1/.test(text)) throw new Error("the Mac answered the Cloud's message too");
          const v = await view(id);
          if (v.holder !== `vm:${machine}`) throw new Error(`holder moved during the turn: ${v.holder}`);
          return { value: null, detail: `delivery ${posted.body.state}; answered side=vm through seq ${all.at(-1)?.seq}` };
        }
        if (Date.now() > deadline) throw new Error(`no side=vm answer in the store's events after seq ${inCloud.lastSeq}: ${turnFailure(all.filter((e) => e.seq > inCloud.lastSeq))}; the machine's turn: ${await turnLines()}`);
        await sleep(3000);
      }
    });
    // The hard move's proof (ask-9337ad71cb): the moved chat keeps its history, its Cloud turn ran on another host than
    // this runner, and a shell on the chat's machine (the Cloud API's exec: no app here to open a terminal tab) is that host.
    await J.step("history kept on the Cloud (the Mac's turn in the chat's events)", async () => {
      const text = (await events(id)).map((e) => JSON.stringify(e.record)).join("\n");
      if (!/side=mac prompt=mac-1/.test(text)) throw new Error(`the chat's events lack the Mac's turn: ${text.slice(-400)}`);
      return { value: null, detail: "mac-1 and its side=mac reply are in the chat's events" };
    });
    await J.step("the Cloud turn ran on the machine (hostname), and a shell there is the same host", async () => {
      const text = (await events(id)).map((e) => JSON.stringify(e.record)).join("\n");
      const hosts = [...text.matchAll(/side=vm prompt=cloud-1 host=([A-Za-z0-9][A-Za-z0-9._-]*)/g)].map((m) => m[1].split(".")[0].toLowerCase());
      const agentHost = hosts.at(-1) ?? "";
      const runner = os.hostname().split(".")[0].toLowerCase();
      if (!agentHost) throw new Error(`the Cloud turn's reply carries no host=: ${text.slice(-400)}`);
      if (agentHost === runner) throw new Error(`the Cloud turn ran on this runner (${runner})`);
      const r = await exec(`hostname -s 2>/dev/null || hostname; echo "@@done"`, 60_000);
      const shell = r.stdout.split("\n")[0].trim().split(".")[0].toLowerCase();
      if (shell !== agentHost) throw new Error(`a shell on machine ${machine} is ${shell || "?"}, the agent ran on ${agentHost}`);
      meta.cloud_host = agentHost;
      return { value: null, detail: `agent ${agentHost}, shell on ${machine} ${shell}, runner ${runner}` };
    });

    // 7. Back home.
    await J.step("move back (POST move {to: local, device})", async () => {
      await until(id, "the Mac stands by", (v) => v.standby.includes(device), TURN_BUDGET_MS);
      const r = await store("POST", `/${encodeURIComponent(id)}/move`, { to: "local", device });
      if (r.status !== 200) throw new Error(`HTTP ${r.status} ${short(r.body?.error ?? r.body)}`);
      return { value: null, detail: `wish ${short(r.body.session?.move)}` };
    });
    await J.step("holder becomes device:<id>", async () => {
      const v = await until(id, "the chat comes home", (v) => v.holder === device && v.epoch > inCloud.epoch);
      return { value: null, detail: `holder ${v.holder} epoch ${v.epoch}` };
    });
    await J.step("files intact on the Mac", async () => {
      const deadline = Date.now() + TURN_BUDGET_MS;
      for (;;) {
        const ran = existsSync(path.join(work, RAN_FILE)) ? readFileSync(path.join(work, RAN_FILE), "utf8") : "";
        if (ran.includes("side=vm prompt=cloud-1")) {
          for (const f of ["local.txt", "uncommitted.txt"]) if (!existsSync(path.join(work, f))) throw new Error(`${f} is gone from the Mac's folder`);
          if (!ran.includes("side=mac prompt=mac-1")) throw new Error(`the Mac's own line is gone: ${ran}`);
          return { value: null, detail: `${RAN_FILE} has the Mac's line and the machine's; local.txt and uncommitted.txt kept` };
        }
        if (Date.now() > deadline) throw new Error(`the machine's change never reached the Mac's folder: ${JSON.stringify(ran)}`);
        await sleep(3000);
      }
    });
    await J.step("transcript intact on the Mac (session/load)", async () => {
      const mark = S.notes.length;
      await S.call("session/load", { sessionId: id, cwd: work, mcpServers: [] }, 60_000);
      await sleep(1000);
      const t = transcript(S.notes, id, mark);
      const prompts = t.user.join("\n");
      for (const p of ["mac-1", "cloud-1"]) {
        const n = prompts.split(p).length - 1;
        if (n !== 1) throw new Error(`prompt ${p} appears ${n} times in the Mac's transcript: ${short(t.user)}`);
      }
      if (!/side=vm prompt=cloud-1/.test(t.agent) || !/side=mac prompt=mac-1/.test(t.agent)) throw new Error(`the replies are not both there: ${short(t.agent)}`);
      return { value: null, detail: "mac-1 and cloud-1 once each, with their side=mac and side=vm replies" };
    });
    await J.step("the next turn runs on the Mac", async () => {
      const mark = S.notes.length;
      await S.call("session/prompt", { sessionId: id, prompt: [{ type: "text", text: "home-1" }] }, TURN_BUDGET_MS);
      const t = transcript(S.notes, id, mark);
      if (!/side=mac prompt=home-1/.test(t.agent)) throw new Error(`the reply was not the Mac's: ${short(t.agent)}`);
      const v = await view(id);
      if (v.holder !== device) throw new Error(`holder ${v.holder}`);
      return { value: null, detail: `answered side=mac; holder ${v.holder} epoch ${v.epoch}` };
    });
    return s4Failed ? 1 : 0;
  } catch (e) {
    console.error(scrub(String((e as Error)?.stack ?? e), J.secrets));
    return 1;
  } finally {
    J.write(meta);
    const sk = sock as Socket | null;
    sk?.close();
    const d = daemon as ChildProcess | null;
    if (d && d.exitCode === null) d.kill("SIGTERM");
    await cleanup(api, owned, tag, (s) => J.record(s));
    J.write(meta);
  }
}

/** Removes the run's machine and revokes its install; each part records its own outcome. */
async function cleanup(api: Api, owned: { machine?: string; install?: string }, tag: string, record: (s: Step) => void) {
  if (owned.machine) {
    const t0 = Date.now();
    await api.deleteMachine(owned.machine, `${tag}-delete`).then(
      () => record({ step: "delete the run's machine", status: "pass", ms: Date.now() - t0, detail: owned.machine! }),
      (e) => record({ step: "delete the run's machine", status: "fail", ms: Date.now() - t0, detail: `${owned.machine}: ${String((e as Error)?.message ?? e)}` }));
  }
  if (owned.install) {
    const t0 = Date.now();
    await api.op("install.revoke", { install: owned.install }, `${tag}-install-revoke`).then(
      () => record({ step: "revoke the run's install", status: "pass", ms: Date.now() - t0, detail: owned.install! }),
      (e) => record({ step: "revoke the run's install", status: "skip", ms: Date.now() - t0, detail: String((e as Error)?.message ?? e) }));
  }
}

/** `--cleanup DIR`: the always() step's second try at what OUT/owned.json names. */
async function cleanupMode(apiOrigin: string, stack: "dev" | "prod", email: string, password: string, dir: string): Promise<number> {
  const file = path.join(dir, "owned.json");
  if (!existsSync(file)) { console.log("no owned.json: the run made nothing"); return 0; }
  const owned = JSON.parse(readFileSync(file, "utf8")) as { machine?: string; install?: string };
  if (!owned.machine && !owned.install) { console.log("the run made nothing"); return 0; }
  const api = new Api(apiOrigin);
  api.bearer = (await passwordSignIn(STACK[stack], email, password)).access;
  if (owned.machine) {
    const m = await api.read("cloud.machine.get", { machine: owned.machine }).catch(() => null);
    if (!m) owned.machine = undefined;
  }
  await cleanup(api, owned, `aj-cleanup-${Date.now().toString(36)}`, (s) => console.log(JSON.stringify(s)));
  return 0;
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) process.exit(await main());
