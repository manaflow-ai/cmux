#!/usr/bin/env bun
/**
 * The person's break-glass verbs (cmux-tui cli/breakglass.rs, cmux#68195) on staging, each run as a person types it:
 * `--dry-run` first, then for real with `--yes`, through this run's own daemon, and read back.
 *
 *   1. sign in (the staging agent test account), a `cli` install of this run's own for the daemon, and a sweep of
 *      this check's machines older than 3 h;
 *   2. a machine of this run's own, `cmux-test-bg-<run>` (2 vCPU, 4 GiB), running;
 *   3. this run's daemon (`cmux-tui acp daemon run`, a fresh HOME, the install's sign-in);
 *   4. `cloud.usage.current` before;
 *   5. `vm pin NAME --size 4x8`: dry-run (nothing changes), then for real: the machine is kept and 4 vCPU / 8 GiB;
 *   6. `vm keep-warm NAME --for 30m`: dry-run, then for real: idle_seconds 1800;
 *   7. `vm stop --all`: dry-run; for real only when this run's machine is the account's one running machine (the
 *      test account is shared: pausing other runs' machines would break their checks), and then it is paused;
 *   8. `move --all --to here`: dry-run, then for real (no Cloud chats on this daemon: it hands off as before);
 *   9. `cloud.usage.current` after, and the audit rows (cmux-platform#2815) where a read serves them;
 *  10. finally: `vm pin NAME --off`, delete the machine, revoke the install.
 *
 * Writes OUT/breakglass.json (steps, each verb's output) and OUT/summary.md; never a token.
 *
 * Usage: bun scripts/cmux-next/breakglass-staging.ts --cmux PATH [--backend staging] [--out DIR] [--run ID]
 * Env: CMUX_DOGFOOD_STACK_EMAIL, CMUX_DOGFOOD_STACK_PASSWORD.
 */
import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { mintInstallToken, type InstallState } from "./auto-journey.ts";
import { Api, CHAT_START_SIZE, STACK, listAllMachines, passwordSignIn, resolveBackend, scrub, sleep, waitRunning } from "./cloud-journey.ts";

const PREFIX = "cmux-test-bg-";
const SWEEP_AFTER_MS = 3 * 60 * 60 * 1000;
const arg = (name: string): string | undefined => {
  const i = process.argv.indexOf(name);
  return i >= 0 ? process.argv[i + 1] : undefined;
};
const shq = (s: string) => `'${s.replace(/'/g, `'\\''`)}'`;
const short = (v: unknown, n = 400) => JSON.stringify(v ?? null).slice(0, n);

type Row = { step: string; status: "pass" | "fail" | "skip"; ms: number; detail: string; out?: unknown };

async function main(): Promise<number> {
  const cmuxTui = path.resolve(arg("--cmux") ?? "");
  if (!existsSync(cmuxTui)) throw new Error("--cmux PATH: the cmux-tui built from the commit under test");
  const backend = resolveBackend(arg("--backend") ?? "staging");
  const out = path.resolve(arg("--out") ?? "breakglass-out");
  const run = arg("--run") ?? Date.now().toString(36);
  const tag = `bg-${run}`;
  const name = `${PREFIX}${run}`;
  mkdirSync(out, { recursive: true });
  const email = process.env.CMUX_DOGFOOD_STACK_EMAIL;
  const password = process.env.CMUX_DOGFOOD_STACK_PASSWORD;
  if (!email || !password) throw new Error("set CMUX_DOGFOOD_STACK_EMAIL and CMUX_DOGFOOD_STACK_PASSWORD (the staging agent test account)");

  const rows: Row[] = [];
  const secrets: string[] = [];
  const flush = () => {
    const safe = (s: string) => scrub(s, secrets);
    writeFileSync(path.join(out, "breakglass.json"), safe(JSON.stringify({ backend: backend.name, machine: name, rows }, null, 2)));
    const lines = [`## Break-glass verbs on ${backend.name}`, "", "| step | status | ms | detail |", "|---|---|---|---|"];
    for (const r of rows) lines.push(`| ${r.step} | ${r.status} | ${r.ms} | ${r.detail.replace(/\|/g, "\\|").replace(/\n/g, " ")} |`);
    writeFileSync(path.join(out, "summary.md"), safe(lines.join("\n") + "\n"));
  };
  const step = async <T>(label: string, f: () => Promise<{ value: T; detail: string; out?: unknown; status?: Row["status"] }>): Promise<T> => {
    const t0 = Date.now();
    try {
      const r = await f();
      rows.push({ step: label, status: r.status ?? "pass", ms: Date.now() - t0, detail: r.detail, ...(r.out === undefined ? {} : { out: r.out }) });
      console.log(`${r.status ?? "pass"} ${label}: ${r.detail}`);
      return r.value;
    } catch (e) {
      const detail = String((e as Error)?.message ?? e).slice(0, 1500);
      rows.push({ step: label, status: "fail", ms: Date.now() - t0, detail });
      console.log(`fail ${label}: ${detail}`);
      throw e;
    } finally {
      flush();
    }
  };

  const api = new Api(backend.api);
  let machine: string | undefined;
  let install: string | undefined;
  let daemon: ChildProcess | null = null;
  let server: ChildProcess | null = null;
  let failed = false;
  try {
    await step("sign in (agent test account)", async () => {
      const s = await passwordSignIn(STACK[backend.stack], email, password);
      secrets.push(s.access, s.refresh);
      api.bearer = s.access;
      return { value: null, detail: `Stack project ${STACK[backend.stack].project.slice(0, 8)}` };
    });
    const state = await step("cli install for this run's daemon", async () => {
      const user = await api.op("user.ensure", {}, `${tag}-ensure`);
      const pair = (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"])) as CryptoKeyPair;
      const pub = await crypto.subtle.exportKey("jwk", pair.publicKey);
      const inst = await api.op("install.register", { public_jwk: { kty: "EC", crv: "P-256", x: pub.x, y: pub.y }, kind: "cli", name: `breakglass ${tag}`, device_name: "breakglass staging", platform: "linux" }, `${tag}-install`);
      install = inst.id;
      const st: InstallState = { api: backend.api, user: inst.user ?? user.id ?? user.user?.id, install: inst.id, jwk: await crypto.subtle.exportKey("jwk", pair.privateKey), ...(typeof inst.team === "string" ? { team: inst.team } : {}) };
      const t = await mintInstallToken(st);
      secrets.push(t.access_token);
      return { value: st, detail: `install ${inst.id}` };
    });
    await step("sweep this check's machines older than 3 h", async () => {
      const all = await listAllMachines((p) => api.read("cloud.machine.list", p), 20, { partial: true });
      const stale = all.filter((m: any) => String(m?.name ?? "").startsWith(PREFIX) && m.status !== "deleted" && m.status !== "deleting" && Date.now() - Date.parse(m.created ?? m.created_at ?? "") > SWEEP_AFTER_MS);
      for (const m of stale) await api.deleteMachine(String(m.id), `${tag}-sweep-${m.id}`).catch(() => undefined);
      return { value: null, detail: `${stale.length} of ${all.length} swept` };
    });
    machine = await step("machine of this run's own (create, running)", async () => {
      const v = await api.op("cloud.machine.create", { name, size: CHAT_START_SIZE }, `${tag}-create`);
      const id = String(v.machine.id);
      machine = id;
      await waitRunning(api, id, 300_000);
      return { value: id, detail: `${name} = ${id}, ${CHAT_START_SIZE.cpu} vCPU ${CHAT_START_SIZE.memory_mb / 1024} GiB` };
    });

    // The daemon, as auto-journey.ts starts the Mac's: a fresh HOME and the install's sign-in through a `cmux` stub.
    const home = path.join(out, "home");
    const socketPath = path.join(os.tmpdir(), `bg-${process.pid}.sock`);
    const stateFile = path.join(out, "install-state.json");
    const env: Record<string, string> = { ...(process.env as Record<string, string>) };
    for (const k of ["CMUX_DOGFOOD_STACK_EMAIL", "CMUX_DOGFOOD_STACK_PASSWORD"]) delete env[k];
    await step("this run's daemon", async () => {
      mkdirSync(path.join(home, "bin"), { recursive: true });
      writeFileSync(stateFile, JSON.stringify(state), { mode: 0o600 });
      const journey = path.join(path.dirname(fileURLToPath(import.meta.url)), "auto-journey.ts");
      const stub = path.join(home, "bin", "cmux");
      writeFileSync(stub, `#!/bin/sh\n[ "$1 $2 $3" = "--json auth token" ] || exit 2\nexec ${shq(process.execPath)} ${shq(journey)} --mint-token ${shq(stateFile)}\n`);
      chmodSync(stub, 0o755);
      Object.assign(env, { HOME: home, CMUX_BIN: stub, ACPMUX_SOCKET: socketPath, PATH: `${path.dirname(stub)}:${env.PATH ?? "/usr/bin:/bin"}` });
      delete env.ACPMUX_HOME;
      const log = path.join(out, "daemon.log");
      writeFileSync(log, "");
      const fd = (await import("node:fs")).openSync(log, "a");
      daemon = spawn(cmuxTui, ["acp", "daemon", "run"], { env, stdio: ["ignore", fd, fd] });
      const until = Date.now() + 120_000;
      while (!existsSync(socketPath)) {
        if (daemon.exitCode !== null) throw new Error(`the daemon exited ${daemon.exitCode}: ${readFileSync(log, "utf8").slice(-400)}`);
        if (Date.now() > until) throw new Error(`no socket at ${socketPath} in 120 s`);
        await sleep(250);
      }
      return { value: null, detail: `pid ${daemon.pid}` };
    });
    // The verbs' ops go to the session owner's socket (cli/wire/socket.rs), not the ACP socket: start this run's
    // owner as the app does (`server start` runs it in the foreground) and name its session on every verb.
    const session = `bg${process.pid}`;
    await step("this run's session owner", async () => {
      const log = path.join(out, "server.log");
      writeFileSync(log, "");
      const fd = (await import("node:fs")).openSync(log, "a");
      server = spawn(cmuxTui, ["--session", session, "server", "start"], { env, stdio: ["ignore", fd, fd] });
      const until = Date.now() + 120_000;
      for (;;) {
        if (server.exitCode !== null) throw new Error(`the owner exited ${server.exitCode}: ${readFileSync(log, "utf8").slice(-400)}`);
        const r = spawnSync(cmuxTui, ["--session", session, "--json", "server", "status"], { env, encoding: "utf8", timeout: 20_000 });
        try {
          const st = JSON.parse((r.stdout ?? "").trim().split("\n").filter(Boolean).at(-1) ?? "{}");
          if (st.status === "running") return { value: null, detail: `session ${session}, pid ${st.pid}` };
        } catch {}
        if (Date.now() > until) throw new Error(`the owner was not running in 120 s: ${readFileSync(log, "utf8").slice(-400)}`);
        await sleep(500);
      }
    });

    /** One verb as a person types it, with --json: exit code, stdout, the stderr tail. */
    const cli = (args: string[]) => {
      const r = spawnSync(cmuxTui, ["--session", session, "--json", ...args], { env, encoding: "utf8", timeout: 240_000 });
      let json: unknown = null;
      try {
        json = JSON.parse((r.stdout ?? "").trim().split("\n").filter(Boolean).at(-1) ?? "");
      } catch {
        json = (r.stdout ?? "").trim().slice(-1500);
      }
      return { exit: r.status, json, stderr: (r.stderr ?? "").trim().slice(-800) };
    };
    pinCleanup = () => cli(["vm", "pin", name, "--off", "--yes"]);
    const get = async () => { const r = await api.read("cloud.machine.get", { machine }); return r?.machine ?? r; };
    const view = (m: any) => ({ status: m?.status, kept: m?.keep ?? m?.kept ?? m?.pinned, size: m?.size ?? { cpu: m?.cpu, memory_mb: m?.memory_mb }, idle_seconds: m?.idle_seconds ?? m?.idle_policy?.idle_seconds, hourly_rate_usd: m?.hourly_rate_usd });
    const usage = (label: string) =>
      step(label, async () => {
        const u = await api.read("cloud.usage.current", {});
        return { value: u, detail: short(u, 900), out: u };
      });
    /** A dry run must change nothing; the real run must exit 0 and change what `check` reads. */
    const verb = async (label: string, args: string[], check: (after: any, before: any) => string | null, real = true) => {
      const before = view(await get());
      await step(`${label} --dry-run`, async () => {
        const r = cli([...args, "--dry-run"]);
        const after = view(await get());
        if (r.exit !== 0) throw new Error(`exit ${r.exit}: ${short(r.json)} ${r.stderr}`);
        if (JSON.stringify(after) !== JSON.stringify(before)) throw new Error(`the dry run changed the machine: ${short(before)} -> ${short(after)}`);
        return { value: null, detail: `exit 0, machine unchanged; ${short(r.json, 600)}`, out: r };
      });
      if (!real) return;
      await step(`${label} --yes`, async () => {
        const r = cli([...args, "--yes"]);
        if (r.exit !== 0) throw new Error(`exit ${r.exit}: ${short(r.json)} ${r.stderr}`);
        let after = view(await get());
        let problem = check(after, before);
        for (let i = 0; problem && i < 20; i++) {
          await sleep(3000);
          after = view(await get());
          problem = check(after, before);
        }
        if (problem) throw new Error(`${problem}; ${short(before)} -> ${short(after)}; ${short(r.json, 600)}`);
        return { value: null, detail: `${short(before, 200)} -> ${short(after, 200)}; ${short(r.json, 600)}`, out: r };
      });
    };

    const usage0 = await usage("cloud.usage.current before");
    await verb("vm pin NAME --size 4x8", ["vm", "pin", name, "--size", "4x8"], (a) =>
      a.kept === true || a.kept === "yes" ? (Number(a.size?.cpu) >= 4 ? null : `not grown to 4 vCPU`) : "not kept",
    );
    await verb("vm keep-warm NAME --for 30m", ["vm", "keep-warm", name, "--for", "30m"], (a) => (Number(a.idle_seconds) === 1800 ? null : `idle_seconds ${a.idle_seconds}, want 1800`));
    const running = (await listAllMachines((p) => api.read("cloud.machine.list", p), 20, { partial: true })).filter((m: any) => m.status === "running");
    const onlyMine = running.length === 1 && String(running[0].id) === machine;
    await verb("vm stop --all", ["vm", "stop", "--all"], (a) => (a.status === "paused" || a.status === "pausing" ? null : `status ${a.status}`), onlyMine);
    if (!onlyMine) rows.push({ step: "vm stop --all --yes", status: "skip", ms: 0, detail: `${running.length} running machines on the shared test account; pausing the others would break their runs` });
    await step("move --all --to here --dry-run", async () => {
      const r = cli(["move", "--all", "--to", "here", "--dry-run"]);
      if (r.exit !== 0) throw new Error(`exit ${r.exit}: ${short(r.json)} ${r.stderr}`);
      return { value: null, detail: short(r.json, 600), out: r };
    });
    await step("move --all --to here --yes", async () => {
      const r = cli(["move", "--all", "--to", "here", "--yes"]);
      if (r.exit !== 0) throw new Error(`exit ${r.exit}: ${short(r.json)} ${r.stderr}`);
      return { value: null, detail: short(r.json, 600), out: r };
    });
    const usage1 = await usage("cloud.usage.current after");
    rows.push({ step: "usage delta", status: "pass", ms: 0, detail: `before ${short(usage0, 500)}; after ${short(usage1, 500)}` });
    await step("audit rows (cmux-platform#2815)", async () => {
      // cloud_access_audit has no read op for a person yet (Connect.ts AccessAudit.list serves only the fake
      // provider's state dump), so this records whether one answers.
      const a = await api.read("cloud.audit.list", { limit: 20 }).catch((e: unknown) => ({ unread: String((e as Error)?.message ?? e).slice(0, 300) }));
      return { value: null, status: (a as any)?.unread ? "skip" : "pass", detail: short(a, 1200), out: a };
    });
  } catch {
    failed = true;
  } finally {
    try {
      pinCleanup?.();
    } catch {}
    if (machine) await api.deleteMachine(machine, `${tag}-delete`).then(() => rows.push({ step: "delete the run's machine", status: "pass", ms: 0, detail: machine! }), (e) => rows.push({ step: "delete the run's machine", status: "fail", ms: 0, detail: String(e).slice(0, 300) }));
    if (install) await api.op("install.revoke", { install }, `${tag}-revoke`).catch(() => undefined);
    (server as ChildProcess | null)?.kill("SIGTERM");
    (daemon as ChildProcess | null)?.kill("SIGTERM");
    flush();
  }
  return failed || rows.some((r) => r.status === "fail") ? 1 : 0;
}
let pinCleanup: (() => unknown) | undefined;

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) process.exit(await main());
