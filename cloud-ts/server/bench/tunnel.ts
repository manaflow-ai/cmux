// A public URL for a control plane on this computer, so real VMs can dial it: a quick tunnel
// from the cloudflared binary to a local port. For benches and tests only; a deployed control
// plane has its own address.

export type Tunnel = {
  origin: string;
  port: number;
  /**
   * When (ms since epoch) the tunnel reported trouble with its one connection to the edge. A
   * quick tunnel has a single connection: while it is down every request fails at the edge, and
   * a harness then retries with a backoff. A bench run that overlaps one measured the tunnel.
   */
  drops: number[];
  /** Resolves when the cloudflared process exits (it was stopped, or it died). */
  exited: Promise<number>;
  stop(): void;
};

/**
 * The edge protocol. Default http2 (TCP), which needs no UDP path out of this computer; the
 * tunnels of the earlier runs used QUIC and dropped, though QUIC was never shown to be the cause.
 * CLOUD_TS_TUNNEL_PROTOCOL overrides.
 */
const protocol = () => process.env.CLOUD_TS_TUNNEL_PROTOCOL || "http2";

/** Starts `bin tunnel --url http://127.0.0.1:<port>` and waits for the public origin it prints. */
export async function openTunnel(bin: string, port: number, log?: (line: string) => void): Promise<Tunnel> {
  // The quick-tunnel service rate-limits new tunnels (several started close together get refused
  // for minutes): try for about ten minutes, waiting longer each time.
  for (let attempt = 0; attempt < 12; attempt++) {
    if (attempt) await Bun.sleep(Math.min(20_000 * 1.5 ** (attempt - 1), 90_000));
    const proc = Bun.spawn([bin, "tunnel", "--no-autoupdate", "--protocol", protocol(), "--url", `http://127.0.0.1:${port}`], { stdout: "ignore", stderr: "pipe" });
    const r = (proc.stderr as ReadableStream<Uint8Array>).getReader();
    const dec = new TextDecoder();
    let buf = "";
    let host = "";
    let over = false;
    const drops: number[] = [];
    void (async () => {
      for (;;) {
        const { value, done } = await r.read();
        if (done) return void (over = true);
        if (host) {
          const text = dec.decode(value);
          // (A request the client gave up on, e.g. an agent's extra dial attempt it closed, is not edge trouble: not logged.)
          // Trouble with the edge connection, not with a request to the server behind the tunnel.
          if (/Serve tunnel error|Connection terminated|Failed to dial|Register tunnel error|no recent network activity|Lost connection/.test(text)) drops.push(Date.now());
          if (log) for (const line of text.split("\n")) if (/ (ERR|WRN) |Registered tunnel connection|Unregistered/.test(line) && !/context canceled|ended abruptly/.test(line)) log(`tunnel ${port}: ${line.trim()}`);
          continue;
        }
        buf += dec.decode(value);
        host = /https:\/\/(?!api\.)([a-z0-9-]+\.trycloudflare\.com)/.exec(buf)?.[1] ?? ""; // (api.… is the service, named in its errors)
        if (/provisioning failed/.test(buf)) over = true;
      }
    })();
    for (let i = 0; !host && !over && i < 300; i++) await Bun.sleep(100);
    if (host) return { origin: `https://${host}`, port, drops, exited: proc.exited, stop: () => proc.kill() };
    proc.kill();
  }
  throw new Error("the tunnel printed no URL");
}

/** Waits until the tunnel's name resolves and reaches the server behind it (any answer below 500). */
export async function tunnelReady(origin: string, path = "/v1/health", ms = 60_000) {
  for (const end = Date.now() + ms; Date.now() < end; await Bun.sleep(500)) if (await fetch(origin + path).then((r) => r.status < 500, () => false)) return true;
  return false;
}
