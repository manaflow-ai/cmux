// Terminals on the machine. Each terminal is a PTY plus a scrollback ring of its raw output,
// addressed by absolute byte offset. A viewer is only a cursor into that ring, which makes
// replay for a new viewer, exact resume after a reconnect, coalescing and backpressure one
// mechanism: the pump sends each viewer the bytes between its cursor and the head, at most a
// window ahead of what it has acked. A terminal belongs to the machine, not to a viewer, so
// it survives client disconnects, link drops and pause/resume.

import { stat } from "node:fs/promises";
import { isAbsolute, join, resolve } from "node:path";
import type { Ext } from "@cloud-ts/protocol";
import { newId } from "@cloud-ts/protocol";
import {
  ACK,
  DATA,
  STREAM_CHUNK,
  STREAM_HEADER,
  STREAM_WINDOW,
  TERM_NS,
  streamParse,
  type TermAttach,
  type TermAttached,
  type TermInfo,
  type TermKill,
  type TermOpen,
  type TermResize,
} from "@cloud-ts/protocol/ext/index";
import type { MachineApi, MachineExt } from "./types.ts";

const SCROLLBACK = Number(process.env.CLOUD_TS_TERM_SCROLLBACK ?? 2 << 20);
/** After a flush, bulk output arriving within this time is sent as one frame. An idle terminal flushes at once. */
const COALESCE_MS = 4;
const SMALL = 256;
const RESEND_MS = 3000;
const VIEWER_DEAD_MS = 10 * 60_000;
const LINGER_MS = 5 * 60_000; // an exited terminal keeps its scrollback this long

/** The last `cap` bytes of a stream, addressed by absolute offset. */
export class Ring {
  private buf: Uint8Array;
  head = 0;
  constructor(readonly cap: number) {
    this.buf = new Uint8Array(cap);
  }
  get start() {
    return Math.max(0, this.head - this.cap);
  }
  write(d: Uint8Array) {
    if (d.length > this.cap) {
      this.head += d.length - this.cap;
      d = d.subarray(d.length - this.cap);
    }
    const pos = this.head % this.cap;
    const first = Math.min(d.length, this.cap - pos);
    this.buf.set(d.subarray(0, first), pos);
    if (first < d.length) this.buf.set(d.subarray(first), 0);
    this.head += d.length;
  }
  /** Copies [from, to) into `out` at `at`. */
  read(from: number, to: number, out: Uint8Array, at = 0) {
    const len = to - from;
    const pos = from % this.cap;
    const first = Math.min(len, this.cap - pos);
    out.set(this.buf.subarray(pos, pos + first), at);
    if (first < len) out.set(this.buf.subarray(0, len - first), at + first);
  }
  byteAt(o: number) {
    return this.buf[o % this.cap]!;
  }
}

type Viewer = { chan: number; sent: number; acked: number; ackAt: number; resendMs: number; closed: boolean };
type Term = {
  id: string;
  proc: ReturnType<typeof Bun.spawn>;
  cols: number;
  rows: number;
  cwd: string;
  cmd: string[];
  createdAt: number;
  ring: Ring;
  viewers: Map<number, Viewer>;
  exited: boolean;
  code: number | null;
  alt: boolean; // on the alternate screen (a full-screen program)
  tail: string;
  timer: Timer | null;
  lastFlush: number;
};

const terms = new Map<string, Term>();
const byChan = new Map<number, Term>();
const attaching = new Map<number, { cancelled: boolean }>();
let heal: Timer | null = null;

/** Shell PIDs of live terminals that currently have an attached viewer (for idle workload checks). */
export function viewedTermPids(): number[] {
  const pids: number[] = [];
  for (const t of terms.values()) {
    if (!t.exited && t.viewers.size > 0 && t.proc.pid > 0) pids.push(t.proc.pid);
  }
  return pids;
}

function info(t: Term): TermInfo {
  return {
    termId: t.id,
    cols: t.cols,
    rows: t.rows,
    cwd: t.cwd,
    cmd: t.cmd,
    createdAt: t.createdAt,
    head: t.ring.head,
    start: t.ring.start,
    viewers: t.viewers.size,
    exited: t.exited,
    code: t.code,
  };
}

/**
 * The folder a terminal opens in. Asked with the promise form: a chat's projected folder is served by this process
 * (projection-nfs4.ts), and a synchronous stat of it waited on this process's own thread until the mount gave up,
 * with the machine's link and every prompt waiting behind it (cmux#76271).
 */
async function resolveCwd(home: string, cwd?: string): Promise<string> {
  if (!cwd || cwd === "~") return home;
  const p = cwd.startsWith("~/") ? join(home, cwd.slice(2)) : isAbsolute(cwd) ? cwd : join(home, cwd);
  const abs = resolve(p);
  if (!(await stat(abs).catch(() => null))?.isDirectory()) throw new Error(`cwd is not a folder: ${cwd}`);
  return abs;
}

const clampSize = (n: number | undefined, d: number) => Math.max(1, Math.min(1000, Math.floor(n ?? d)));

/** Terminals whose folder is being looked up: a second open of the same one while it is, is that one. */
const opening = new Map<string, Promise<Term>>();

function open(o: TermOpen, api: MachineApi): Promise<Term> {
  const id = o.termId ?? newId("t");
  const have = terms.get(id);
  if (have) return Promise.resolve(have);
  let p = opening.get(id);
  if (!p) {
    p = make(id, o, api).finally(() => opening.delete(id));
    opening.set(id, p);
  }
  return p;
}

async function make(id: string, o: TermOpen, api: MachineApi): Promise<Term> {
  const cwd = !o.cwd || o.cwd === "~" ? api.home : await resolveCwd(api.home, o.cwd);
  const have = terms.get(id);
  if (have) return have;
  const cmd = o.cmd?.length ? o.cmd : [process.env.SHELL ?? "/bin/sh", "-l"];
  const cols = clampSize(o.cols, 80);
  const rows = clampSize(o.rows, 24);
  const t: Term = {
    id,
    proc: null as never,
    cols,
    rows,
    cwd,
    cmd,
    createdAt: Date.now(),
    ring: new Ring(SCROLLBACK),
    viewers: new Map(),
    exited: false,
    code: null,
    alt: false,
    tail: "",
    timer: null,
    lastFlush: 0,
  };
  t.proc = Bun.spawn(cmd, {
    cwd,
    env: { ...process.env, TERM: "xterm-256color", COLORTERM: "truecolor", CLOUD_TS_TERM_ID: id, ...o.env },
    terminal: { cols, rows, data: (_pty, d) => onOutput(t, d, api) },
  });
  terms.set(id, t);
  void t.proc.exited.then((code) => {
    // Let the PTY's last bytes arrive before viewers are told it ended.
    setTimeout(() => {
      t.exited = true;
      t.code = code;
      pump(t, api);
      api.send({ op: "ext", ns: TERM_NS, type: "exit", body: { termId: id, code } });
      setTimeout(() => remove(t), LINGER_MS).unref?.();
    }, 20);
  });
  return t;
}

function remove(t: Term) {
  if (terms.get(t.id) === t) terms.delete(t.id);
  for (const chan of t.viewers.keys()) byChan.delete(chan);
  t.viewers.clear();
}

function onOutput(t: Term, d: Uint8Array, api: MachineApi) {
  t.ring.write(d);
  // Track the alternate screen, so a new viewer of a full-screen program gets a repaint.
  const s = t.tail + Buffer.from(d.buffer, d.byteOffset, d.byteLength).toString("latin1", Math.max(0, d.length - 4096));
  const on = Math.max(s.lastIndexOf("\x1b[?1049h"), s.lastIndexOf("\x1b[?47h"), s.lastIndexOf("\x1b[?1047h"));
  const off = Math.max(s.lastIndexOf("\x1b[?1049l"), s.lastIndexOf("\x1b[?47l"), s.lastIndexOf("\x1b[?1047l"));
  if (on > off) t.alt = true;
  else if (off > on) t.alt = false;
  t.tail = s.slice(-8);
  // A keystroke's echo is a few bytes: it goes out at once, always. Bulk output (a build log,
  // `cat` of a file) is gathered for a few ms into frames of up to 64 KiB.
  const since = performance.now() - t.lastFlush;
  if (d.length < SMALL || since >= COALESCE_MS) {
    if (t.timer) clearTimeout(t.timer);
    t.timer = null;
    pump(t, api);
  } else if (!t.timer)
    t.timer = setTimeout(() => {
      t.timer = null;
      pump(t, api);
    }, COALESCE_MS - since);
}

/** Send every viewer what it lacks, within its window. */
function pump(t: Term, api: MachineApi) {
  t.lastFlush = performance.now();
  const head = t.ring.head;
  for (const v of t.viewers.values()) {
    if (v.closed) continue;
    // A viewer that fell out of scrollback gets nothing until it has acked what it was sent
    // (it is still the slow one), then skips ahead; the offset in the frame tells it so.
    if (v.sent < t.ring.start) {
      if (v.acked < v.sent) continue;
      v.sent = v.acked = t.ring.start;
    }
    let linkUp = true;
    while (v.sent < head && v.sent - v.acked < STREAM_WINDOW) {
      const to = Math.min(head, v.sent + STREAM_CHUNK, v.acked + STREAM_WINDOW);
      const frame = new Uint8Array(STREAM_HEADER + (to - v.sent));
      const dv = new DataView(frame.buffer);
      frame[0] = DATA;
      dv.setUint32(1, v.chan);
      dv.setFloat64(5, v.sent);
      t.ring.read(v.sent, to, frame, STREAM_HEADER);
      if (!api.sendBin(TERM_NS, frame)) {
        linkUp = false;
        break;
      }
      if (v.sent === v.acked) v.ackAt = Date.now();
      v.sent = to;
    }
    if (t.exited && linkUp && v.sent === head) {
      v.closed = true;
      api.send({ op: "ext", ns: TERM_NS, type: "close", body: { chan: v.chan, exited: true, code: t.code } });
    }
  }
}

/**
 * Bytes sent into a link that then died are gone, and the viewer may never see a later frame
 * that would reveal the gap. So a viewer whose acks stall is rewound to its last ack and sent
 * again (the viewer drops what it already has, by offset). Also retries after a link drop.
 */
function healTick(api: MachineApi) {
  const now = Date.now();
  for (const t of terms.values()) {
    let dirty = false;
    for (const v of t.viewers.values()) {
      if (v.closed) continue;
      if (v.sent > v.acked && now - v.ackAt > v.resendMs) {
        if (now - v.ackAt > VIEWER_DEAD_MS) {
          t.viewers.delete(v.chan);
          byChan.delete(v.chan);
          continue;
        }
        v.sent = v.acked;
        v.ackAt = now;
        v.resendMs = Math.min(v.resendMs * 2, 60_000);
        dirty = true;
      } else if (v.sent < t.ring.head) dirty = true;
    }
    if (dirty) pump(t, api);
  }
}

/** Where a replay starts: the oldest byte, moved past a line break when the ring has wrapped (not mid-sequence). */
function replayStart(t: Term): number {
  const start = t.ring.start;
  if (start === 0) return 0;
  const limit = Math.min(t.ring.head, start + 8192);
  for (let o = start; o < limit; o++) if (t.ring.byteAt(o) === 10) return o + 1;
  return start;
}

function resize(t: Term, cols: number, rows: number) {
  cols = clampSize(cols, t.cols);
  rows = clampSize(rows, t.rows);
  if (t.exited || (cols === t.cols && rows === t.rows)) return;
  t.cols = cols;
  t.rows = rows;
  t.proc.terminal?.resize(cols, rows);
}

async function attach(b: TermAttach, api: MachineApi): Promise<TermAttached> {
  const prev = attaching.get(b.chan);
  if (prev) prev.cancelled = true;
  const pending = { cancelled: false };
  attaching.set(b.chan, pending);
  try {
    let t = terms.get(b.termId);
    if (!t) {
      if (b.create) t = await open({ ...(typeof b.create === "object" ? b.create : {}), termId: b.termId, cols: b.cols, rows: b.rows }, api);
      else t = await opening.get(b.termId)?.catch(() => undefined);
    }
    if (!t) throw new Error(`no terminal ${b.termId}`);
    if (pending.cancelled) return { info: info(t), start: t.ring.head, reset: false };
    const sized = b.cols !== undefined && b.rows !== undefined && (b.cols !== t.cols || b.rows !== t.rows);
    if (b.cols !== undefined && b.rows !== undefined) resize(t, b.cols, b.rows);
    const resume = b.since !== undefined && b.since >= t.ring.start && b.since <= t.ring.head;
    const start = resume ? b.since! : replayStart(t);
    const old = byChan.get(b.chan);
    if (old && old !== t) old.viewers.delete(b.chan);
    t.viewers.set(b.chan, { chan: b.chan, sent: start, acked: start, ackAt: Date.now(), resendMs: RESEND_MS, closed: false });
    byChan.set(b.chan, t);
    // A full-screen program repaints on a size change; nudge it when this viewer starts from a replay.
    if (!resume && t.alt && !sized && !t.exited && t.rows > 1) {
      const { cols, rows } = t;
      t.proc.terminal?.resize(cols, rows - 1);
      setTimeout(() => !t!.exited && t!.cols === cols && t!.rows === rows && t!.proc.terminal?.resize(cols, rows), 30);
    }
    return { info: info(t), start, reset: !resume };
  } finally {
    if (attaching.get(b.chan) === pending) attaching.delete(b.chan);
  }
}

export const termExt: MachineExt = {
  ns: TERM_NS,
  init(api) {
    heal = setInterval(() => healTick(api), 500);
  },
  async handle(msg: Ext, api) {
    switch (msg.type) {
      case "open":
        return api.reply(msg, { info: info(await open((msg.body ?? {}) as TermOpen, api)) });
      case "list":
        return api.reply(msg, { terms: [...terms.values()].map(info) });
      case "attach": {
        const b = msg.body as TermAttach;
        const r = await attach(b, api);
        api.reply(msg, r);
        // After the answer, so the viewer knows where the bytes start before they arrive.
        const attached = byChan.get(b.chan);
        return attached ? pump(attached, api) : undefined;
      }
      case "close": {
        // The viewer's channel closed (detach). The terminal keeps running.
        const { chan } = msg.body as { chan: number };
        const pending = attaching.get(chan);
        if (pending) pending.cancelled = true;
        byChan.get(chan)?.viewers.delete(chan);
        byChan.delete(chan);
        return;
      }
      case "resize": {
        const b = msg.body as TermResize;
        const t = terms.get(b.termId) ?? (await opening.get(b.termId)?.catch(() => undefined));
        if (!t) throw new Error(`no terminal ${b.termId}`);
        resize(t, b.cols, b.rows);
        return msg.id ? api.reply(msg, { info: info(t) }) : undefined;
      }
      case "kill": {
        const termId = (msg.body as TermKill).termId;
        const t = terms.get(termId) ?? (await opening.get(termId)?.catch(() => undefined));
        if (t && !t.exited) t.proc.kill("SIGHUP");
        else if (t) remove(t);
        return msg.id ? api.reply(msg, { ok: true }) : undefined;
      }
      default:
        if (msg.id) api.reply(msg, { error: `unknown term request ${msg.type}` });
    }
  },
  handleBin(payload, api) {
    const f = streamParse(payload);
    if (!f) return;
    const t = byChan.get(f.chan);
    if (!t) return;
    if (f.kind === DATA) {
      if (!t.exited) t.proc.terminal?.write(f.data);
    } else if (f.kind === ACK) {
      const v = t.viewers.get(f.chan);
      if (!v || f.offset <= v.acked) return;
      v.acked = Math.min(f.offset, t.ring.head);
      if (v.sent < v.acked) v.sent = v.acked;
      v.ackAt = Date.now();
      v.resendMs = RESEND_MS;
      if (v.sent < t.ring.head) pump(t, api);
    }
  },
  shutdown() {
    if (heal) clearInterval(heal);
    for (const t of terms.values()) if (!t.exited) t.proc.kill("SIGHUP");
  },
};
