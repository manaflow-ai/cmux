import type { Ext } from "@cloud-ts/protocol";
import {
  NET_NS,
  STREAM_WINDOW,
  type NetConnect,
  type NetConnected,
  type NetHttpStarted,
  type SshAccess,
  type SshAuthorized,
} from "@cloud-ts/protocol/ext/index";
import { hubFor, json, machineFor, replyClient } from "../streams.ts";
import type { Feature, FeatureCtx, LiveClient, Routes } from "./types.ts";

// SSH and TCP access to a machine. A machine has no inbound port: a tunnel is a stream channel
// on the link the machine dialed, relayed here frame by frame (apps/machine/src/ext/net.ts).
//
//   POST /v1/machines/:id/ssh { publicKey?, ttlSec? }   SshAccess: a login that expires by itself.
//        Without a publicKey the control plane makes an ed25519 pair for this request and
//        returns the private half once; it is never stored.
//   Live socket (ns "net"): connect { machineId, chan, target: "ssh" } or { …, port }, then
//        binary frames on chan; close { chan }. `apps/tunnel` wraps it as an ssh ProxyCommand
//        and as a local port forward.
//   GET  /v1/machines/:id/preview/:port?path=/…          a GET against a port on the machine.

const hubOf = hubFor(NET_NS);

const u32 = (n: number) => {
  const b = Buffer.alloc(4);
  b.writeUInt32BE(n);
  return b;
};
const str = (b: Uint8Array | string) => {
  const d = Buffer.from(b as string);
  return Buffer.concat([u32(d.length), d]);
};

/** An ed25519 key pair in OpenSSH's own formats (authorized_keys line, `-i` file). */
export async function generateSshKey(comment: string): Promise<{ publicKey: string; privateKey: string }> {
  // WebCrypto, so the same code makes the pair on Bun and on a Worker.
  const pair = (await crypto.subtle.generateKey("Ed25519", true, ["sign", "verify"])) as CryptoKeyPair;
  const jwk = await crypto.subtle.exportKey("jwk", pair.privateKey);
  const pub = Buffer.from(jwk.x!, "base64url");
  const seed = Buffer.from(jwk.d!, "base64url");
  const pubBlob = Buffer.concat([str("ssh-ed25519"), str(pub)]);
  const check = Buffer.from(crypto.getRandomValues(new Uint8Array(4)));
  let priv = Buffer.concat([check, check, str("ssh-ed25519"), str(pub), str(Buffer.concat([seed, pub])), str(comment)]);
  for (let i = 1; priv.length % 8; i++) priv = Buffer.concat([priv, Buffer.from([i])]);
  const blob = Buffer.concat([Buffer.from("openssh-key-v1\0"), str("none"), str("none"), str(""), u32(1), str(pubBlob), str(priv)]);
  const b64 = blob.toString("base64").replace(/(.{70})/g, "$1\n");
  return {
    publicKey: `ssh-ed25519 ${pubBlob.toString("base64")}`,
    privateKey: `-----BEGIN OPENSSH PRIVATE KEY-----\n${b64}${b64.endsWith("\n") ? "" : "\n"}-----END OPENSSH PRIVATE KEY-----\n`,
  };
}

async function onClient(client: LiveClient, msg: Ext, ctx: FeatureCtx) {
  const hub = hubOf(ctx);
  const b = (msg.body ?? {}) as { machineId?: string } & Partial<NetConnect>;
  if (msg.type === "close") {
    if (typeof b.chan === "number") hub.closeClient(client, b.chan);
    return;
  }
  if (msg.type !== "connect") throw new Error(`unknown net request ${msg.type}`);
  if (!b.machineId || !(await machineFor(ctx, b.machineId, client.principal))) throw new Error("no such machine");
  if (typeof b.chan !== "number") throw new Error("connect needs chan");
  // The machine's own ports, or (the Cloud browser, capability `netEgress`) a host its network reaches: the
  // machine resolves the name and refuses what a tunnel may not reach (apps/machine/src/ext/net.ts `tunnelTarget`).
  const host = typeof b.host === "string" && b.host.length <= 253 ? b.host : undefined;
  const body = b.target === "ssh" ? { target: "ssh" as const } : { port: Number(b.port), ...(host ? { host } : {}) };
  replyClient(client, msg, await hub.openForClient<NetConnected>(client, b.machineId, b.chan, "connect", body));
}

const HOP = new Set(["connection", "keep-alive", "transfer-encoding", "upgrade", "proxy-authenticate", "proxy-authorization", "te", "trailer", "set-cookie"]);

async function preview(ctx: FeatureCtx, id: string, port: number, req: Request, url: URL): Promise<Response> {
  const s = hubOf(ctx).openLocal(id);
  let pending = 0;
  let ctl!: ReadableStreamDefaultController<Uint8Array>;
  const ack = () => {
    if (pending && (ctl.desiredSize ?? 0) > 0) {
      s.end.consume(pending);
      pending = 0;
    }
  };
  const body = new ReadableStream<Uint8Array>(
    {
      start(c) {
        ctl = c;
        s.end.onData(
          (d) => {
            c.enqueue(new Uint8Array(d));
            pending += d.length;
            ack();
          },
          () => {
            c.close();
            s.close();
          },
        );
        void s.closed.then((b) => {
          if (typeof b.error === "string") c.error(new Error(b.error));
        });
      },
      pull: ack,
      cancel: () => s.close(),
    },
    new ByteLengthQueuingStrategy({ highWaterMark: STREAM_WINDOW / 2 }),
  );
  const headers: Record<string, string> = {};
  for (const k of ["accept", "accept-language", "range", "if-none-match", "if-modified-since", "user-agent"]) {
    const v = req.headers.get(k);
    if (v) headers[k] = v;
  }
  let r: NetHttpStarted;
  try {
    r = await ctx.requestMachine<NetHttpStarted>(id, NET_NS, "http", { chan: s.chan, port, path: url.searchParams.get("path") ?? "/", headers }, 30_000);
  } catch (e) {
    s.close();
    return json({ error: (e as Error).message }, 502);
  }
  const out = new Headers();
  for (const [k, v] of Object.entries(r.headers)) if (!HOP.has(k.toLowerCase())) out.set(k, v);
  // The page comes from the machine but is served from this origin: give it an opaque one, so
  // its scripts cannot act as the signed-in user here. (A per-machine preview host comes with a deployed control plane.)
  out.set("content-security-policy", "sandbox allow-scripts allow-forms allow-popups");
  out.set("x-content-type-options", "nosniff");
  const empty = r.status === 204 || r.status === 304;
  if (empty) s.close();
  return new Response(empty ? null : body, { status: r.status, headers: out });
}

export const netFeature: Feature = {
  name: "net",
  binNs: NET_NS,
  routes(ctx): Routes {
    return {
      "POST /v1/machines/:id/ssh": async (req, rc) => {
        const id = req.params.id!;
        if (!(await machineFor(ctx, id, rc.principal))) return json({ error: "not found" }, 404);
        const b = (await req.json().catch(() => ({}))) as { publicKey?: string; ttlSec?: number };
        const made = b.publicKey ? null : await generateSshKey(`cloud-ts:${id}`);
        const publicKey = (b.publicKey ?? made!.publicKey).trim();
        try {
          const a = await ctx.requestMachine<SshAuthorized>(id, NET_NS, "ssh.authorize", { publicKey, ttlSec: b.ttlSec ?? 300 }, 30_000);
          const host = `cloud-ts-${id}`;
          return json({ ...a, machineId: id, host, publicKey, privateKey: made?.privateKey, knownHosts: a.hostKey ? `${host} ${a.hostKey}\n` : "" } satisfies SshAccess);
        } catch (e) {
          return json({ error: (e as Error).message }, 400);
        }
      },
      "GET /v1/machines/:id/preview/:port": async (req, rc) => {
        const id = req.params.id!;
        const port = Number(req.params.port);
        if (!(await machineFor(ctx, id, rc.principal))) return json({ error: "not found" }, 404);
        if (!Number.isInteger(port) || port < 1 || port > 65535) return json({ error: "bad port" }, 400);
        return preview(ctx, id, port, req, rc.url);
      },
    };
  },
  onClientExt(client, msg, ctx) {
    if (msg.ns !== NET_NS) return;
    void onClient(client, msg, ctx).catch((e) => replyClient(client, msg, { error: (e as Error).message }));
  },
  onClientBin: (client, payload, ctx) => hubOf(ctx).onClientBin(client, payload),
  onMachineBin: (machineId, payload, ctx) => hubOf(ctx).onMachineBin(machineId, payload),
  onMachineExt(machineId, msg, ctx) {
    if (msg.ns === NET_NS) hubOf(ctx).onMachineExt(machineId, msg);
  },
  onClientClose: (client, ctx) => hubOf(ctx).onClientClose(client),
  hasActivity: (machineId, ctx) => hubOf(ctx).hasStreams(machineId),
};
