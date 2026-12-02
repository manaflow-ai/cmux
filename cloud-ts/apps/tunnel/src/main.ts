#!/usr/bin/env bun
// SSH, SCP and port forwards to a cloud-ts machine, through the control plane's live socket.
//
//   bun apps/tunnel/src/main.ts ssh-proxy <machine> [port]   stdio <-> the machine's sshd (or a port): an ssh ProxyCommand
//   bun apps/tunnel/src/main.ts ssh-config <machine>         get a short-lived key, print an ssh config (use with ssh/scp/rsync -F)
//   bun apps/tunnel/src/main.ts ssh <machine> [ssh args…]    the two above, then ssh
//   bun apps/tunnel/src/main.ts scp <machine> <scp args…>    same for scp; name the machine side as `m:path`
//   bun apps/tunnel/src/main.ts forward <machine> <local>:<remote>   listen on 127.0.0.1:<local>, tunnel to the machine's <remote>
//
// CLOUD_TS_URL (default http://127.0.0.1:4780) and CLOUD_TS_API_TOKEN say where and who.

import { chmodSync, mkdirSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { homedir } from "node:os";
import { join } from "node:path";
import { StreamClient } from "../../../packages/client/src/streams.ts";
import { NET_NS, type NetConnected, type SshAccess } from "../../../packages/protocol/src/ext/index.ts";

const baseUrl = process.env.CLOUD_TS_URL ?? "http://127.0.0.1:4780";
const token = process.env.CLOUD_TS_API_TOKEN;
const SELF = import.meta.path;

function die(msg: string): never {
  console.error(`cloud-ts: ${msg}`);
  process.exit(1);
}

/** stdin/stdout piped to a tunnel. ssh runs this as its ProxyCommand. */
async function sshProxy(machineId: string, port?: number) {
  const client = new StreamClient({ baseUrl, token, reconnect: false });
  const s = await client
    .stream<NetConnected>(NET_NS, "connect", port ? { machineId, port } : { machineId, target: "ssh" })
    .catch((e) => die(`${machineId}: ${(e as Error).message}`));
  s.end.onData(
    (d) => void process.stdout.write(d, () => s.end.consume(d.length)),
    () => process.stdout.end(),
  );
  void s.closed.then((b) => {
    if (typeof b.error === "string") console.error(`cloud-ts: tunnel closed: ${b.error}`);
    process.exit(b.error ? 1 : 0);
  });
  for await (const chunk of Bun.stdin.stream() as unknown as AsyncIterable<Uint8Array>) {
    if (!s.end.write(chunk)) await s.end.ready();
  }
  s.end.end();
}

/** A short-lived login plus the files ssh needs for it. Returns the config path. */
async function sshConfig(machineId: string, ttlSec = 3600): Promise<{ config: string; access: SshAccess }> {
  const r = await fetch(`${baseUrl}/v1/machines/${encodeURIComponent(machineId)}/ssh`, {
    method: "POST",
    headers: token ? { authorization: `Bearer ${token}` } : {},
    body: JSON.stringify({ ttlSec }),
  });
  const access = (await r.json()) as SshAccess & { error?: string };
  if (!r.ok) die(access.error ?? r.statusText);
  const dir = join(process.env.CLOUD_TS_SSH_DIR ?? join(homedir(), ".cloud-ts", "ssh"), machineId);
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  const key = join(dir, "key");
  writeFileSync(key, access.privateKey!, { mode: 0o600 });
  chmodSync(key, 0o600);
  const known = join(dir, "known_hosts");
  writeFileSync(known, access.knownHosts);
  const config = join(dir, "config");
  const env = `env CLOUD_TS_URL=${baseUrl}${token ? ` CLOUD_TS_API_TOKEN=${token}` : ""}`;
  writeFileSync(
    config,
    [
      // `m` is a short alias for scp paths (m:file).
      `Host ${access.host} ${machineId} m`,
      `  HostName ${access.host}`,
      `  HostKeyAlias ${access.host}`,
      `  User ${access.user}`,
      `  IdentityFile ${key}`,
      "  IdentitiesOnly yes",
      "  IdentityAgent none",
      `  UserKnownHostsFile ${known}`,
      `  StrictHostKeyChecking ${access.knownHosts ? "yes" : "accept-new"}`,
      `  ProxyCommand ${env} ${process.execPath} ${SELF} ssh-proxy ${machineId}`,
      "  LogLevel ERROR",
      "",
    ].join("\n"),
    { mode: 0o600 },
  );
  return { config, access };
}

async function forward(machineId: string, spec: string) {
  const [local, remote] = spec.split(":").map(Number);
  if (!local || !remote) die("forward needs <local>:<remote>");
  const client = new StreamClient({ baseUrl, token });
  const server = createServer(async (sock) => {
    sock.pause();
    try {
      const s = await client.stream<NetConnected>(NET_NS, "connect", { machineId, port: remote });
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
      console.error(`cloud-ts: ${(e as Error).message}`);
      sock.destroy();
    }
  });
  server.listen(local, "127.0.0.1", () => console.log(`127.0.0.1:${local} -> ${machineId}:${remote}`));
}

const [cmd, machineId, ...rest] = process.argv.slice(2);
if (!cmd || !machineId) die("usage: ssh-proxy|ssh-config|ssh|scp|forward <machine> …");
switch (cmd) {
  case "ssh-proxy":
    await sshProxy(machineId, rest[0] ? Number(rest[0]) : undefined);
    break;
  case "ssh-config": {
    const { config, access } = await sshConfig(machineId);
    console.log(`# valid until ${new Date(access.expiresAt).toISOString()}; use: ssh -F ${config} ${machineId}`);
    console.log(await Bun.file(config).text());
    break;
  }
  case "ssh":
  case "scp": {
    const { config } = await sshConfig(machineId);
    const args = cmd === "ssh" ? ["ssh", "-F", config, machineId, ...rest] : ["scp", "-F", config, ...rest];
    const p = Bun.spawn(args, { stdin: "inherit", stdout: "inherit", stderr: "inherit" });
    process.exit(await p.exited);
  }
  case "forward":
    await forward(machineId, rest[0] ?? "");
    break;
  default:
    die(`unknown command ${cmd}`);
}
