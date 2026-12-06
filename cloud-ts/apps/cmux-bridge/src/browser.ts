import { createHmac, randomBytes, timingSafeEqual } from "node:crypto";
import { type Server, type Socket, createServer } from "node:net";
import { NET_NS, type NetConnected } from "@cloud-ts/protocol/ext/index";
import { StreamClient, type StreamClientOpts } from "../../../packages/client/src/streams.ts";

// The Cloud browser of a Cloud v2 chat: a browser tab on this computer whose localhost is the
// chat's machine. cmux's app already knows how to run such a tab (its Cloud browser store,
// CloudProxyLoopbackOpener.swift): every loopback request of the tab goes to a proxy on
// 127.0.0.1 of this computer as
//
//   CONNECT <host>:<port> HTTP/1.1
//   Proxy-Authorization: CMUX <username>:<nonce>:<hex hmac-sha256(secret, "cmux-client-v1\n<nonce>\n<host>:<port>")>
//
// and the proxy proves itself back with
//
//   HTTP/1.1 200 Connection Established
//   Proxy-Authentication-Info: CMUX <hex hmac-sha256(secret, "cmux-server-v1\n<nonce>\n<host>:<port>")>
//
// A tunnel that does not open is answered `502 Bad Gateway` with `X-Cmux-Reason`, so the app's page can
// say why: `refused` (nothing listens on that port of the machine) or `unreachable` (the machine or
// the control plane did not answer). The app waits for the answer as long as a paused machine takes to wake.
//
// This file is that proxy for Cloud v2. A route names one machine (its username); the bytes go
// to the port on the machine through the control plane's tunnel (`net` `connect`). The proxy only
// ever dials loopback on the machine: the tab's other requests never come here.

export type BrowserRoute = {
  /** Always 127.0.0.1. */
  host: "127.0.0.1";
  port: number;
  /** Names the machine to this proxy; one per machine per bridge run. */
  username: string;
  /** The HMAC secret both sides prove; random per bridge run, never sent on the wire again. */
  password: string;
};

/** Opens a byte tunnel to `port` on `machineId`. */
export type Dial = (machineId: string, port: number) => Promise<Tunnel>;
export type Tunnel = {
  write(data: Uint8Array): boolean;
  onDrain(cb: () => void): void;
  onData(data: (d: Uint8Array, consumed: () => void) => void, end: () => void): void;
  end(): void;
  close(): void;
  closed: Promise<unknown>;
};

const LOOPBACK = new Set(["localhost", "127.0.0.1", "[::1]", "::1"]);
const MAX_HEAD = 16 * 1024;
const HANDSHAKE_MS = 10_000;

const proof = (secret: string, message: string) => createHmac("sha256", secret).update(message).digest("hex");

function sameHex(a: string, b: string): boolean {
  if (!/^[0-9a-f]{64}$/.test(a) || a.length !== b.length) return false;
  return timingSafeEqual(Buffer.from(a, "hex"), Buffer.from(b, "hex"));
}

/** `host:port` of a CONNECT line, when the host is loopback. */
export function loopbackAuthority(authority: string): { host: string; port: number } | undefined {
  const at = authority.lastIndexOf(":");
  if (at <= 0) return undefined;
  const host = authority.slice(0, at).toLowerCase();
  const port = Number(authority.slice(at + 1));
  if (!LOOPBACK.has(host) && !host.endsWith(".localhost")) return undefined;
  if (!Number.isInteger(port) || port < 1 || port > 65535) return undefined;
  return { host, port };
}

/** The tunnels of the control plane's live socket as this proxy's dial. `opts` is read on every connect, so a token kept fresh stays fresh. */
export function streamDial(opts: StreamClientOpts): Dial {
  let client: StreamClient | undefined;
  return async (machineId, port) => {
    client ??= new StreamClient(opts);
    const s = await client.stream<NetConnected>(NET_NS, "connect", { machineId, port });
    return {
      write: (d) => s.end.write(d),
      onDrain: (cb) => {
        s.end.onDrain = cb;
      },
      onData: (data, end) => s.end.onData((d) => data(d, () => s.end.consume(d.length)), end),
      end: () => s.end.end(),
      close: () => s.close(),
      closed: s.closed,
    };
  };
}

/** Why a tunnel did not open, as the app's error page tells it apart. */
export type DialFailure = "refused" | "unreachable";

/** The machine's own words for a port nothing listens on (apps/machine/src/ext/net.ts passes the socket's error). */
export function dialFailure(e: unknown): DialFailure {
  return /ECONNREFUSED|connection refused/i.test(String((e as Error)?.message ?? e)) ? "refused" : "unreachable";
}

export class BrowserProxy {
  private server: Server | undefined;
  private listening: Promise<number> | undefined;
  private readonly secret: string;
  /** username -> machine. */
  private readonly machines = new Map<string, string>();
  private readonly users = new Map<string, string>();

  constructor(
    private readonly dial: Dial,
    private readonly log: (line: string) => void = () => {},
    /**
     * The proxy one computer's bridges share (browser-shared.ts): a secret that outlives this process and
     * usernames that name their machine outright, so a route stays good across the bridges that come and go.
     */
    private readonly shared?: { secret: string; machine: (username: string) => string | undefined },
  ) {
    this.secret = shared?.secret ?? randomBytes(32).toString("hex");
  }

  /** How many tunnels are open now. */
  open = 0;

  /** Listens on `port` (0: any) and keeps this process alive for it; rejects when the port is taken. */
  serve(port: number): Promise<number> {
    return this.listen(port, true);
  }

  /** The route of `machineId`'s localhost, the proxy started on first use. */
  async route(machineId: string): Promise<BrowserRoute> {
    const port = await this.listen();
    let username = this.users.get(machineId);
    if (!username) {
      username = `v2-${randomBytes(8).toString("hex")}`;
      this.users.set(machineId, username);
      this.machines.set(username, machineId);
    }
    return { host: "127.0.0.1", port, username, password: this.secret };
  }

  /** The route already made for `machineId`, if any (nothing starts). */
  known(machineId: string, port: number | undefined): BrowserRoute | undefined {
    const username = this.users.get(machineId);
    return username && port ? { host: "127.0.0.1", port, username, password: this.secret } : undefined;
  }

  close() {
    this.server?.close();
    this.server = undefined;
    this.listening = undefined;
  }

  private listen(port = 0, held = false): Promise<number> {
    this.listening ??= new Promise<number>((resolve, reject) => {
      const server = createServer((sock) => this.accept(sock));
      server.once("error", reject);
      server.listen(port, "127.0.0.1", () => {
        const a = server.address();
        this.server = server;
        if (!held) (server as { unref?: () => void }).unref?.();
        resolve(typeof a === "object" && a ? a.port : 0);
      });
    });
    return this.listening;
  }

  private accept(sock: Socket) {
    let head = Buffer.alloc(0);
    const refuse = (status: string, reason?: DialFailure) => {
      sock.end(`HTTP/1.1 ${status}\r\n${reason ? `X-Cmux-Reason: ${reason}\r\n` : ""}Connection: close\r\nContent-Length: 0\r\n\r\n`);
    };
    const timer = setTimeout(() => sock.destroy(), HANDSHAKE_MS);
    const onHead = (chunk: Buffer) => {
      head = Buffer.concat([head, chunk]);
      const end = head.indexOf("\r\n\r\n");
      if (end < 0) {
        if (head.length > MAX_HEAD) sock.destroy();
        return;
      }
      sock.off("data", onHead);
      sock.pause();
      clearTimeout(timer);
      const rest = head.subarray(end + 4);
      void this.connect(sock, head.subarray(0, end).toString("latin1"), rest, refuse);
    };
    sock.on("data", onHead);
    sock.on("error", () => clearTimeout(timer));
    sock.on("close", () => clearTimeout(timer));
  }

  private async connect(sock: Socket, head: string, rest: Buffer, refuse: (status: string, reason?: DialFailure) => void) {
    const [line = "", ...headers] = head.split("\r\n");
    const [method, authority] = line.split(" ");
    if (method !== "CONNECT" || !authority) return refuse("405 Method Not Allowed");
    const auth = headers.find((h) => h.toLowerCase().startsWith("proxy-authorization:"))?.slice("proxy-authorization:".length).trim() ?? "";
    const [scheme, value = ""] = auth.split(" ");
    const [username = "", nonce = "", client = ""] = value.split(":");
    const machineId = this.shared ? this.shared.machine(username) : this.machines.get(username);
    if (scheme !== "CMUX" || !machineId || !/^[0-9a-f]{16,128}$/.test(nonce) || !sameHex(client, proof(this.secret, `cmux-client-v1\n${nonce}\n${authority}`)))
      return refuse("407 Proxy Authentication Required");
    const target = loopbackAuthority(authority);
    if (!target) return refuse("403 Forbidden");
    let tunnel: Tunnel;
    try {
      tunnel = await this.dial(machineId, target.port);
    } catch (e) {
      this.log(`browser: ${machineId}:${target.port}: ${(e as Error).message}`);
      return refuse("502 Bad Gateway", dialFailure(e));
    }
    if (sock.destroyed) return tunnel.close();
    this.open++;
    sock.once("close", () => this.open--);
    sock.write(`HTTP/1.1 200 Connection Established\r\nProxy-Authentication-Info: CMUX ${proof(this.secret, `cmux-server-v1\n${nonce}\n${authority}`)}\r\n\r\n`);
    if (rest.length) tunnel.write(rest);
    sock.on("data", (d: Buffer) => {
      if (!tunnel.write(d)) sock.pause();
    });
    tunnel.onDrain(() => sock.resume());
    sock.on("end", () => tunnel.end());
    sock.on("close", () => tunnel.close());
    sock.on("error", () => tunnel.close());
    tunnel.onData(
      (d, consumed) => void sock.write(d, consumed),
      () => sock.end(),
    );
    void tunnel.closed.then(() => sock.destroy());
    sock.resume();
  }
}
