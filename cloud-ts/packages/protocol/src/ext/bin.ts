// Binary frames, next to the JSON `Ext` envelope, on every socket in both directions. They carry
// byte streams (terminal bytes, file contents, TCP tunnels) with no JSON and no base64 on the
// hot path. Two layers:
//
//   outer  [u8 nsLen][ns ascii][payload]             routed by namespace, like Ext.ns
//   inner  [u8 kind][u32 chan][f64 offset][bytes]    a multiplexed stream within one namespace
//
// A stream is opened and closed with JSON Ext messages (they carry the `chan`); only its bytes
// and its flow-control acks travel as binary frames. `offset` is the position of the first
// byte in the stream (DATA), the count of bytes the receiver has consumed (ACK), or the total
// length (END). Offsets let a receiver drop duplicates and notice a gap after a reconnect.

const nsBytes = new Map<string, Uint8Array>();

export function binFrame(ns: string, payload: Uint8Array): Uint8Array<ArrayBuffer> {
  let h = nsBytes.get(ns);
  if (!h) {
    h = Uint8Array.from(ns, (c) => c.charCodeAt(0));
    nsBytes.set(ns, h);
  }
  const out: Uint8Array<ArrayBuffer> = new Uint8Array(1 + h.length + payload.length);
  out[0] = h.length;
  out.set(h, 1);
  out.set(payload, 1 + h.length);
  return out;
}

/** The payload is a view into `raw`, not a copy. */
export function binParse(raw: Uint8Array): { ns: string; payload: Uint8Array } | null {
  const n = raw[0];
  if (n === undefined || raw.length < 1 + n) return null;
  let ns = "";
  for (let i = 1; i <= n; i++) ns += String.fromCharCode(raw[i]!);
  return { ns, payload: raw.subarray(1 + n) };
}

export const DATA = 1;
export const ACK = 2;
export const END = 3;
export const STREAM_HEADER = 13;
/** Bytes a sender may have in flight (sent, not yet acked) per stream. */
export const STREAM_WINDOW = 1 << 20;
export const STREAM_CHUNK = 64 * 1024;

export type StreamFrame = { kind: number; chan: number; offset: number; data: Uint8Array };

export function streamFrame(kind: number, chan: number, offset: number, data?: Uint8Array): Uint8Array {
  const out = new Uint8Array(STREAM_HEADER + (data?.length ?? 0));
  const v = new DataView(out.buffer);
  out[0] = kind;
  v.setUint32(1, chan);
  v.setFloat64(5, offset);
  if (data) out.set(data, STREAM_HEADER);
  return out;
}

/** `data` is a view into `p`, not a copy. */
export function streamParse(p: Uint8Array): StreamFrame | null {
  if (p.length < STREAM_HEADER) return null;
  const v = new DataView(p.buffer, p.byteOffset, p.byteLength);
  return { kind: p[0]!, chan: v.getUint32(1), offset: v.getFloat64(5), data: p.subarray(STREAM_HEADER) };
}

export function getChan(p: Uint8Array): number {
  return p.length < STREAM_HEADER ? -1 : new DataView(p.buffer, p.byteOffset, p.byteLength).getUint32(1);
}

/** Rewrites the channel in place (a relay maps a client's channel to the machine's). */
export function setChan(p: Uint8Array, chan: number) {
  new DataView(p.buffer, p.byteOffset, p.byteLength).setUint32(1, chan);
}

export function randomChan(): number {
  return crypto.getRandomValues(new Uint32Array(1))[0]!;
}

/**
 * One end of a duplex byte stream with credit-based flow control. Outbound: `write` queues,
 * and at most `window` bytes are in flight until the peer acks them. Inbound: `onData` gets
 * the bytes, and `consume(n)` acks them once they are really handled (written to disk, to a
 * socket, to the screen), so a slow consumer slows the producer through every hop.
 */
export class StreamEnd {
  private q: Uint8Array[] = [];
  private qBytes = 0;
  private sent = 0;
  private peerAcked = 0;
  private ending = false;
  private endSent = false;
  private waiters: (() => void)[] = [];
  private flushWaiters: (() => void)[] = [];
  private consumed = 0;
  private ackSent = 0;
  private early: Uint8Array[] | null = [];
  private earlyEnd = false;
  private dataCb: ((d: Uint8Array) => void) | null = null;
  private endCb: (() => void) | null = null;
  /** Called when the outbound queue is back under the window after `write` returned false. */
  onDrain?: () => void;
  private blocked = false;
  closed = false;

  constructor(
    readonly chan: number,
    private readonly tx: (payload: Uint8Array) => unknown,
    readonly window = STREAM_WINDOW,
  ) {}

  /** Inbound bytes. Frames that arrived before the handler was set are delivered first. */
  onData(cb: (d: Uint8Array) => void, onEnd?: () => void) {
    this.dataCb = cb;
    this.endCb = onEnd ?? null;
    const early = this.early ?? [];
    this.early = null;
    for (const d of early) cb(d);
    if (this.earlyEnd) onEnd?.();
  }

  /** Queue bytes for the peer. False: wait for `ready()` (or onDrain) before writing more. */
  write(data: Uint8Array): boolean {
    if (this.closed || this.ending) return false;
    if (data.length) {
      this.q.push(data);
      this.qBytes += data.length;
    }
    this.pump();
    const ok = this.qBytes < this.window;
    if (!ok) this.blocked = true;
    return ok;
  }

  /** Resolves once the outbound queue is under the window (at once when it already is). */
  ready(): Promise<void> {
    if (this.qBytes < this.window || this.closed) return Promise.resolve();
    return new Promise((res) => this.waiters.push(res));
  }

  /** Resolves once everything queued has been handed to the transport (the window may hold it back). */
  flushed(): Promise<void> {
    if (!this.q.length || this.closed) return Promise.resolve();
    return new Promise((res) => this.flushWaiters.push(res));
  }

  /** Half-close: END goes out after everything queued. */
  end() {
    this.ending = true;
    this.pump();
  }

  get buffered() {
    return this.qBytes;
  }

  private pump() {
    while (this.q.length && this.sent - this.peerAcked < this.window) {
      const c = this.q[0]!;
      const n = Math.min(c.length, STREAM_CHUNK, this.window - (this.sent - this.peerAcked));
      this.tx(streamFrame(DATA, this.chan, this.sent, n === c.length ? c : c.subarray(0, n)));
      this.sent += n;
      this.qBytes -= n;
      if (n === c.length) this.q.shift();
      else this.q[0] = c.subarray(n);
    }
    if (!this.q.length && this.ending && !this.endSent) {
      this.endSent = true;
      this.tx(streamFrame(END, this.chan, this.sent));
    }
    if (!this.q.length) for (const w of this.flushWaiters.splice(0)) w();
    if (this.qBytes < this.window) {
      for (const w of this.waiters.splice(0)) w();
      if (this.blocked) {
        this.blocked = false;
        this.onDrain?.();
      }
    }
  }

  /** Hand an inbound frame of this channel to the end. */
  feed(f: StreamFrame) {
    if (this.closed) return;
    if (f.kind === DATA) {
      if (this.dataCb) this.dataCb(f.data);
      else this.early?.push(new Uint8Array(f.data));
    } else if (f.kind === ACK) {
      if (f.offset > this.peerAcked) this.peerAcked = Math.min(f.offset, this.sent);
      this.pump();
    } else if (f.kind === END) {
      if (this.endCb) this.endCb();
      else this.earlyEnd = true;
    }
  }

  /** Ack `n` inbound bytes as handled. Acks are batched to a quarter window. */
  consume(n: number) {
    this.consumed += n;
    if (this.closed || this.consumed - this.ackSent < this.window / 4) return;
    this.ackSent = this.consumed;
    this.tx(streamFrame(ACK, this.chan, this.consumed));
  }

  /** Stop: nothing more is sent, and writers waiting on `ready()` are released. */
  close() {
    this.closed = true;
    this.q = [];
    this.qBytes = 0;
    for (const w of this.waiters.splice(0)) w();
    for (const w of this.flushWaiters.splice(0)) w();
  }
}
