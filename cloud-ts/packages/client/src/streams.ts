// Client side of the binary stream channels (terminals, tunnels) on /v1/live. Runtime-neutral:
// the web app, the tunnel CLI, tests and benches use the same code. It opens its own socket,
// so a page's JSON-only live socket is left alone.

import type { Ext } from "@cloud-ts/protocol";
import {
  ACK,
  DATA,
  StreamEnd,
  TERM_NS,
  binFrame,
  binParse,
  randomChan,
  streamFrame,
  streamParse,
  type StreamFrame,
  type TermAttached,
  type TermInfo,
  type TermOpen,
} from "@cloud-ts/protocol/ext/index";

export type StreamClientOpts = {
  baseUrl: string; // http(s)://host
  token?: string;
  /** The team to act in and a dev build's data space, as `?team=` and `?space=` (index.ts ClientOpts). */
  team?: string;
  space?: string;
  /** The account the page was opened for, as `?as=` (index.ts ClientOpts). */
  as?: string;
  /** Extra query string for the socket URL (a page passes location.search). */
  query?: string;
  /** Redial after a drop (default true). */
  reconnect?: boolean;
  /** How long it waits before it redials, by the closes since the socket last said anything (default 300 ms). */
  retryMs?: (closes: number) => number;
  /** Told each time the socket closes without `close()`, also when a dial was refused. */
  onDrop?: () => void;
};

type ChanHandlers = {
  frame(f: StreamFrame): void;
  close(body: Record<string, unknown>): void;
  /** The socket dropped. Without it the channel is closed with `{ error: "disconnected" }`. */
  disconnect?(): void;
};
type Reply = (body: unknown, error?: Error) => void;

export class StreamClient {
  private ws: WebSocket | null = null;
  private waiters = new Map<string, Reply>();
  private chans = new Map<string, ChanHandlers>();
  private openCbs = new Set<() => void>();
  private readyWaiters: (() => void)[] = [];
  private seq = 0;
  private closes = 0;
  connected = false;
  closed = false;

  constructor(readonly o: StreamClientOpts) {
    this.dial();
  }

  private dial() {
    const u = new URL(`${this.o.baseUrl.replace(/\/+$/, "").replace(/^http/, "ws")}/v1/live`);
    for (const [k, v] of new URLSearchParams(this.o.query ?? "")) u.searchParams.set(k, v);
    if (this.o.token) u.searchParams.set("token", this.o.token);
    if (this.o.team) u.searchParams.set("team", this.o.team);
    if (this.o.space) u.searchParams.set("space", this.o.space);
    if (this.o.as) u.searchParams.set("as", this.o.as);
    const ws = new WebSocket(u);
    ws.binaryType = "arraybuffer";
    this.ws = ws;
    ws.onopen = () => {
      this.connected = true;
      for (const r of this.readyWaiters.splice(0)) r();
      for (const cb of [...this.openCbs]) cb();
    };
    ws.onmessage = (e) => {
      this.closes = 0;
      if (typeof e.data !== "string") {
        const b = binParse(new Uint8Array(e.data as ArrayBuffer));
        const f = b && streamParse(b.payload);
        if (f) this.chans.get(`${b!.ns}:${f.chan}`)?.frame(f);
        return;
      }
      const m = JSON.parse(e.data) as Ext | { op: string };
      if (m.op !== "ext") return;
      const x = m as Ext;
      if (x.id && x.type.endsWith(".result")) {
        const w = this.waiters.get(x.id);
        if (!w) return;
        this.waiters.delete(x.id);
        const err = (x.body as { error?: unknown } | null)?.error;
        return typeof err === "string" ? w(undefined, new Error(err)) : w(x.body);
      }
      if (x.type === "close") {
        const body = (x.body ?? {}) as Record<string, unknown> & { chan: number };
        const key = `${x.ns}:${body.chan}`;
        const h = this.chans.get(key);
        this.chans.delete(key);
        h?.close(body);
      }
    };
    ws.onclose = () => {
      if (this.ws !== ws) return;
      this.connected = false;
      this.ws = null;
      for (const [id, w] of [...this.waiters]) {
        this.waiters.delete(id);
        w(undefined, new Error("disconnected"));
      }
      for (const [key, h] of [...this.chans]) {
        if (h.disconnect) h.disconnect();
        else {
          this.chans.delete(key);
          h.close({ error: "disconnected" });
        }
      }
      if (!this.closed) this.o.onDrop?.();
      if (!this.closed && this.o.reconnect !== false) setTimeout(() => !this.closed && this.dial(), this.o.retryMs?.(++this.closes) ?? 300);
    };
    ws.onerror = () => {};
  }

  /** Resolves when the socket is open. */
  ready(): Promise<void> {
    if (this.connected) return Promise.resolve();
    return new Promise((res) => this.readyWaiters.push(res));
  }

  /** Runs on every (re)connect. Returns the unsubscribe. */
  onOpen(cb: () => void): () => void {
    this.openCbs.add(cb);
    return () => this.openCbs.delete(cb);
  }

  /**
   * Ext request whose answer is handled inside the socket's message callback, before any
   * later frame is looked at (a stream's first bytes may follow its answer immediately).
   */
  request(ns: string, type: string, body: unknown, reply: Reply) {
    if (!this.connected || !this.ws) return reply(undefined, new Error("disconnected"));
    const id = `c${++this.seq}`;
    this.waiters.set(id, reply);
    this.ws.send(JSON.stringify({ op: "ext", ns, type, id, body } satisfies Ext));
  }

  async ext<T = unknown>(ns: string, type: string, body?: unknown): Promise<T> {
    await this.ready();
    return new Promise<T>((res, rej) => this.request(ns, type, body, (b, e) => (e ? rej(e) : res(b as T))));
  }

  sendBin(ns: string, payload: Uint8Array): boolean {
    if (!this.connected || !this.ws) return false;
    this.ws.send(binFrame(ns, payload));
    return true;
  }

  channel(ns: string, chan: number, h: ChanHandlers) {
    this.chans.set(`${ns}:${chan}`, h);
  }
  release(ns: string, chan: number) {
    this.chans.delete(`${ns}:${chan}`);
  }

  /** A generic flow-controlled byte stream, opened by the Ext request `type` (the body gets a `chan`). */
  async stream<T = unknown>(ns: string, type: string, body: object) {
    await this.ready();
    const chan = randomChan();
    const end = new StreamEnd(chan, (p) => this.sendBin(ns, p));
    let done!: (b: Record<string, unknown>) => void;
    const closed = new Promise<Record<string, unknown>>((res) => (done = res));
    this.channel(ns, chan, {
      frame: (f) => end.feed(f),
      close: (b) => {
        end.close();
        done(b);
      },
    });
    const close = () => {
      if (!this.chans.has(`${ns}:${chan}`)) return;
      this.release(ns, chan);
      end.close();
      if (this.connected) this.ws!.send(JSON.stringify({ op: "ext", ns, type: "close", body: { chan } } satisfies Ext));
      done({ local: true });
    };
    try {
      const result = await this.ext<T>(ns, type, { ...body, chan });
      return { chan, end, result, closed, close };
    } catch (e) {
      this.release(ns, chan);
      throw e;
    }
  }

  close() {
    this.closed = true;
    this.ws?.close();
  }
}

export type TermState = "connecting" | "attached" | "disconnected" | "exited" | "error";
export type TermHandlers = {
  /** Output bytes. Call `done` once they are rendered: that acks them (backpressure to the machine). */
  data(bytes: Uint8Array, done: () => void): void;
  /** A scrollback replay starts: clear the screen first. */
  reset?(): void;
  exit?(code: number | null): void;
  state?(s: TermState, detail?: string): void;
};
export type TermSessionOpts = { machineId: string; termId: string; cols?: number; rows?: number; create?: TermOpen | boolean };

const enc = new TextEncoder();

/**
 * One viewer of a terminal. It tracks the next output offset it expects, so after a socket
 * drop it resumes exactly where it was, drops bytes it already has, and re-attaches when it
 * sees a gap. The terminal itself keeps running on the machine when the viewer goes away.
 */
export class TermSession {
  readonly chan = randomChan();
  /** Next output offset expected; -1 before the first attach. */
  next = -1;
  info: TermInfo | null = null;
  private attaching = false;
  private ended = false;
  private rendered = 0;
  private ackSent = 0;
  private ackTimer: ReturnType<typeof setTimeout> | null = null;
  private inputOffset = 0;
  private early: Uint8Array[] = [];
  private epoch = 0; // bumps on every (re)attach; render callbacks from an older one are ignored
  private offOpen: () => void;

  constructor(
    readonly client: StreamClient,
    readonly o: TermSessionOpts,
    private readonly h: TermHandlers,
  ) {
    client.channel(TERM_NS, this.chan, {
      frame: (f) => this.onFrame(f),
      close: (b) => {
        this.ended = true;
        this.offOpen();
        if (b.exited) {
          this.h.exit?.((b.code as number | null) ?? null);
          this.h.state?.("exited");
        } else this.h.state?.("error", String(b.error ?? "closed"));
      },
      disconnect: () => {
        this.attaching = false;
        this.h.state?.("disconnected");
      },
    });
    this.offOpen = client.onOpen(() => this.attach());
    this.h.state?.("connecting");
    if (client.connected) this.attach();
  }

  private attach() {
    if (this.attaching || this.ended) return;
    this.attaching = true;
    const { machineId, termId, cols, rows, create } = this.o;
    const body = { machineId, termId, chan: this.chan, since: this.next >= 0 ? this.next : undefined, cols, rows, create };
    this.client.request(TERM_NS, "attach", body, (b, err) => {
      this.attaching = false;
      if (this.ended) return;
      if (err) {
        if (err.message !== "disconnected") {
          this.ended = true;
          this.h.state?.("error", err.message);
        }
        return;
      }
      const r = b as TermAttached;
      this.info = r.info;
      if (r.reset) this.h.reset?.();
      this.epoch++;
      this.next = this.rendered = this.ackSent = r.start;
      this.h.state?.("attached");
      for (const d of this.early.splice(0)) this.write(d);
    });
  }

  private onFrame(f: StreamFrame) {
    // Frames from before the (re)attach answer belong to the old cursor: the machine sends again from `start`.
    if (f.kind !== DATA || this.attaching || this.next < 0) return;
    if (f.offset > this.next) return this.attach(); // a gap: ask again from what we have
    const skip = this.next - f.offset;
    if (skip >= f.data.length) return this.ack(true); // a duplicate after a resend: say where we are
    const bytes = skip ? f.data.subarray(skip) : f.data;
    const end = (this.next += bytes.length);
    const epoch = this.epoch;
    this.h.data(bytes, () => {
      if (epoch !== this.epoch || end <= this.rendered) return;
      this.rendered = end;
      this.ack(this.rendered - this.ackSent >= 64 * 1024);
    });
  }

  private ack(now: boolean) {
    const send = () => {
      this.ackTimer = null;
      if (this.ended) return;
      this.ackSent = this.rendered;
      this.client.sendBin(TERM_NS, streamFrame(ACK, this.chan, this.rendered));
    };
    if (now) {
      if (this.ackTimer) clearTimeout(this.ackTimer);
      send();
    } else if (!this.ackTimer) this.ackTimer = setTimeout(send, 30);
  }

  /**
   * Keystrokes and pastes: one small binary frame each, no JSON. Input typed before the first
   * attach is kept and sent then; input typed while the socket is down is dropped.
   */
  write(data: string | Uint8Array) {
    const bytes = typeof data === "string" ? enc.encode(data) : data;
    if (this.next < 0) return void this.early.push(new Uint8Array(bytes));
    if (this.client.sendBin(TERM_NS, streamFrame(DATA, this.chan, this.inputOffset, bytes))) this.inputOffset += bytes.length;
  }

  /** Resolves once the machine has applied the size. */
  async resize(cols: number, rows: number): Promise<void> {
    if (this.o.cols === cols && this.o.rows === rows) return;
    this.o.cols = cols;
    this.o.rows = rows;
    if (this.ended || this.next < 0) return; // the attach carries the size
    await this.client.ext(TERM_NS, "resize", { machineId: this.o.machineId, termId: this.o.termId, cols, rows }).catch(() => {});
  }

  /** Stop viewing. The terminal keeps running; attach again later with the same termId. */
  detach() {
    if (this.ackTimer) clearTimeout(this.ackTimer);
    this.offOpen();
    this.client.release(TERM_NS, this.chan);
    if (!this.ended && this.client.connected) void this.client.ext(TERM_NS, "detach", { chan: this.chan }).catch(() => {});
    this.ended = true;
  }

  /** End the terminal's process. */
  kill() {
    return this.client.ext(TERM_NS, "kill", { machineId: this.o.machineId, termId: this.o.termId });
  }
}
