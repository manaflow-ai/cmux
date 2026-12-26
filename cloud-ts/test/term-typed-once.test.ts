import { afterAll, beforeAll, expect, test } from "bun:test";
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import type { FromControl, TypedFrom } from "@cloud-ts/protocol";
import { ACK, DATA, TERM_NS, streamFrame, type StreamFrame, type TermAttached } from "@cloud-ts/protocol/ext/index";
import { TypedOnce } from "../apps/machine/src/typed.ts";
import { StreamClient } from "../packages/client/src/streams.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// What a viewer numbered is typed into the machine's terminal once, however often and in whatever order it arrives.
// First the numbers alone, then the real machine agent on both ways to a terminal: the app's messages and the streams.

const enc = new TextEncoder();
/** What `t` types for `s` at `at`, and how far it says it is. */
function take(t: TypedOnce, w: string, at: number, s: string) {
  const r = t.take(w, at, enc.encode(s));
  return [r.type ? new TextDecoder().decode(r.type) : "", r.at];
}

test("each byte is typed once: a repeat is passed over, a part already there is cut off, a gap waits", () => {
  const t = new TypedOnce();
  expect(t.open({ w: "a", from: 0 })).toBe(0);
  expect(take(t, "a", 0, "ls\n")).toEqual(["ls\n", 3]);
  expect(take(t, "a", 0, "ls\n")).toEqual(["", 3]);
  expect(take(t, "a", 1, "s\npwd\n")).toEqual(["pwd\n", 7]);
  expect(take(t, "a", 9, "later")).toEqual(["", 7]);
  expect(take(t, "a", 7, "xylater")).toEqual(["xylater", 14]);
  // Its viewer opened the terminal again: where it was.
  expect(t.open({ w: "a", from: 0, known: true })).toBe(14);
});

test("two viewers of one terminal each have their own numbers", () => {
  const t = new TypedOnce();
  t.open({ w: "a", from: 0 });
  t.open({ w: "b", from: 0 });
  expect(take(t, "a", 0, "one ")).toEqual(["one ", 4]);
  expect(take(t, "b", 0, "two ")).toEqual(["two ", 4]);
  expect(take(t, "a", 4, "three")).toEqual(["three", 9]);
  expect(take(t, "b", 0, "two ")).toEqual(["", 4]);
});

test("a viewer under a new name: what still arrives under the old one is not typed", () => {
  const t = new TypedOnce();
  t.open({ w: "old", from: 0 });
  take(t, "old", 0, "abc");
  expect(t.open({ w: "new", from: 10, instead: "old" })).toBe(10);
  expect(take(t, "old", 3, "forgotten\n")).toEqual(["", null]);
  expect(take(t, "new", 3, "forgot")).toEqual(["", 10]);
  expect(take(t, "new", 10, "now\n")).toEqual(["now\n", 14]);
});

test("a viewer renamed more than once: nothing arrives under any of the names before", () => {
  const t = new TypedOnce();
  t.open({ w: "a", from: 0 });
  t.open({ w: "b", from: 0 });
  expect(t.open({ w: "d", from: 5, instead: "c", also: ["b", "a"] })).toBe(5);
  expect([take(t, "a", 0, "x"), take(t, "b", 0, "x"), take(t, "d", 5, "y")]).toEqual([["", null], ["", null], ["y", 6]]);
});

test("a viewer this terminal does not know, or knows no more, types nothing", () => {
  const t = new TypedOnce();
  expect(take(t, "never-opened", 0, "x")).toEqual(["", null]);
  expect(t.open({ w: "from-the-shell-before", from: 0, known: true })).toBeNull();
  expect(take(t, "from-the-shell-before", 0, "x")).toEqual(["", null]);
  // Its confirmation was lost, and sixteen others typed since: from zero again it would be typed twice.
  t.open({ w: "quiet", from: 0 });
  take(t, "quiet", 0, "once\n");
  for (let i = 0; i < 16; i++) t.open({ w: `v${i}`, from: 0 });
  expect(t.open({ w: "quiet", from: 0, known: true })).toBeNull();
  expect(take(t, "quiet", 0, "once\n")).toEqual(["", null]);
  expect(take(t, "v15", 0, "y")).toEqual(["y", 1]);
});

test("a terminal back at an older state says so and does not type what comes after the lost part", () => {
  const t = new TypedOnce();
  t.open({ w: "a", from: 0 });
  take(t, "a", 0, "12345");
  // Its viewer had "67890" confirmed too and threw it away; then the power failed.
  expect(t.open({ w: "a", from: 0, known: true })).toBe(5);
  expect(take(t, "a", 10, "rest\n")).toEqual(["", 5]);
});

const dir = tempDir("term-typed-once");
let app: Awaited<ReturnType<typeof start>>;
let machineId: string;
beforeAll(async () => {
  app = await start({ port: 0, dataDir: dir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, log: () => {} });
  machineId = (await app.control.createMachine({ size: "sm" })).id;
  await app.control.waitLink(machineId);
});
afterAll(() => {
  app.stop();
  removeDir(dir);
});

async function until(f: () => boolean, what: string, ms = 10_000) {
  const end = performance.now() + ms;
  while (!f()) {
    if (performance.now() > end) throw new Error(`timeout: ${what}`);
    await Bun.sleep(5);
  }
}

type Typer = { out: string; at: (number | null)[]; send(w: string, at: number, s: string): void; open(f: TypedFrom): Promise<unknown>; close(): void };

async function appTyper(termId: string, f: TypedFrom): Promise<Typer> {
  const t = { out: "", at: [] as (number | null)[] };
  const sub = {
    principal: null,
    send(m: FromControl) {
      if (m.op === "term.data") t.out += Buffer.from(m.data, "base64").toString();
      else if (m.op === "term.typed") t.at.push(m.at);
    },
  };
  const open = (typed: TypedFrom) => app.control.termOpen(machineId, termId, 200, 24, sub, undefined, typed);
  await open(f);
  return Object.assign(t, { open, close: () => {}, send: (w: string, at: number, s: string) => app.control.termInput(termId, Buffer.from(s).toString("base64"), { w, at, age: 0 }) });
}

async function streamTyper(termId: string, f: TypedFrom): Promise<Typer> {
  const client = new StreamClient({ baseUrl: app.url });
  const t = { out: "", at: [] as (number | null)[] };
  const chan = crypto.getRandomValues(new Uint32Array(1))[0]!;
  client.channel(TERM_NS, chan, {
    frame(fr: StreamFrame) {
      if (fr.kind === ACK) t.at.push(fr.offset);
      else if (fr.data.length) t.out += Buffer.from(fr.data).toString();
      // It is asked to attach again: it is not known.
      else t.at.push(null);
    },
    close() {},
  });
  const open = async (typed: TypedFrom) => {
    const r = await client.ext<TermAttached>(TERM_NS, "attach", { machineId, termId, chan, cols: 200, rows: 24, create: { cmd: ["/bin/sh"] }, typed });
    t.at.push(r.typed!.at);
  };
  await open(f);
  return Object.assign(t, { open, close: () => client.close(), send: (_w: string, at: number, s: string) => void client.sendBin(TERM_NS, streamFrame(DATA, chan, at, enc.encode(s))) });
}

for (const [name, typer] of Object.entries({ "the app's terminal": appTyper, "a stream terminal": streamTyper })) {
  test(`${name}: a line that arrives twice runs once, one after a gap does not run until the gap is filled, and each is confirmed`, async () => {
    const id = name.includes("app") ? "a" : "s";
    const file = join(dir, `ran-${id}`);
    const ran = () => (existsSync(file) ? readFileSync(file, "utf8").trim().split("\n") : []);
    const line = (n: number) => `echo line-${n} >> ${file}\n`;
    const L = line(1).length;
    const t = await typer(`once-${id}`, { w: "v", from: 0 });
    await until(() => t.at.length === 1, "the answer to the open");
    expect(t.at).toEqual([0]);
    t.send("v", 0, line(1));
    t.send("v", 0, line(1));
    t.send("v", 2 * L, line(3));
    await until(() => t.at.length === 4, "three confirmations");
    expect(t.at.slice(1)).toEqual([L, L, L]);
    t.send("v", L, line(2) + line(3));
    await until(() => ran().length >= 3, "three lines");
    // Its own way back: the line has run before it is confirmed here.
    await until(() => t.at.at(-1) === 3 * L, "the confirmation of the filled gap");
    expect(ran()).toEqual(["line-1", "line-2", "line-3"]);
    // Under a new name; the old one's last words arrive late.
    await t.open({ w: "v2", from: 9 * L, instead: "v" });
    await until(() => t.at.at(-1) === 9 * L, "the answer to the new name");
    t.send("v", 3 * L, line(4));
    t.send("v2", 9 * L, line(5));
    await until(() => ran().length >= 4, "the line of the new name");
    expect(ran()).toEqual(["line-1", "line-2", "line-3", "line-5"]);
    t.close();
  }, 30_000);

  test(`${name}: a viewer says it is known, and the shell is a new one: null, and nothing is typed`, async () => {
    const id = name.includes("app") ? "a" : "s";
    const file = join(dir, `new-${id}`);
    const t = await typer(`new-${id}`, { w: "v", from: 7, known: true });
    await until(() => t.at.length === 1, "the answer to the open");
    expect(t.at).toEqual([null]);
    t.send("v", 7, `echo no >> ${file}\n`);
    await until(() => t.at.length === 2, "the answer to the input");
    expect(t.at).toEqual([null, null]);
    await t.open({ w: "v2", from: 0, instead: "v" });
    t.send("v2", 0, `echo yes >> ${file}\n`);
    await until(() => existsSync(file) && readFileSync(file, "utf8").length > 0, "the line of the new name");
    expect(readFileSync(file, "utf8")).toBe("yes\n");
    t.close();
  }, 30_000);
}
