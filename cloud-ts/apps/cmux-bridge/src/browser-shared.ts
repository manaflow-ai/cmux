import { spawn, spawnSync } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import { chmodSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { connect } from "node:net";
import { dirname } from "node:path";
import { socketPath } from "./acpmux.ts";
import { BrowserProxy, type BrowserRoute, type Dial, type Egress } from "./browser.ts";

// The Cloud browser's proxy (browser.ts), as one process the bridges of a computer share.
//
// A bridge is one chat's harness: the daemon ends it once its chat has been idle a few minutes and
// starts another at the next prompt. A proxy inside it went with it, and came back on another port
// with another secret, so a browser tab opened beside the chat lost its machine ("cmux is not
// connected to Cloud") while the chat slept and after it woke. The app keeps the route a tab was
// opened with; nothing tells it a new one.
//
// So the proxy runs in a process of its own, started by the first bridge that needs it and left
// running: `cmux-cloud-v2-bridge browser-proxy --file <state file>`. Its port and secret are in the
// state file (0600) and are taken again by the next proxy, so a route also outlives a proxy that
// was restarted. It is not a child of the bridge (the daemon only ends an idle harness with
// nothing running under it; hub/idle_census.rs), and it ends by itself: when another proxy has the
// state file, when the file is gone, or when the daemon that owned its bridges is gone and no tab
// has used it for half an hour (two minutes when none ever did).
//
// "The daemon" is not the bridge's parent. The daemon starts a bridge under an agent host
// (`… __agent-host`), one per harness, which ends with its idle chat like the bridge does, and in
// the shipped app is not even the daemon's child. A proxy that followed that process ended two
// minutes after the chat went quiet, and the browser tab opened beside the chat said "cmux is not
// connected to Cloud" from then on. So the owner is the daemon's socket (ACPMUX_SOCKET, which the
// daemon gives every harness): the proxy lives while something accepts on it. Without one (a bridge
// started by hand) it is the bridge's parent, looked past an agent host.

/** What the state file holds. `port` 0: its proxy is still starting. */
export type SharedProxyState = { pid: number; port: number; secret: string };

/** The state file of the proxy for one backend, space and team: tunnels are dialed as that account. */
export function sharedProxyFile(stateDir: string, key: { baseUrl: string; space?: string; team?: string; scoped?: boolean }): string {
  const scope = key.scoped ? "\nscoped" : "";
  const id = createHash("sha256").update(`${key.baseUrl}\n${key.space ?? ""}\n${key.team ?? ""}${scope}`).digest("hex").slice(0, 12);
  return `${stateDir}/browser-proxy-${id}.json`;
}

/** A route's username names its machine outright: the shared proxy keeps no list. */
export function sharedUsername(machineId: string): string | undefined {
  return /^[A-Za-z0-9_-]{1,96}$/.test(machineId) ? `v2.${machineId}` : undefined;
}

export function sharedMachine(username: string): string | undefined {
  return /^v2\.([A-Za-z0-9_-]{1,96})$/.exec(username)?.[1];
}

export function readShared(file: string): SharedProxyState | undefined {
  try {
    const v = JSON.parse(readFileSync(file, "utf8")) as Partial<SharedProxyState>;
    const ok = Number.isInteger(v.pid) && v.pid! > 0 && Number.isInteger(v.port) && v.port! >= 0 && v.port! <= 65535 && typeof v.secret === "string" && /^[0-9a-f]{64}$/.test(v.secret);
    return ok ? { pid: v.pid!, port: v.port!, secret: v.secret! } : undefined;
  } catch {
    return undefined;
  }
}

function writeShared(file: string, state: SharedProxyState) {
  const tmp = `${file}.${process.pid}.tmp`;
  writeFileSync(tmp, JSON.stringify(state), { mode: 0o600 });
  chmodSync(tmp, 0o600);
  renameSync(tmp, file);
}

export function alive(pid: number | undefined): boolean {
  if (!pid) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (e) {
    return (e as { code?: string }).code === "EPERM";
  }
}

/** Whether something accepts on 127.0.0.1:`port` (a process id alone may be another program's by now). */
export function answers(port: number, ms = 1000): Promise<boolean> {
  return new Promise((resolve) => {
    if (!port) return resolve(false);
    const sock = connect({ host: "127.0.0.1", port });
    const done = (ok: boolean) => {
      clearTimeout(timer);
      sock.destroy();
      resolve(ok);
    };
    const timer = setTimeout(() => done(false), ms);
    sock.once("connect", () => done(true));
    sock.once("error", () => done(false));
  });
}

/** A process's parent and command line, or nothing when it is gone or `ps` is not there. */
export type ProcessLookup = (pid: number) => { ppid: number; command: string } | undefined;

const psLookup: ProcessLookup = (pid) => {
  try {
    const out = spawnSync("/bin/ps", ["-o", "ppid=,args=", "-p", String(pid)], { encoding: "utf8", timeout: 2000 }).stdout ?? "";
    const m = /^\s*(\d+)\s+(.*)$/.exec(out.split("\n")[0] ?? "");
    return m ? { ppid: Number(m[1]), command: m[2]! } : undefined;
  } catch {
    return undefined;
  }
};

/**
 * The process whose life the shared proxy follows, for a bridge whose parent is `ppid`: the daemon. An agent
 * host between the two (`… __agent-host`) is looked past; anything else, or a lookup that fails, is `ppid`.
 */
export function daemonOf(ppid: number, lookup: ProcessLookup = psLookup): number {
  let pid = ppid;
  for (let i = 0; i < 4; i++) {
    const at = lookup(pid);
    if (!at || !/(^|\s)__agent-host(\s|$)/.test(at.command) || at.ppid <= 1) break;
    pid = at.ppid;
  }
  return pid;
}

const serving = async (state: SharedProxyState | undefined): Promise<boolean> => Boolean(state && state.port && alive(state.pid) && (await answers(state.port)));

const ownerFile = (file: string) => `${file}.owner`;

/** What the proxy's life follows: a process, or a Unix socket something accepts on (`sock:<path>` in the owner file). */
export type ProxyOwner = number | { socket: string };

/** The owner of a bridge started with `env`: its daemon's socket, else the process above it. */
export function ownerFromEnv(env: Record<string, string | undefined> = process.env, ppid = process.ppid): ProxyOwner {
  const configured = env.ACPMUX_SOCKET;
  // The socket the daemon binds: a configured path past the Unix socket limit is its short alias.
  return configured && configured.startsWith("/") && !configured.includes("\n") ? { socket: socketPath(env) } : daemonOf(ppid);
}

const ownerText = (o: ProxyOwner) => (typeof o === "number" ? String(o) : `sock:${o.socket}`);

function owner(file: string): ProxyOwner | undefined {
  try {
    const text = readFileSync(ownerFile(file), "utf8").trim();
    if (text.startsWith("sock:/")) return { socket: text.slice(5) };
    const pid = Number(text);
    return Number.isInteger(pid) && pid > 1 ? pid : undefined;
  } catch {
    return undefined;
  }
}

/** Whether something accepts on the Unix socket at `path`. */
export function accepts(path: string, ms = 1000): Promise<boolean> {
  return new Promise((resolve) => {
    const sock = connect({ path });
    const done = (ok: boolean) => {
      clearTimeout(timer);
      sock.destroy();
      resolve(ok);
    };
    const timer = setTimeout(() => done(false), ms);
    sock.once("connect", () => done(true));
    sock.once("error", () => done(false));
  });
}

const ownerAlive = async (o: ProxyOwner | undefined): Promise<boolean> => (o === undefined ? false : typeof o === "number" ? alive(o) : accepts(o.socket));

/**
 * Starts the proxy process, not as a child that stays under this one: a shell starts it in the background and
 * exits, in a session of its own. `command` is this program as a shell command (config.ts `selfCommand`).
 */
export function startShared(command: string, file: string, env: Record<string, string | undefined>) {
  const child = spawn("/bin/sh", ["-c", `${command} browser-proxy --file "$1" </dev/null >/dev/null 2>&1 &`, "sh", file], { detached: true, stdio: "ignore", env: env as NodeJS.ProcessEnv });
  child.on("error", () => {});
  child.unref();
}

/** A bridge's side: the shared proxy's routes, the proxy started when none answers; `fallback` (its own) when that fails. */
export class SharedBrowser {
  private state: SharedProxyState | undefined;
  private ensuring: Promise<SharedProxyState | undefined> | undefined;

  constructor(
    private readonly d: {
      file: string;
      /** Starts the proxy process for `file`. */
      start: (file: string) => void;
      fallback: BrowserProxy;
      log?: (line: string) => void;
      /** What the proxy's life follows: the daemon that started this bridge (`ownerFromEnv`). */
      owner?: ProxyOwner;
      waitMs?: number;
    },
  ) {}

  async route(machineId: string): Promise<BrowserRoute> {
    const username = sharedUsername(machineId);
    this.ensuring ??= this.ensure();
    const state = username ? await this.ensuring : undefined;
    if (!state || !username) return this.d.fallback.route(machineId);
    this.state = state;
    return { host: "127.0.0.1", port: state.port, username, password: state.secret };
  }

  known(machineId: string, port: number | undefined): BrowserRoute | undefined {
    const username = sharedUsername(machineId);
    if (!this.state || !username) return this.d.fallback.known(machineId, port);
    return { host: "127.0.0.1", port: this.state.port, username, password: this.state.secret };
  }

  close() {
    this.d.fallback.close();
  }

  private async ensure(): Promise<SharedProxyState | undefined> {
    const { file } = this.d;
    try {
      mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
      writeFileSync(ownerFile(file), ownerText(this.d.owner ?? ownerFromEnv()), { mode: 0o600 });
      let state = readShared(file);
      if (await serving(state)) return state;
      this.d.start(file);
      const until = Date.now() + (this.d.waitMs ?? 8000);
      while (Date.now() < until) {
        await new Promise((r) => setTimeout(r, 100));
        state = readShared(file);
        if (await serving(state)) return state;
      }
      this.d.log?.("browser: the shared proxy did not start; this chat's own is used (its tabs end when the chat sleeps)");
    } catch (e) {
      this.d.log?.(`browser: no shared proxy: ${(e as Error).message}`);
    }
    return undefined;
  }
}

/**
 * The proxy process's side. Takes the state file (its port and secret, when it had one) and serves until it should
 * end; resolves with why it did not start, or never while it serves (`exit` ends it). One proxy per file: a second
 * finds the first answering, or the port taken, and leaves.
 */
export async function serveShared(
  file: string,
  dial: Dial,
  d: { exit: (code: number) => void; log?: (line: string) => void; pollMs?: number; idleMs?: number; now?: () => number; egress?: Egress } = { exit: (code) => process.exit(code) },
): Promise<"served-by-another" | { port: number; check: () => Promise<void>; stop: () => void }> {
  mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
  let state = readShared(file);
  if (!state) {
    // No file, or one that is not ours to read: the one that creates it is the proxy.
    const fresh = { pid: process.pid, port: 0, secret: randomBytes(32).toString("hex") };
    try {
      writeFileSync(file, JSON.stringify(fresh), { flag: "wx", mode: 0o600 });
    } catch {
      if (readShared(file)) return "served-by-another";
      rmSync(file, { force: true });
      writeFileSync(file, JSON.stringify(fresh), { flag: "wx", mode: 0o600 });
    }
    state = fresh;
  } else if (state.pid !== process.pid && (await serving(state))) return "served-by-another";
  const { secret } = state;
  const proxy = new BrowserProxy(dial, d.log, { secret, machine: sharedMachine }, d.egress);
  let port: number;
  try {
    // The port it had: the tabs opened on it go on. Taken means another proxy of this file just took it.
    port = await proxy.serve(state.port);
  } catch {
    return "served-by-another";
  }
  writeShared(file, { pid: process.pid, port, secret });
  const now = d.now ?? Date.now;
  let used = now();
  let everUsed = false;
  const check = async () => {
    const at = readShared(file);
    // Another proxy has the file, or the file is gone (its state folder was removed).
    if (!at || at.pid !== process.pid) return stop(0);
    if (proxy.open > 0) everUsed = true;
    if (proxy.open > 0 || (await ownerAlive(owner(file)))) used = now();
    // Its daemon is gone. A tab may still be open on it; one that never asked for a page is not waited for as long.
    else if (now() - used >= (everUsed ? (d.idleMs ?? 30 * 60_000) : Math.min(d.idleMs ?? 120_000, 120_000))) stop(0);
  };
  const timer = setInterval(() => void check(), d.pollMs ?? 30_000);
  const stop = (code = 0) => {
    clearInterval(timer);
    proxy.close();
    d.exit(code);
  };
  return { port, check, stop };
}
