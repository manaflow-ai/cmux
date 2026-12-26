import { compileFile } from "../wasm-file.ts";
import { agree, base64Url, type DeviceKey, unbase64 } from "./key.ts";
import init, { RemoteWebClient } from "./remote-web/cmux_remote_web.js";
import file from "./remote-web/cmux_remote_web_bg.wasm.gz" with { type: "file" };

// One encrypted circuit to one of the person's own machines, and the JSON lines of its cmux
// session on it. The host and the relay between carry records they cannot read. A circuit that
// ended is over: mac.ts dials another.

export type End =
  /** The socket went away, or never opened: a browser does not say why. */
  | { k: "lost" }
  /** The machine answered, and said no. */
  | { k: "refused"; code: string; text: string }
  /** The host ended it because the sign-in is gone. */
  | { k: "signed-out" };

const HELLO = '{"service":"cmux-tui","target":"session"}';
/** The host's close for a session that ended (cmux-platform docs/cloud-web.md). */
export const SIGNED_OUT = 4401;
const MOST_LINE = 32 * 1024 * 1024;
const PIECE = 1024 * 1024;

let loading: Promise<unknown> | null = null;
const loaded = () =>
  (loading ??= compileFile(file, "cmux_remote_web_bg.wasm")
    .then((module_or_path) => init({ module_or_path }))
    .catch((error: unknown) => {
      loading = null;
      throw error;
    }));

/** Whole lines out of bytes that come cut anywhere. */
export class Lines {
  private parts: Uint8Array[] = [];
  private size = 0;
  constructor(private readonly most = MOST_LINE) {}
  push(bytes: Uint8Array): string[] {
    const lines: string[] = [];
    for (let at = 0; at < bytes.length; ) {
      const end = bytes.indexOf(10, at);
      const part = bytes.subarray(at, end < 0 ? undefined : end);
      this.size += part.length;
      if (this.size > this.most) throw new Error("the machine sent a line that is too long");
      this.parts.push(part);
      if (end < 0) break;
      const whole = new Uint8Array(this.size);
      let filled = 0;
      for (const p of this.parts) {
        whole.set(p, filled);
        filled += p.length;
      }
      this.parts = [];
      this.size = 0;
      if (whole.length) lines.push(new TextDecoder().decode(whole));
      at = end + 1;
    }
    return lines;
  }
}

export type CircuitHandlers = { open(): void; line(text: string): void; end(why: End): void };

export class Circuit {
  private ws: WebSocket | null = null;
  private client: RemoteWebClient | null = null;
  private readonly lines = new Lines();
  private asked = false;
  private opened = false;
  private over = false;

  constructor(
    private readonly to: { machine: string; peerKey: string; origin: string; user: string },
    private readonly key: DeviceKey,
    private readonly h: CircuitHandlers,
  ) {
    void this.dial().catch((error: unknown) => {
      console.error(error);
      this.end({ k: "refused", code: "page", text: "This browser could not start the encrypted connection." });
    });
  }

  private async dial() {
    await loaded();
    if (this.over) return;
    const session = crypto.getRandomValues(new Uint8Array(16));
    const client = RemoteWebClient.circuit(this.key.publicKey, unbase64(this.to.peerKey), session, "Browser");
    this.client = client;
    const url = new URL(`${this.to.origin.replace(/^http/, "ws")}/v1/own/machines/${encodeURIComponent(this.to.machine)}/connect`);
    url.searchParams.set("device", base64Url(this.key.publicKey));
    url.searchParams.set("as", this.to.user);
    const ws = new WebSocket(url);
    ws.binaryType = "arraybuffer";
    this.ws = ws;
    ws.onopen = () => this.work(() => client.start());
    ws.onmessage = (e: MessageEvent<unknown>) => {
      if (e.data instanceof ArrayBuffer) this.take(new Uint8Array(e.data));
      else this.end({ k: "lost" });
    };
    ws.onclose = (e) => this.end(e.code === SIGNED_OUT ? { k: "signed-out" } : { k: "lost" });
  }

  /** Runs `step` on the client, sends what came of it, and ends the circuit on an error. */
  private work(step: (client: RemoteWebClient) => void) {
    const client = this.client;
    if (this.over || !client) return;
    try {
      step(client);
      for (let record = client.nextOutbound(); record; record = client.nextOutbound()) this.ws?.send(new Uint8Array(record));
    } catch (error) {
      this.end(refusal(String(error)));
    }
  }

  private take(record: Uint8Array) {
    this.work((client) => {
      client.receive(record);
      const peer = client.machineEphemeral();
      if (peer) {
        // The machine proved it is the one the platform named, and waits for this browser's proof.
        agree(this.key, peer).then(
          (shared) => this.work((c) => c.agree(shared)),
          () => this.end({ k: "refused", code: "page", text: "This browser's key could not be used." }),
        );
        return;
      }
      if (!this.asked && client.state() === "circuit") {
        this.asked = true;
        client.openService(HELLO);
        return;
      }
      const no = client.serviceRefused();
      if (no !== undefined) return this.end(serviceRefusal(no));
      if (!this.opened && client.serviceOpen()) {
        this.opened = true;
        this.h.open();
      }
      for (let bytes = client.nextBytes(); bytes; bytes = client.nextBytes())
        for (const line of this.lines.push(bytes)) if (!this.over) this.h.line(line);
    });
  }

  /** Sends one line. False when the circuit is not open. */
  send(line: string): boolean {
    if (!this.opened || this.over) return false;
    const bytes = new TextEncoder().encode(`${line}\n`);
    for (let at = 0; at < bytes.length; at += PIECE) this.work((client) => client.sendBytes(bytes.subarray(at, at + PIECE)));
    return !this.over;
  }

  /** Ends it from this side, without a word to the handlers. */
  close() {
    if (this.over) return;
    this.over = true;
    this.ws?.close();
    this.free();
  }

  private end(why: End) {
    if (this.over) return;
    this.close();
    this.h.end(why);
  }

  private free() {
    const client = this.client;
    this.client = null;
    // Not in the middle of one of its own calls.
    if (client) queueMicrotask(() => client.free());
  }
}

function refusal(said: string): End {
  if (said.includes("daemon rejected device")) return { k: "refused", code: "unknown_browser", text: "This Mac does not know this browser." };
  if (said.includes("daemon key did not match")) return { k: "refused", code: "wrong_key", text: "Something else answered in place of this Mac. Nothing was sent to it." };
  console.warn("the circuit failed:", said);
  return { k: "lost" };
}
function serviceRefusal(said: string): End {
  const [, code = "refused", text = said] = /^([\w.]+): (.*)$/s.exec(said) ?? [];
  return { k: "refused", code, text: code === "consent_required" ? "Signed-in browsers are off on this Mac." : `This Mac refused: ${text}` };
}
