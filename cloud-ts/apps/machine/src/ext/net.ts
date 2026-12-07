// Byte tunnels into the machine: a TCP connection to one of its ports (port forward, preview)
// and SSH. The machine has no inbound port, so everything rides the link it dialed: a tunnel
// is a stream channel, flow controlled in both directions against the socket's own
// backpressure. SSH access is an authorized_keys line that expires by itself.

import { chmodSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { lookup } from "node:dns/promises";
import { connect, createServer, isIP, type Socket } from "node:net";
import { homedir, userInfo } from "node:os";
import { join } from "node:path";
import type { Ext } from "@cloud-ts/protocol";
import {
  NET_NS,
  type NetConnect,
  type NetConnected,
  type NetHttp,
  type NetHttpStarted,
  type SshAuthorize,
  type SshAuthorized,
} from "@cloud-ts/protocol/ext/index";
import { MachineStreams } from "../streams.ts";
import type { MachineApi, MachineExt } from "./types.ts";

const streams = new MachineStreams(NET_NS);
const KEY_RE = /^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) [A-Za-z0-9+/]+={0,3}$/;
const MARK = "cloud-ts-expires:";

// ---------- sshd ----------

type Sshd = { port: number; mode: "private" | "system"; keysFile: string; hostKey: string; proc?: ReturnType<typeof Bun.spawn> };
let sshd: Promise<Sshd> | null = null;
let sshdProc: ReturnType<typeof Bun.spawn> | null = null;
let sshdListenPort: number | undefined;

/** Loopback port of this agent's sshd (excluded from user dev-server listening ports). */
export function sshdPort(): number | undefined {
  const sys = Number(process.env.CLOUD_TS_SSH_PORT ?? 0);
  return sshdListenPort ?? (sys > 0 ? sys : undefined);
}

function freePort(): Promise<number> {
  return new Promise((res, rej) => {
    const s = createServer();
    s.once("error", rej);
    s.listen(0, "127.0.0.1", () => {
      const { port } = s.address() as { port: number };
      s.close(() => res(port));
    });
  });
}

function canConnect(port: number): Promise<boolean> {
  return new Promise((res) => {
    const s = connect(port, "127.0.0.1");
    s.once("connect", () => {
      s.destroy();
      res(true);
    });
    s.once("error", () => res(false));
  });
}

async function run(cmd: string[]): Promise<string> {
  const p = Bun.spawn(cmd, { stdout: "pipe", stderr: "pipe" });
  const [out, err, code] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text(), p.exited]);
  if (code !== 0) throw new Error(`${cmd[0]} failed: ${err.trim() || code}`);
  return out;
}

/**
 * The sshd tunnels go to. With CLOUD_TS_SSH_PORT (a VM image whose own sshd is up) that one,
 * with keys in ~/.ssh/authorized_keys. Otherwise a private sshd for this machine's user on a
 * loopback port, with its own host key and key file under ~/.cloud-ts/ssh, started on first use.
 */
function ensureSshd(api: MachineApi): Promise<Sshd> {
  sshd ??= startSshd(api).catch((e) => {
    sshd = null;
    throw e;
  });
  return sshd;
}

async function startSshd(api: MachineApi): Promise<Sshd> {
  const sysPort = Number(process.env.CLOUD_TS_SSH_PORT ?? 0);
  if (sysPort) {
    const dir = join(homedir(), ".ssh");
    mkdirSync(dir, { recursive: true, mode: 0o700 });
    const hostKey = await run(["ssh-keyscan", "-p", String(sysPort), "-t", "ed25519", "127.0.0.1"])
      .then((o) => o.trim().split("\n")[0]?.split(" ").slice(1).join(" ") ?? "")
      .catch(() => "");
    return { port: sysPort, mode: "system", keysFile: join(dir, "authorized_keys"), hostKey };
  }
  const bin = process.env.CLOUD_TS_SSHD ?? ["/usr/sbin/sshd", "/usr/bin/sshd", "/sbin/sshd"].find((p) => existsSync(p));
  if (!bin) throw new Error("no sshd on this machine (set CLOUD_TS_SSHD or CLOUD_TS_SSH_PORT); TCP tunnels to other ports still work");
  const dir = join(api.home, ".cloud-ts", "ssh");
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  const hostKeyFile = join(dir, "host_ed25519");
  if (!existsSync(hostKeyFile)) await run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", `cloud-ts:${api.machineId}`, "-f", hostKeyFile]);
  const keysFile = join(dir, "authorized_keys");
  if (!existsSync(keysFile)) writeFileSync(keysFile, "", { mode: 0o600 });
  const port = await freePort();
  const conf = join(dir, "sshd_config");
  writeFileSync(
    conf,
    [
      `Port ${port}`,
      "ListenAddress 127.0.0.1",
      `HostKey ${hostKeyFile}`,
      `PidFile ${join(dir, "sshd.pid")}`,
      `AuthorizedKeysFile ${keysFile}`,
      "PubkeyAuthentication yes",
      "PasswordAuthentication no",
      "KbdInteractiveAuthentication no",
      "UsePAM no",
      "StrictModes no",
      "LogLevel ERROR",
      // Shells and file transfers land in the machine's home, also when it is not the user's own (local driver).
      ...(api.home !== homedir() ? [`SetEnv HOME=${api.home}`] : []),
      `Subsystem sftp internal-sftp -d ${api.home}`,
      "",
    ].join("\n"),
    { mode: 0o600 },
  );
  // One left over from an agent that died without stopping it.
  const stale = Number(existsSync(join(dir, "sshd.pid")) ? readFileSync(join(dir, "sshd.pid"), "utf8") : 0);
  if (stale > 1) {
    try {
      process.kill(stale);
    } catch {}
  }
  const proc = Bun.spawn([bin, "-D", "-e", "-f", conf], { stdout: "ignore", stderr: process.env.CLOUD_TS_SSHD_LOG ? "inherit" : "ignore" });
  sshdProc = proc;
  for (let i = 0; i < 100; i++) {
    if (await canConnect(port)) {
      sshdListenPort = port;
      const hostKey = readFileSync(`${hostKeyFile}.pub`, "utf8").trim().split(" ").slice(0, 2).join(" ");
      return { port, mode: "private", keysFile, hostKey, proc };
    }
    if (proc.exitCode !== null) break;
    await Bun.sleep(30);
  }
  proc.kill();
  throw new Error("sshd did not start (run the machine with CLOUD_TS_SSHD_LOG=1 to see why)");
}

/** authorized_keys expiry-time is local time, YYYYMMDDHHMMSS. */
function expiryTime(ms: number): string {
  const d = new Date(ms);
  const p = (n: number, w = 2) => String(n).padStart(w, "0");
  return `${p(d.getFullYear(), 4)}${p(d.getMonth() + 1)}${p(d.getDate())}${p(d.getHours())}${p(d.getMinutes())}${p(d.getSeconds())}`;
}

async function authorize(api: MachineApi, b: SshAuthorize): Promise<SshAuthorized> {
  const key = String(b.publicKey ?? "").trim().split(/\s+/).slice(0, 2).join(" ");
  if (!KEY_RE.test(key)) throw new Error("publicKey must be one OpenSSH public key line");
  const ttl = Math.max(1, Math.min(Number(b.ttlSec) || 300, 24 * 3600));
  const s = await ensureSshd(api);
  const now = Date.now();
  // Round up to the next second: sshd compares whole seconds.
  const expiresAt = Math.ceil((now + ttl * 1000) / 1000) * 1000;
  const old = existsSync(s.keysFile) ? readFileSync(s.keysFile, "utf8").split("\n") : [];
  // Drop our own lines that have expired; leave every other line alone.
  const kept = old.filter((l) => {
    const at = l.includes(MARK) ? Number(l.slice(l.lastIndexOf(MARK) + MARK.length)) : NaN;
    return l.trim() && !(at <= now);
  });
  kept.push(`expiry-time="${expiryTime(expiresAt)}" ${key} ${MARK}${expiresAt}`);
  writeFileSync(s.keysFile, `${kept.join("\n")}\n`, { mode: 0o600 });
  chmodSync(s.keysFile, 0o600);
  return { user: userInfo().username, port: s.port, hostKey: s.hostKey, expiresAt, mode: s.mode };
}

// ---------- tunnels ----------

/**
 * Whether a tunnel may end at `ip`. Never the link-local range (169.254.0.0/16 and fe80::/10: the cloud's
 * metadata service lives there), the unique-local IPv6 range some clouds serve metadata on (fc00::/7), the
 * unspecified address, or multicast. Loopback only when the caller named it (`loopbackOk`): a public name that
 * resolves to this machine's loopback is DNS rebinding.
 */
export function egressAllowed(ip: string, loopbackOk: boolean): boolean {
  const kind = isIP(ip);
  if (kind === 4) {
    const [a = 0, b = 0] = ip.split(".").map(Number);
    if (a === 127) return loopbackOk;
    return !(a === 0 || (a === 169 && b === 254) || a >= 224);
  }
  if (kind !== 6) return false;
  const v = ip.toLowerCase();
  const mapped = /^::ffff:(\d+\.\d+\.\d+\.\d+)$/.exec(v);
  if (mapped) return egressAllowed(mapped[1]!, loopbackOk);
  if (v === "::1") return loopbackOk;
  if (v === "::" || /^fe[89ab]/.test(v) || /^f[cd]/.test(v) || v.startsWith("ff")) return false;
  return true;
}

/** A host a tunnel names, as the name or address it is: lower case, no brackets, no trailing dot; nothing else. */
export function tunnelHost(host: unknown): string | undefined {
  if (typeof host !== "string") return undefined;
  const h = host.trim().toLowerCase().replace(/^\[(.*)\]$/, "$1").replace(/\.$/, "");
  if (!h || h.length > 253) return undefined;
  return isIP(h) || /^[a-z0-9_]([a-z0-9_-]{0,62})(\.[a-z0-9_]([a-z0-9_-]{0,62}))*$/.test(h) ? h : undefined;
}

export type Resolve = (host: string) => Promise<string[]>;
const dns: Resolve = async (host) => (await lookup(host, { all: true, verbatim: false })).map((a) => a.address);

/**
 * Where a tunnel to `host` connects: this machine's loopback for a loopback name, else the first address the
 * machine's own resolver gives that a tunnel may end at. The name is resolved here and nowhere else, and the
 * tunnel connects to the address that was checked. Throws in the machine's words for a host that is refused.
 */
export async function tunnelTarget(host: string | undefined, resolve: Resolve = dns): Promise<string> {
  if (host === undefined) return "127.0.0.1";
  const h = tunnelHost(host);
  if (!h) throw new Error("bad host");
  if (h === "localhost" || h.endsWith(".localhost")) return "127.0.0.1";
  if (isIP(h)) {
    if (!egressAllowed(h, true)) throw new Error(`tunnels do not go to ${h}`);
    return h;
  }
  let addresses: string[];
  try {
    addresses = await resolve(h);
  } catch {
    throw new Error(`ENOTFOUND ${h}`);
  }
  const ok = addresses.find((a) => egressAllowed(a, false));
  if (!ok) throw new Error(addresses.length ? `tunnels do not go to ${h} (${addresses[0]})` : `ENOTFOUND ${h}`);
  return ok;
}

async function tcp(api: MachineApi, msg: Ext) {
  const b = msg.body as NetConnect;
  // A tunnel is its owner's (the control plane checks the machine is the caller's). It ends at one of this
  // machine's ports, or, for the Cloud browser, wherever this machine's network reaches: names resolve here.
  const target = await tunnelTarget(b.target === "ssh" ? undefined : b.host);
  const port = b.target === "ssh" ? (await ensureSshd(api)).port : Number(b.port);
  if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error("bad port");
  const sock: Socket = connect(port, target);
  sock.setNoDelay(true);
  let opened = false;
  let over = false;
  const finish = (error?: string) => {
    if (over) return;
    over = true;
    sock.destroy();
    if (!opened) return api.reply(msg, { error: error ?? "connection closed" });
    streams.finish(api, b.chan, error ? { error } : {});
  };
  let flushed: () => Promise<void> = () => Promise.resolve();
  sock.once("error", (e) => finish(e.message));
  // What the socket delivered before it closed still goes out first.
  sock.once("close", () => void flushed().then(() => finish()));
  sock.once("connect", () => {
    opened = true;
    const end = streams.open(api, b.chan, () => {
      over = true;
      sock.destroy();
    });
    flushed = () => end.flushed();
    // Socket -> stream: stop reading the socket while the stream's window is full.
    sock.on("data", (d: Buffer) => {
      if (!end.write(d)) sock.pause();
    });
    end.onDrain = () => sock.resume();
    sock.on("end", () => end.end());
    // Stream -> socket: ack bytes once the socket has taken them.
    end.onData(
      (d) => void sock.write(d, () => end.consume(d.length)),
      () => sock.end(),
    );
    api.reply(msg, { port } satisfies NetConnected);
  });
}

async function http(api: MachineApi, msg: Ext) {
  const b = msg.body as NetHttp;
  const port = Number(b.port);
  if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error("bad port");
  const ac = new AbortController();
  const end = streams.open(api, b.chan, () => ac.abort());
  let r: Response;
  try {
    r = await fetch(`http://127.0.0.1:${port}${b.path.startsWith("/") ? b.path : `/${b.path}`}`, {
      headers: b.headers,
      signal: ac.signal,
      redirect: "manual",
      decompress: false,
    } as RequestInit);
  } catch (e) {
    streams.closed(b.chan);
    throw new Error(`port ${port}: ${(e as Error).message}`);
  }
  const headers: Record<string, string> = {};
  r.headers.forEach((v, k) => (headers[k] = v));
  api.reply(msg, { status: r.status, headers } satisfies NetHttpStarted);
  try {
    if (r.body)
      for await (const chunk of r.body as unknown as AsyncIterable<Uint8Array>) {
        if (!end.write(chunk)) await end.ready();
      }
    end.end();
  } catch (e) {
    streams.finish(api, b.chan, { error: (e as Error).message });
  }
}

export const netExt: MachineExt = {
  ns: NET_NS,
  async handle(msg, api) {
    switch (msg.type) {
      case "connect":
        return tcp(api, msg);
      case "http":
        return http(api, msg);
      case "ssh.authorize":
        return api.reply(msg, await authorize(api, msg.body as SshAuthorize));
      case "close":
        return streams.closed((msg.body as { chan: number }).chan);
      default:
        if (msg.id) api.reply(msg, { error: `unknown net request ${msg.type}` });
    }
  },
  handleBin: (payload) => streams.feed(payload),
  shutdown() {
    streams.closeAll();
    sshdListenPort = undefined;
    sshdProc?.kill();
  },
};
