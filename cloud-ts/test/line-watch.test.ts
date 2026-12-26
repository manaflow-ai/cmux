import { expect, test } from "bun:test";
import type { ToControl } from "@cloud-ts/protocol";
import { type TermIo, type TermRun, runTerm } from "../apps/cmux-bridge/src/term.ts";
import { CloudClient, LINE_IDLE_MS, LINE_LOST_MS, LINE_SILENT_MS } from "../packages/client/src/index.ts";

// A terminal's connection that dies without a word (another Wi-Fi, a lid closed) took every key typed until the
// system gave it up, minutes later. The first key without an answer notices it now. Time here is virtual: nothing sleeps.

function clock() {
  let now = 0;
  let n = 0;
  const due = new Map<number, { at: number; fn: () => void }>();
  const after = (ms: number, fn: () => void) => {
    const id = ++n;
    due.set(id, { at: now + ms, fn });
    return () => void due.delete(id);
  };
  const run = (ms: number) => {
    for (const end = now + ms; ; ) {
      const next = [...due].filter(([, d]) => d.at <= end).sort((a, b) => a[1].at - b[1].at || a[0] - b[0])[0];
      if (!next) return void (now = end);
      due.delete(next[0]);
      now = Math.max(now, next[1].at);
      next[1].fn();
    }
  };
  return { after, run, now: () => now };
}

/** The way to the control plane: how long it takes, and whether anything passes at all. */
type Line = { oneWay: () => number; dead: boolean };

/** Every socket has the line of the moment it was opened, and keeps the order of what it carries. */
class FakeSocket extends EventTarget {
  readyState = 0;
  onopen: (() => void) | null = null;
  onmessage: ((e: { data: string }) => void) | null = null;
  onclose: (() => void) | null = null;
  pings = 0;
  ended = false;
  private up = 0;
  private down = 0;
  constructor(readonly t: ReturnType<typeof clock>, readonly line: Line, readonly pongs: boolean, readonly got: (ws: FakeSocket, m: ToControl) => void) {
    super();
    // A handshake takes several trips (TCP, TLS, WebSocket).
    this.trip(() => this.trip(() => this.trip(() => this.trip(() => ((this.readyState = 1), this.onopen?.()), "down"), "up"), "down"), "up");
  }
  private trip(fn: () => void, way: "up" | "down") {
    if (this.line.dead) return;
    const at = (this[way] = Math.max(this[way], this.t.now() + this.line.oneWay()));
    this.t.after(at - this.t.now(), () => !this.line.dead && !this.ended && fn());
  }
  send(s: string) {
    this.trip(() => this.got(this, JSON.parse(s)), "up");
  }
  say(m: object) {
    this.trip(() => this.onmessage?.({ data: JSON.stringify(m) }), "down");
  }
  ping() {
    this.pings++;
    if (this.pongs) this.trip(() => this.trip(() => this.dispatchEvent(new Event("pong")), "down"), "up");
  }
  terminate() {
    this.ended = true;
    this.readyState = 3;
  }
  close() {
    this.terminate();
  }
}

function world(o: { oneWay?: () => number; pongs?: boolean; echo?: boolean } = {}) {
  const t = clock();
  const lines: Line[] = [];
  const sockets: FakeSocket[] = [];
  let refuse = false;
  let holder: FakeSocket | undefined;
  let shell = "";
  let screen = "";
  let run: TermRun | undefined;
  const got = (ws: FakeSocket, m: ToControl) => {
    if (m.op === "term.open") {
      holder = ws;
      ws.say({ op: "term.data", termId: m.termId, data: btoa("$ ") });
    }
    // As the control plane: only the socket that holds the terminal types into it.
    if (m.op === "term.input" && ws === holder) {
      shell += atob(m.data);
      if (o.echo !== false) ws.say({ op: "term.data", termId: m.termId, data: m.data });
    }
  };
  const socket = () => {
    const line = { oneWay: o.oneWay ?? (() => 30), dead: refuse };
    const ws = new FakeSocket(t, line, o.pongs !== false, got);
    lines.push(line);
    sockets.push(ws);
    return ws as unknown as WebSocket;
  };
  const silences: boolean[] = [];
  const onSilent = (s: boolean) => (silences.push(s), run?.silent(s));
  const live = new CloudClient({ baseUrl: "http://x", token: "t" }).live((m) => run?.message(m), (s) => run?.socket(s), { onSilent, socket, after: t.after });
  const io: TermIo = { tty: true, out: (d) => (screen += typeof d === "string" ? d : Buffer.from(d).toString()), err: () => {}, size: () => ({ cols: 80, rows: 24 }), exit: () => {} };
  const send = (m: ToControl) => {
    live.send(m);
    if (m.op === "term.input" || m.op === "term.open") live.expect();
  };
  run = runTerm({ io, send, machineId: "m_1", newTermId: () => "t_1", state: "ready" });
  const started = t.now();
  const tick = () => (run!.tick(t.now() - started), t.after(500, tick));
  t.after(500, tick);
  t.run(20_000);
  const type = (s: string) => run!.input(Buffer.from(s));
  return { t, sockets, lines, silences, type, shows: () => holder, shell: () => shell, screen: () => screen, outage: (is: boolean) => ((refuse = is), is && lines.forEach((l) => (l.dead = true))), pings: () => sockets.reduce((n, s) => n + s.pings, 0) };
}

/** Whatever is sent to the far end next is held up by `ms`. */
function stall(w: ReturnType<typeof world>, ms: number) {
  const line = w.lines[0]!;
  const usual = line.oneWay;
  line.oneWay = () => ((line.oneWay = usual), ms);
}

test("a dead connection is noticed two seconds after the first key, and what is typed from then on arrives", () => {
  const w = world();
  w.type("a");
  w.t.run(1_000);
  expect(w.shell()).toBe("a");
  // The line dies and nobody is told.
  w.lines[0]!.dead = true;
  w.t.run(5_000);
  expect(w.sockets).toHaveLength(1);
  const before = w.screen();
  w.type("b");
  w.t.run(LINE_SILENT_MS - 1);
  expect(w.silences).toEqual([]);
  w.t.run(1);
  expect(w.silences).toEqual([true]);
  // Typed while the second socket opens and the first has its time: not given to the dead one.
  w.type("c");
  w.t.run(1_000);
  w.type("d");
  w.t.run(LINE_LOST_MS - LINE_SILENT_MS - 1_000 + 500);
  expect(w.shell()).toBe("acd");
  w.t.run(15_000);
  expect(w.shell()).toBe("acd");
  expect(w.sockets).toHaveLength(2);
  expect(w.sockets[0]!.ended).toBe(true);
  // No new text: the shell's own output is all there is.
  expect(w.screen().slice(before.length).replaceAll("$ ", "")).toBe("cd");
});

test("the second connection dies as soon as it took over: noticed as well", () => {
  const w = world();
  w.type("a");
  w.t.run(1_000);
  w.lines[0]!.dead = true;
  w.type("b");
  // The second one opens and takes over, and is dead before it answered anything.
  w.t.run(LINE_LOST_MS - 1);
  expect(w.sockets).toHaveLength(2);
  w.lines[1]!.dead = true;
  w.t.run(1);
  w.type("c");
  w.t.run(3_000);
  w.type("d");
  w.t.run(60_000);
  expect(w.sockets).toHaveLength(3);
  expect(w.shell().endsWith("d")).toBe(true);
});

test("nobody types, and the connection dies under a program they read along: replaced within 40 s, without a key", () => {
  for (const phase of [0, 1_000, 15_000, LINE_IDLE_MS - 100]) {
    const w = world();
    w.t.run(300_000 + phase);
    expect(w.sockets).toHaveLength(1);
    w.lines[0]!.dead = true;
    let ms = 0;
    for (; w.shows() === w.sockets[0] && ms < 600_000; ms += 100) w.t.run(100);
    expect(ms).toBeLessThanOrEqual(LINE_IDLE_MS + LINE_LOST_MS + 500);
    w.sockets[1]!.say({ op: "term.data", termId: "t_1", data: btoa("more") });
    w.t.run(1_000);
    expect(w.screen()).toEndWith("more");
    expect(w.shell()).toBe("");
  }
});

test("an idle terminal asks 120 times an hour, a busy one no more than one question at a time", () => {
  const w = world();
  const asked = w.pings();
  w.t.run(3_600_000);
  expect(w.pings() - asked).toBe(3_600_000 / LINE_IDLE_MS);
  w.t.run(100);
  const now = w.pings();
  w.type("a");
  expect(w.pings()).toBe(now + 1);
  // More keys before the answer ask nothing more.
  w.type("b");
  expect(w.pings()).toBe(now + 1);
  w.t.run(3_600_000);
  expect(w.sockets).toHaveLength(1);
  expect(w.silences).toEqual([]);
});

test("a program that prints nothing, or a machine that takes long to wake, is no dead connection", () => {
  const w = world({ echo: false });
  w.type("a");
  w.t.run(600_000);
  expect(w.silences).toEqual([]);
  expect(w.sockets).toHaveLength(1);
  expect(w.shell()).toBe("a");
});

test("a far end that never answers a ping is treated as today: its silence means nothing", () => {
  const w = world({ pongs: false, echo: false });
  w.type("ab");
  w.t.run(600_000);
  expect(w.silences).toEqual([]);
  expect(w.sockets).toHaveLength(1);
  expect(w.shell()).toBe("ab");
});

for (const [name, oneWay] of [
  ["1.5 s there and back", 750],
  ["3 s there and back", 1_500],
  ["8 s there and back", 4_000],
] as const)
  test(`a slow connection that lives is never cut, and loses nothing: ${name}`, () => {
    const w = world({ oneWay: () => oneWay });
    w.t.run(60_000);
    let typed = "";
    for (let i = 0; i < 500; i++) {
      const c = String.fromCharCode(97 + (i % 26));
      typed += c;
      w.type(c);
      w.t.run(200);
    }
    w.t.run(120_000);
    expect(w.shell()).toBe(typed);
    // The first socket still carries the terminal.
    expect(w.sockets[0]!.ended).toBe(false);
    expect(w.sockets.slice(1).every((s) => s.ended)).toBe(true);
    if (oneWay * 2 < LINE_SILENT_MS) expect(w.sockets).toHaveLength(1);
  });

test("a living connection that stalls for up to 8 s, now and then, is kept and loses nothing", () => {
  const stalls = [500, 1_900, 2_100, 3_000, 5_000, 8_000];
  const w = world();
  let typed = "";
  for (let i = 0; i < 1_200; i++) {
    // Everything on the socket waits behind the stalled packet, as on a real one.
    if (i % 100 === 0) stall(w, stalls[(i / 100) % stalls.length]!);
    const c = String.fromCharCode(97 + (i % 26));
    typed += c;
    w.type(c);
    w.t.run(200);
  }
  w.t.run(60_000);
  expect(w.shell()).toBe(typed);
  expect(w.sockets[0]!.ended).toBe(false);
});

test("no network at all for a while: a second socket is tried until one opens, and what was typed meanwhile arrives", () => {
  const w = world();
  w.outage(true);
  w.type("a");
  w.t.run(3_000);
  w.type("b");
  w.t.run(40_000);
  w.type("c");
  w.outage(false);
  w.t.run(60_000);
  expect(w.shell()).toBe("bc");
  expect(w.sockets.filter((s) => !s.ended)).toHaveLength(1);
});

test("typed on a silent connection into a terminal whose machine sleeps: the machine is asked for, and the key arrives once", () => {
  const sent: ToControl[] = [];
  const io: TermIo = { tty: false, out: () => {}, err: () => {}, size: () => ({ cols: 80, rows: 24 }), exit: () => {} };
  const run = runTerm({ io, send: (m) => void sent.push(m), machineId: "m_1", newTermId: () => "t1" });
  const data = (s: string) => run.message({ op: "term.data", termId: "t1", data: Buffer.from(s).toString("base64") } as never);
  run.socket("open");
  data("$ ");
  // Back on a new connection with nothing typed: its machine sleeps on.
  run.socket("closed");
  run.socket("open");
  expect(sent.at(-1)).toMatchObject({ op: "term.open", wake: false });
  run.silent(true);
  run.input(Buffer.from("k"));
  // Should the connection live after all, this wakes the machine; nothing else would.
  expect(sent.at(-1)).toMatchObject({ op: "term.open", termId: "t1" });
  expect(sent.at(-1)).not.toHaveProperty("wake");
  run.silent(false);
  data("$ ");
  expect(sent.filter((m) => m.op === "term.input").map((m) => Buffer.from((m as { data: string }).data, "base64").toString())).toEqual(["k"]);
});
