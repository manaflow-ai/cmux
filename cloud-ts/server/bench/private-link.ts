// A private link between a control plane on this computer and its real VMs: a provider private
// network (VPC) every VM joins, and a WireGuard tunnel into it that this computer dials with
// wireproxy, a userspace WireGuard client (no root, no network interface). wireproxy listens
// on the plane's ports at this computer's address inside the network and forwards each
// connection to 127.0.0.1, so a VM reaches the plane at ws://<address>:<port>/v1/machine.
//
// Against a public quick tunnel this has no third party in the path, no public address for
// the plane, no rate limit on starting one, and an address that never changes: the network
// and tunnel are kept by slug, so a restart finds the same ones. WireGuard keeps no
// connection to lose; a keepalive every 25 s holds the path through NAT.

import { chmodSync, existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { FreestyleApi, ProviderTunnel } from "../control/src/drivers/freestyle-api.ts";

export type PrivateLink = {
  /** This computer's address inside the network: what the VMs dial. */
  address: string;
  vpc: string; // id
  tunnelId: string;
  /** Stop the WireGuard client (the network and tunnel stay, for the next start). */
  stop(): void;
  /** Stop, then delete the tunnel and the network (their VMs must be gone). */
  remove(): Promise<void>;
};

export type PrivateLinkOptions = {
  api: FreestyleApi;
  /** Names the network `<slug>-vpc` and the tunnel `<slug>-tun`. */
  slug: string;
  /** Local ports to make reachable, each at the same port on `address`. */
  ports: number[];
  /** Where the tunnel's key (mode 600) and the client config live. */
  dir: string;
  /** The wireproxy binary. */
  bin: string;
  log?: (line: string) => void;
};

/** Keeps only the IPv4 address (the VMs dial IPv4) and adds a keepalive, then the port forwards. */
function clientConfig(wgQuick: string, ports: number[]) {
  const lines = wgQuick.split("\n").filter((l) => !/^Address\s*=.*:/i.test(l.trim()));
  const peer = lines.findIndex((l) => l.trim() === "[Peer]");
  if (peer < 0) throw new Error("the tunnel's config has no [Peer]");
  lines.splice(peer + 1, 0, "PersistentKeepalive = 25");
  return `${lines.join("\n").trim()}\n${ports.map((p) => `\n[TCPServerTunnel]\nListenPort = ${p}\nTarget = 127.0.0.1:${p}\n`).join("")}`;
}

export async function openPrivateLink(o: PrivateLinkOptions): Promise<PrivateLink> {
  const say = o.log ?? (() => {});
  const vpcSlug = `${o.slug}-vpc`;
  const tunSlug = `${o.slug}-tun`;
  const vpc = (await o.api.getVpc(vpcSlug)) ?? (await o.api.createVpc({ slug: vpcSlug, displayName: `cloud-ts ${o.slug}` }));
  const keyFile = join(o.dir, `${tunSlug}.conf`);
  let tun: ProviderTunnel | null = await o.api.getTunnel(tunSlug);
  if (!tun) {
    tun = await o.api.createTunnel({ slug: tunSlug, displayName: `cloud-ts ${o.slug}`, vpcs: [{ vpc: vpc.id }] });
    writeFileSync(keyFile, tun.clientConfig, { mode: 0o600 });
  } else if (!existsSync(keyFile)) {
    // The tunnel is there but its key is not on this computer: mint a new one.
    tun = await o.api.rotateTunnelKey(tun.id);
    writeFileSync(keyFile, tun.clientConfig, { mode: 0o600 });
  }
  chmodSync(keyFile, 0o600);
  const address = tun.attachments.find((x) => x.vpcId === vpc.id)?.ipv4;
  if (!address) throw new Error(`tunnel ${tunSlug} is not attached to ${vpcSlug}`);
  const conf = join(o.dir, `${tunSlug}-wireproxy.conf`);
  writeFileSync(conf, clientConfig(readFileSync(keyFile, "utf8"), o.ports), { mode: 0o600 });

  let stopped = false;
  let proc: Bun.Subprocess | null = null;
  const run = () => {
    if (stopped) return;
    const p = Bun.spawn([o.bin, "-s", "-c", conf], { stdout: "ignore", stderr: "pipe" });
    proc = p;
    void new Response(p.stderr as ReadableStream).text().then((err) => {
      if (err.trim()) say(`wireproxy: ${err.trim().split("\n").slice(-3).join(" | ")}`);
    });
    void p.exited.then((code) => {
      if (stopped) return;
      say(`wireproxy exited (${code}): starting it again`);
      setTimeout(run, 2000);
    });
  };
  run();
  say(`private link up: VMs reach this computer at ${address} (ports ${o.ports.join(", ")}), network ${vpc.id}, tunnel ${tun.id}`);
  const stop = () => {
    stopped = true;
    proc?.kill();
  };
  return {
    address,
    vpc: vpc.id,
    tunnelId: tun.id,
    stop,
    async remove() {
      stop();
      // The network cannot go while VMs are still on it (they may be finishing a delete).
      await o.api.deleteTunnel(tun!.id).catch(() => {});
      for (let i = 0; i < 10; i++) {
        if (await o.api.deleteVpc(vpc.id).then(() => true, () => false)) return;
        await Bun.sleep(3000);
      }
      say(`network ${vpc.id} was not deleted`);
    },
  };
}
