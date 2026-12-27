import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import type { Ext } from "@cloud-ts/protocol";
import { ACK, DATA, TERM_NS, streamFrame, streamParse, type TermInfo } from "@cloud-ts/protocol/ext/index";
import { termExt } from "../apps/machine/src/ext/term.ts";
import type { MachineApi } from "../apps/machine/src/ext/types.ts";
import { TermSession, type StreamClient } from "../packages/client/src/streams.ts";
import { removeDir, tempDir } from "./tmp.ts";

// When a machine gives up on a terminal's viewer: the machine's own terminal code and the client's, joined with no
// socket and no control plane between them, and the time theirs is told (its twice-a-second look at the viewers is
// called from here), so ten minutes take no time.

const HEAL_MS = 500;
const MINUTE = 60_000;
const home = tempDir("term-viewers");
const realNow = Date.now.bind(Date);
let ahead = 0;
let heal: () => void;

/** The machine's end of each channel's viewer. */
const viewers = new Map<number, Loop>();
const answers = new Map<string, (body: unknown) => void>();
const api = {
  home,
  send: (m: Ext) => m.type === "close" && viewers.get((m.body as { chan: number }).chan)?.closed(m.body as Record<string, unknown>),
  reply: (req: Ext, body: unknown) => answers.get(req.id!)?.(body),
  sendBin(_ns: string, payload: Uint8Array) {
    const f = streamParse(payload)!;
    const v = viewers.get(f.chan);
    if (v) v.heard++;
    // Handed over later, as a socket would.
    if (v?.there) queueMicrotask(() => v.there && v.frame({ ...f, data: f.data.slice() }));
    return true;
  },
} as unknown as MachineApi;

let asked = 0;
/** A request to the machine. Its answer is handled before any byte that follows it, as on a socket. */
function request(type: string, body: unknown, answer: (body: unknown) => void) {
  const id = `q${++asked}`;
  answers.set(id, answer);
  void termExt.handle!({ op: "ext", ns: TERM_NS, type, id, body } as Ext, api);
}
const ask = <T>(type: string, body: unknown) => new Promise<T>((res) => request(type, body, (b) => res(b as T)));

/** A client whose socket is the machine itself. `there: false`: its computer is gone, and nobody was told. */
class Loop {
  there = true;
  connected = true;
  attaches = 0;
  /** Frames the machine sent it. */
  heard = 0;
  frame!: (f: NonNullable<ReturnType<typeof streamParse>>) => void;
  closed: (b: Record<string, unknown>) => void = () => {};
  channel(_ns: string, chan: number, h: { frame: Loop["frame"]; close: Loop["closed"] }) {
    this.frame = h.frame;
    this.closed = h.close;
    viewers.set(chan, this);
  }
  release(_ns: string, chan: number) {
    viewers.delete(chan);
  }
  onOpen = () => () => {};
  request(_ns: string, type: string, body: unknown, reply: (b: unknown) => void) {
    if (type === "attach") this.attaches++;
    request(type, body, reply);
  }
  ext(_ns: string, type: string, body: unknown) {
    if (type !== "detach") return ask(type, body);
    // The control plane makes it the machine's `close` and answers itself (features/term.ts).
    void termExt.handle!({ op: "ext", ns: TERM_NS, type: "close", body } as Ext, api);
    return Promise.resolve({ ok: true });
  }
  sendBin(_ns: string, payload: Uint8Array) {
    if (this.there) termExt.handleBin!(payload, api);
    return true;
  }
}

function viewer(termId: string) {
  const client = new Loop();
  const v = { client, out: "", resets: 0, hold: false, held: [] as (() => void)[], s: null as unknown as TermSession };
  v.s = new TermSession(
    client as unknown as StreamClient,
    { machineId: "m", termId, cols: 80, rows: 24, create: { cmd: ["/bin/sh"] } },
    {
      data(b, done) {
        v.out += new TextDecoder().decode(b);
        if (v.hold) v.held.push(done);
        else done();
      },
      reset: () => void v.resets++,
    },
  );
  return v;
}

async function until(f: () => boolean, what: string, ms = 10_000) {
  const end = performance.now() + ms;
  while (!f()) {
    if (performance.now() > end) throw new Error(`timeout: ${what}`);
    await Bun.sleep(2);
  }
}
const count = async (termId: string) => (await ask<{ terms: TermInfo[] }>("list", {})).terms.find((t) => t.termId === termId)!.viewers;

/** The machine runs for `ms`. */
async function runs(ms: number) {
  for (let t = 0; t < ms; t += HEAL_MS) {
    ahead += HEAL_MS;
    heal();
    // What was sent is handed over before the next look.
    if (t % 10_000 === 0) await Bun.sleep(0);
  }
  await Bun.sleep(0);
}
/** The machine is paused for `ms`: every clock is ahead when it runs again. */
function paused(ms: number) {
  ahead += ms;
  heal();
}

beforeAll(() => {
  Date.now = () => realNow() + ahead;
  const real = globalThis.setInterval;
  globalThis.setInterval = ((f: () => void) => {
    heal = f;
    return 0;
  }) as unknown as typeof setInterval;
  void termExt.init!(api);
  globalThis.setInterval = real;
});
let open: string[] = [];
afterEach(async () => {
  for (const termId of open.splice(0)) await ask("kill", { machineId: "m", termId });
});
afterAll(() => {
  Date.now = realNow;
  removeDir(home);
});

/** A viewer that was sent a line it has not confirmed. */
async function unconfirmed(termId: string) {
  open.push(termId);
  const v = viewer(termId);
  v.s.write("echo ready-$((1+1))\n");
  await until(() => v.out.includes("ready-2"), "the shell");
  await Bun.sleep(60); // the viewer confirms at most 30 ms later
  v.hold = true;
  v.s.write("echo held-$((2+2))\n");
  await until(() => v.out.includes("held-4") && v.held.length > 0, "the unconfirmed line");
  return v;
}

test("a viewer with unconfirmed output is kept over a pause of 11 minutes", async () => {
  const v = await unconfirmed("t-paused");
  paused(11 * MINUTE);
  expect(await count("t-paused")).toBe(1);
  v.hold = false;
  for (const d of v.held.splice(0)) d();
  v.s.write("echo back-$((20+1))\n");
  await until(() => v.out.includes("back-21"), "what was typed after the pause", 3_000);
  expect(v.out.match(/held-4/g)).toHaveLength(1);
  expect(v.client.attaches).toBe(1); // the same viewer all along
  v.s.detach();
});

test("a viewer that is gone is cleared away after ten minutes of the machine running, however often it was paused", async () => {
  const v = await unconfirmed("t-gone");
  v.client.there = false;
  await runs(5 * MINUTE);
  paused(60 * MINUTE);
  await runs(4 * MINUTE);
  expect(await count("t-gone")).toBe(1);
  await runs(2 * MINUTE);
  expect(await count("t-gone")).toBe(0);
});

test("a viewer cleared away that is there after all attaches again by itself, with what it lacked and nothing twice", async () => {
  const v = await unconfirmed("t-back");
  v.client.there = false;
  v.s.write("nobody hears this\n");
  await runs(11 * MINUTE);
  expect(await count("t-back")).toBe(0);
  // Its computer is back, on the same connection; the shell has printed since.
  const other = viewer("t-back");
  other.s.write("echo since-$((3+3))\n");
  await until(() => other.out.includes("since-6"), "the other viewer's line");
  expect(v.out).not.toContain("since-6");
  v.client.there = true;
  v.hold = false;
  for (const d of v.held.splice(0)) d();
  await until(() => v.out.includes("since-6"), "what was printed meanwhile", 3_000);
  expect(await count("t-back")).toBe(2);
  expect(v.resets).toBe(1); // the first attach's: it went on where it was
  expect(v.out.match(/held-4/g)).toHaveLength(1);
  v.s.write("echo typed-$((4+4))\n");
  await until(() => v.out.includes("typed-8"), "its own line", 3_000);
  v.s.detach();
  other.s.detach();
});

test("a terminal closed by its viewer, or ended, stays closed when the viewer's last words arrive after that", async () => {
  for (const [termId, ends] of [["t-closed", false], ["t-ended", true]] as const) {
    const v = await unconfirmed(termId);
    const { chan } = v.s;
    const told: string[] = [];
    if (ends) {
      const closed = v.client.closed;
      v.client.closed = (b) => {
        told.push("ended");
        closed(b);
      };
      await ask("kill", { machineId: "m", termId });
      // Its end is told once all it printed is confirmed; asked again, the machine forgets it.
      v.hold = false;
      for (const d of v.held.splice(0)) d();
      await until(() => told.length === 1, "the end of the terminal");
      await ask("kill", { machineId: "m", termId });
    } else {
      v.s.detach();
      expect(await count(termId)).toBe(0);
    }
    // The worst case: nothing between them drops what is for a closed channel, and the client still hears it.
    viewers.set(chan, v.client);
    const heard = v.client.heard;
    termExt.handleBin!(streamFrame(ACK, chan, v.s.next), api);
    termExt.handleBin!(streamFrame(DATA, chan, 0, new TextEncoder().encode("late")), api);
    await Bun.sleep(60); // a client confirms within 30 ms
    await runs(MINUTE);
    await Bun.sleep(60);
    // One answer to each, and no word back.
    expect({ termId, heard: v.client.heard - heard, attaches: v.client.attaches }).toEqual({ termId, heard: 2, attaches: 1 });
    const { terms } = await ask<{ terms: TermInfo[] }>("list", {});
    expect(terms.find((t) => t.termId === termId)?.viewers).toBe(ends ? undefined : 0);
    viewers.delete(chan);
  }
  open = open.filter((termId) => termId !== "t-ended");
});
