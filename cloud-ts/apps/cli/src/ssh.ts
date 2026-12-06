import { chmodSync, mkdirSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { join } from "node:path";
import { NET_NS, type NetConnected } from "@cloud-ts/protocol/ext/net";
import { EXIT, OpError } from "../../../packages/client/src/ops.ts";
import { configDir, type Resolved } from "./config.ts";
import { dial } from "./shell.ts";

// SSH and port forwards to a machine. A machine has no inbound port: the bytes travel as a
// stream on the control plane's live socket (features/net.ts), and `ssh` reaches it through a
// ProxyCommand that is this same CLI (`machine ssh-proxy`).

export type SshLogin = { machine_id: string; host: string; user: string; private_key?: string; known_hosts: string };

const quote = (s: string) => (/^[\w@%+=:,./-]+$/.test(s) ? s : `'${s.replace(/'/g, "'\\''")}'`);

/** How to run this CLI again: the compiled binary, or bun with the script. */
function self(): string[] {
  return /\.(ts|js|mjs)$/.test(Bun.main) && !Bun.main.startsWith("/$bunfs/") ? [process.execPath, Bun.main] : [process.execPath];
}

/** Writes the key, known_hosts and an ssh config for one machine; answers the config's path. */
export function writeSshConfig(r: SshLogin, cfg: Resolved, tokenFile?: string): string {
  const dir = join(configDir(), "ssh", r.machine_id);
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  const key = join(dir, "key");
  if (r.private_key) {
    writeFileSync(key, r.private_key, { mode: 0o600 });
    chmodSync(key, 0o600);
  }
  const known = join(dir, "known_hosts");
  writeFileSync(known, r.known_hosts);
  // The token is not written here: the proxy reads it the way every command does (the saved
  // login, CLOUD_TS_TOKEN, or the --token-file this command was given).
  const proxy = ["env", `CLOUD_TS_URL=${cfg.url}`, `CLOUD_TS_CONFIG_DIR=${configDir()}`, ...self(), "machine", "ssh-proxy", r.machine_id, ...(tokenFile ? ["--token-file", tokenFile] : [])];
  const config = join(dir, "config");
  writeFileSync(
    config,
    [
      `Host ${r.host} ${r.machine_id} m`, // `m` is a short alias for scp paths (m:file)
      `  HostName ${r.host}`,
      `  HostKeyAlias ${r.host}`,
      `  User ${r.user}`,
      ...(r.private_key ? [`  IdentityFile ${key}`, "  IdentitiesOnly yes", "  IdentityAgent none"] : []),
      `  UserKnownHostsFile ${known}`,
      `  StrictHostKeyChecking ${r.known_hosts ? "yes" : "accept-new"}`,
      `  ProxyCommand ${proxy.map(quote).join(" ")}`,
      "  LogLevel ERROR",
      "",
    ].join("\n"),
    { mode: 0o600 },
  );
  return config;
}

/** stdin/stdout piped to the machine's sshd (or to a port on it). ssh runs this as its ProxyCommand. */
export async function sshProxy(o: { baseUrl: string; token?: string; machineId: string; port?: number }): Promise<number> {
  const client = await dial(o);
  const s = await client.stream<NetConnected>(NET_NS, "connect", o.port ? { machineId: o.machineId, port: o.port } : { machineId: o.machineId, target: "ssh" }).catch((e) => {
    client.close();
    throw new OpError("tunnel.refused", `${o.machineId}: ${(e as Error).message}`, EXIT.failed);
  });
  s.end.onData(
    (d) => void process.stdout.write(d, () => s.end.consume(d.length)),
    () => process.stdout.end(),
  );
  const closed = s.closed.then((b) => {
    if (typeof b.error === "string") process.stderr.write(`cloud-ts: tunnel closed: ${b.error}\n`);
    return b.error ? 1 : 0;
  });
  void (async () => {
    for await (const chunk of Bun.stdin.stream() as unknown as AsyncIterable<Uint8Array>) {
      if (!s.end.write(chunk)) await s.end.ready();
    }
    s.end.end();
  })();
  const code = await closed;
  client.close();
  return code;
}

/** Listens on 127.0.0.1:local and tunnels each connection to the machine's `remote` port. Runs until killed. */
export async function forward(o: { baseUrl: string; token?: string; machineId: string; local: number; remote: number; onListening?(port: number): void }): Promise<number> {
  const client = await dial(o);
  const server = createServer(async (sock) => {
    sock.pause();
    try {
      const s = await client.stream<NetConnected>(NET_NS, "connect", { machineId: o.machineId, port: o.remote });
      sock.on("data", (d: Buffer) => {
        if (!s.end.write(d)) sock.pause();
      });
      s.end.onDrain = () => sock.resume();
      sock.on("end", () => s.end.end());
      sock.on("close", () => s.close());
      sock.on("error", () => s.close());
      s.end.onData(
        (d) => void sock.write(d, () => s.end.consume(d.length)),
        () => sock.end(),
      );
      void s.closed.then(() => sock.destroy());
      sock.resume();
    } catch (e) {
      process.stderr.write(`cloud-ts: ${(e as Error).message}\n`);
      sock.destroy();
    }
  });
  return new Promise<number>((resolve, reject) => {
    server.on("error", (e) => reject(new OpError("forward.failed", e.message, EXIT.failed)));
    server.listen(o.local, "127.0.0.1", () => o.onListening?.((server.address() as { port: number }).port));
    for (const sig of ["SIGINT", "SIGTERM"] as const)
      process.on(sig, () => {
        server.close();
        client.close();
        resolve(0);
      });
  });
}
