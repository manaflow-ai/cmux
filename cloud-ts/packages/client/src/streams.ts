// Client side of the binary stream channels (terminals, tunnels) on /v1/live. Runtime-neutral:
// the web app, the tunnel CLI, tests and benches use the same code. It opens its own socket,
// so a page's JSON-only live socket is left alone.

import { KEPT_MAX, Typing, TYPING_NOTES, stillTyped, type Early } from "./typing.ts";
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
  /** Extra query string for the socket URL (a page passes location.search). */
  query?: string;
  /** Redial after a drop (default true). */
  reconnect?: boolean;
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
    const ws = new WebSocket(u);
    ws.binaryType = "arraybuffer";
    this.ws = ws;
    ws.onopen = () => {
      this.connected = true;
      for (const r of this.readyWaiters.splice(0)) r();
      for (const cb of [...this.openCbs]) cb();
    };
    ws.onmessage = (e) => {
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
      if (!this.closed && this.o.reconnect !== false) setTimeout(() => !this.closed && this.dial(), 300);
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
  // Only retry for a machine that negotiated numbered input on this very shell.
  private numbered = false;
  private legacyOffset = 0;
  private retry: ReturnType<typeof setInterval> | undefined;
  // An expired input stream does not end the output viewer. The next deliberate key attaches
  // under the fresh writer name before sending any bytes, without waking for the expiry itself.
  private lostInput = false;
  private readonly typing = new Typing({
    send: (bytes, { at }) => !this.ended && !this.attaching && this.client.sendBin(TERM_NS, streamFrame(DATA, this.chan, at, bytes)),
    reopen: () => {
      if (!this.lostInput) this.attach();
    },
    note: (detail) => {
      if (this.ended) return;
      if (detail !== TYPING_NOTES.lost) return this.fail(detail);
      this.lostInput = true;
      this.early = [];
      this.earlyBytes = 0;
      this.checkInput();
      this.h.state?.("error", detail);
    },
  });
  private early: Early[] = [];
  private earlyBytes = 0;
  private wakeOnInput = false;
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
        if (!b.exited || this.typing.unconfirmed) return this.fail(String(b.error ?? "closed"));
        this.ended = true;
        this.offOpen();
        this.h.exit?.((b.code as number | null) ?? null);
        this.h.state?.("exited");
      },
      disconnect: () => {
        this.attaching = false;
        if (this.typing.unconfirmed && (client.closed || client.o.reconnect === false)) return this.fail("Disconnected.");
        this.h.state?.("disconnected");
      },
    });
    this.offOpen = client.onOpen(() => this.attach());
    this.h.state?.("connecting");
    if (client.connected) this.attach();
  }

  private fail(detail: string) {
    if (this.ended) return;
    const uncertain = this.typing.unconfirmed > 0;
    this.detach();
    this.h.state?.("error", uncertain ? `${detail} ${TYPING_NOTES.lost}` : detail);
  }

  private attach() {
    if (this.attaching || this.ended) return;
    this.attaching = true;
    const { machineId, termId, cols, rows, create } = this.o;
    const body = { machineId, termId, chan: this.chan, since: this.next >= 0 ? this.next : undefined, cols, rows, create: this.info ? false : create, typed: this.typing.from };
    this.client.request(TERM_NS, "attach", body, (b, err) => {
      this.attaching = false;
      if (this.ended) return;
      if (err) {
        if (err.message !== "disconnected") this.fail(err.message);
        return;
      }
      const r = b as TermAttached;
      if (this.info && (this.info.createdAt !== r.info.createdAt || (this.numbered && !r.typed))) return this.fail("The terminal changed.");
      this.info = r.info;
      if (r.reset) this.h.reset?.();
      this.epoch++;
      this.next = this.rendered = this.ackSent = r.start;
      this.wakeOnInput = r.wakeOnInput === true;
      this.numbered = !!r.typed;
      if (r.typed) {
        this.typing.opened(r.typed.at);
        if (this.ended || this.attaching) return;
        this.checkInput();
      }
      this.typeAhead();
      if (!this.ended && !this.lostInput) this.h.state?.("attached");
    });
  }

  private onFrame(f: StreamFrame) {
    if (f.kind === ACK && this.numbered) {
      // A delayed cumulative ACK from before a retry must never roll the cursor back.
      if (f.offset > this.typing.from.from) this.typing.typed(f.offset);
      this.checkInput();
      return;
    }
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

  /** Keep the retry clock stopped while the viewer is idle. */
  private checkInput() {
    if (this.ended || !this.typing.unconfirmed) {
      clearInterval(this.retry);
      this.retry = undefined;
    } else this.retry ??= setInterval(() => this.typing.tick(), 500);
  }

  /** Do not replay anything on older machines that cannot confirm how far they typed. */
  write(data: string | Uint8Array) {
    if (this.ended || !data.length) return;
    if (this.lostInput) {
      this.lostInput = false;
      if (this.client.connected) this.attach();
    }
    const bytes = typeof data === "string" ? enc.encode(data) : data;
    if (this.wakeOnInput) return this.input(bytes, Date.now());
    if ((this.earlyBytes += bytes.length) > KEPT_MAX) return this.fail(TYPING_NOTES.full);
    this.early.push({ data: new Uint8Array(bytes), typed: Date.now() });
    if (this.next < 0 || this.attaching || !this.client.connected || this.early.length > 1) return;
    // Older Control forwards bytes even to a frozen socket. Ask for a usable link first,
    // sharing the request with subsequent writes until the reply. An attach also wakes.
    const epoch = this.epoch;
    this.client.request(TERM_NS, "wake", { machineId: this.o.machineId }, (_, err) => {
      if (this.ended || epoch !== this.epoch) return;
      if (err) return this.fail(err.message);
      if (!this.attaching) this.typeAhead();
    });
  }

  private typeAhead() {
    if (this.early.length && !stillTyped(this.early).length) return this.fail(TYPING_NOTES.late);
    this.earlyBytes = 0;
    for (const { data, typed } of this.early.splice(0)) this.input(data, typed);
  }

  private input(bytes: Uint8Array, typed: number) {
    if (this.ended) return;
    if (this.numbered) {
      this.typing.type(new Uint8Array(bytes), typed);
      this.checkInput();
    } else if (this.attaching || !this.client.sendBin(TERM_NS, streamFrame(DATA, this.chan, this.legacyOffset, bytes))) this.fail(TYPING_NOTES.lost);
    else this.legacyOffset += bytes.length;
  }

  /** Layout changes are passive. Control keeps the latest size for a sleeping machine until it links again. */
  async resize(cols: number, rows: number): Promise<void> {
    if (this.o.cols === cols && this.o.rows === rows) return;
    this.o.cols = cols;
    this.o.rows = rows;
    if (this.ended || !this.client.connected || this.next < 0) return; // the attach carries the size
    // Issue it synchronously, before input in this same turn can overtake it.
    const body = { machineId: this.o.machineId, termId: this.o.termId, cols, rows, wake: false };
    return new Promise<void>((done) => this.client.request(TERM_NS, "resize", body, () => done()));
  }

  /** Stop viewing. The terminal keeps running; attach again later with the same termId. */
  detach() {
    clearInterval(this.retry);
    if (this.ackTimer) clearTimeout(this.ackTimer);
    this.offOpen();
    this.client.release(TERM_NS, this.chan);
    if (!this.ended && this.client.connected) void this.client.ext(TERM_NS, "detach", { chan: this.chan }).catch(() => {});
    this.ended = true;
    this.early = [];
    if (this.typing.unconfirmed) this.typing.restart();
  }

  /** End the terminal's process. */
  kill() {
    return this.client.ext(TERM_NS, "kill", { machineId: this.o.machineId, termId: this.o.termId });
  }
}
