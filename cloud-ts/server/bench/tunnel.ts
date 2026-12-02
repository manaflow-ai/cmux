// A public URL for a control plane on this computer, so real VMs can dial it: a quick tunnel
// from the cloudflared binary to a local port. For benches and tests only; a deployed control
// plane has its own address.

export type Tunnel = { origin: string; port: number; stop(): void };

/** Starts `bin tunnel --url http://127.0.0.1:<port>` and waits for the public origin it prints. */
export async function openTunnel(bin: string, port: number): Promise<Tunnel> {
  // The quick-tunnel service rate-limits: try a few times.
  for (let attempt = 0; attempt < 8; attempt++) {
    if (attempt) await Bun.sleep(20_000);
    const proc = Bun.spawn([bin, "tunnel", "--no-autoupdate", "--url", `http://127.0.0.1:${port}`], { stdout: "ignore", stderr: "pipe" });
    const r = (proc.stderr as ReadableStream<Uint8Array>).getReader();
    const dec = new TextDecoder();
    let buf = "";
    let host = "";
    let over = false;
    void (async () => {
      for (;;) {
        const { value, done } = await r.read();
        if (done) return void (over = true);
        if (host) continue;
        buf += dec.decode(value);
        host = /https:\/\/([a-z0-9-]+\.trycloudflare\.com)/.exec(buf)?.[1] ?? "";
        if (/provisioning failed/.test(buf)) over = true;
      }
    })();
    for (let i = 0; !host && !over && i < 300; i++) await Bun.sleep(100);
    if (host) return { origin: `https://${host}`, port, stop: () => proc.kill() };
    proc.kill();
  }
  throw new Error("the tunnel printed no URL");
}

/** Waits until the tunnel's name resolves and reaches the server behind it (any answer below 500). */
export async function tunnelReady(origin: string, path = "/v1/health", ms = 60_000) {
  for (const end = Date.now() + ms; Date.now() < end; await Bun.sleep(500)) if (await fetch(origin + path).then((r) => r.status < 500, () => false)) return true;
  return false;
}
