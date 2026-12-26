import { afterAll, beforeAll, expect, test } from "bun:test";
import { existsSync } from "node:fs";
import { connect, createServer, type Server, type Socket } from "node:net";
import { apiOf, textOf, until } from "../../../test/control-suite.ts";
import { removeDir, tempDir } from "../../../test/tmp.ts";
import { type EdgeStack, startEdge } from "../scripts/stack.ts";

// A machine's agent may dial a second time while its first connection is only slow, or after one that opened and then
// carried nothing. The real agent and the real Worker, with a proxy between them that makes a connection slow or dead:
// the control plane is left with one link, and every message of the chat arrives, once.

const root = tempDir("edge-two-links");
/** How the next machine connections behave, in order; past the list they pass. */
/** `lateMs`: it opens at once, and what the control plane says on it comes that much later. */
type Mode = "pass" | "dead" | { slowMs: number } | { lateMs: number };
let modes: Mode[] = [];
let always: Mode = "pass";
/** The machine connections since the last reset, and whether the control plane still keeps each. */
let links: { socket: Socket; open: boolean; lost?: "toAgent" | "toPlane" }[] = [];
/** The newest of them, past a reset. */
let lastLink: (typeof links)[number];
const reset = (next: Mode[], rest: Mode = "pass") => {
  modes = next;
  always = rest;
  links = [];
};

/** The machine's connection. For a moment there is none, when a second dial ended the first and is given up itself. */
const openLink = () => until(() => links.findLast((l) => l.open));

const proxyTo = (port: number): Server =>
  createServer((c) => {
    const up = connect(port, "127.0.0.1");
    for (const s of [c, up]) s.on("error", () => {});
    c.on("close", () => up.destroy());
    c.once("data", (head: Buffer) => {
      up.write(head);
      const link: (typeof links)[number] = { socket: c, open: true };
      const mode = /^GET \/v1\/machine[/?]/.test(head.toString("latin1")) ? (links.push(link), (lastLink = link), modes.shift() ?? always) : "pass";
      c.on("close", () => (link.open = false));
      if (mode === "dead") {
        // The upgrade's answer comes through, and then nothing goes either way and nothing closes.
        up.once("data", (d: Buffer) => {
          c.write(d.subarray(0, d.indexOf("\r\n\r\n") + 4));
          // The control plane's close (4000 "replaced") cannot reach the agent here, so it is read on its own side.
          up.on("data", (later: Buffer) => void (later.includes("replaced") && (link.open = false)));
        });
        return;
      }
      let back = typeof mode === "object" && "slowMs" in mode ? mode.slowMs : 0;
      if (typeof mode === "object" && "lateMs" in mode) up.once("data", () => setImmediate(() => (back = mode.lateMs)));
      c.on("data", (d) => void (link.lost !== "toPlane" && up.write(d)));
      up.on("data", (d) => void (link.lost === "toAgent" || (back ? setTimeout(() => c.write(d), back) : c.write(d))));
      up.on("close", () => void (back ? setTimeout(() => c.destroy(), back) : c.destroy()));
    });
  });

let rt: EdgeStack;
let proxy: Server;
const api = apiOf(() => rt.url);
const freePort = async () => {
  const s = Bun.serve({ port: 0, hostname: "127.0.0.1", fetch: () => new Response("") });
  const port = s.port!;
  await s.stop(true);
  return port;
};

beforeAll(async () => {
  const port = await freePort();
  proxy = proxyTo(port);
  await new Promise<void>((r) => proxy.listen(0, "127.0.0.1", r));
  rt = await startEdge({
    port,
    dataDir: `${root}/two`,
    quiet: true,
    // A client that leaves here leaves for good: its terminals do not wait for it, which would keep the object in memory.
    vars: { CLOUD_TS_TERM_HOLD_MS: "0", CLOUD_TS_POOL: "sm:0", CLOUD_TS_WARM: "echo:0", CLOUD_TS_IDLE_PAUSE_MS: "0", CLOUD_TS_PUBLIC_WS: `ws://127.0.0.1:${(proxy.address() as { port: number }).port}/v1/machine` },
    machineEnv: { CLOUD_TS_DIAL_LATE_MS: "400", CLOUD_TS_HELLO_WAIT_MS: "500", ECHO_TOKEN_MS: "20", ECHO_SETTINGS: "1" },
  });
}, 180_000);
afterAll(async () => {
  await rt?.stop().catch(() => {});
  proxy?.close();
  removeDir(root);
});

const words = (n: number) => Array.from({ length: n }, (_, i) => `w${i}`).join(" ");
const count = async (id: string, t: string) => (await api.events(id)).filter((e) => e.ev.t === t).length;
/** One link is left, and what the chat holds is each message once. */
const settled = async (threadId: string, turns: number, text: string) => {
  await until(() => links.filter((l) => l.open).length === 1, 10_000);
  await Bun.sleep(1_500); // past every timer of the agent's dial
  expect(links.filter((l) => l.open).length).toBe(1);
  expect(textOf(await api.events(threadId))).toBe(text);
  expect(await count(threadId, "turn_start")).toBe(turns);
  expect(await count(threadId, "turn_end")).toBe(turns);
};

// First in this file: only this chat's machine is linked then, and nothing else keeps the object in memory.
test("a message on a link lost after the control plane's memory was dropped is answered, once", async () => {
  reset([]);
  const instance = async () => (await api.call<{ instance: string }>("GET", "/v1/edge/status")).instance;
  const t = await api.startThread({ prompt: "Reply with exactly: one" });
  const link = await openLink();
  const before = await instance();
  await Bun.sleep(13_000); // the platform drops an idle object's memory after 10 s
  link.lost = "toAgent";
  await api.call("POST", `/v1/threads/${t.id}/prompt`, { text: "Reply with exactly: two" });
  expect(await instance()).not.toBe(before);
  link.socket.destroy();
  await until(async () => (await count(t.id, "turn_end")) === 2, 15_000);
  await settled(t.id, 2, "onetwo");
}, 60_000);

// The cmux app's terminals: what a shell printed on a link that died is sent again on the next one, also when the control
// plane's memory was dropped before (a machine that slept).
const usable = async () => (await api.machines()).find((x) => x.state === "ready" || x.state === "busy");
const instance = async () => (await api.call<{ instance: string }>("GET", "/v1/edge/status")).instance;
/** A client with a machine, and terminals on it. */
async function holder() {
  reset([]);
  if (!(await usable())) await api.startThread({ prompt: "Reply with exactly: one" });
  const m = (await usable())!;
  const live = await api.live();
  return {
    live,
    open(termId: string) {
      live.send({ op: "term.open", machineId: m.id, termId, cols: 80, rows: 24 });
      return {
        out: () => live.got.flatMap((x) => (x.op === "term.data" && x.termId === termId ? [Buffer.from(x.data, "base64").toString()] : [])).join(""),
        type: (s: string) => live.send({ op: "term.input", termId, data: Buffer.from(s).toString("base64") }),
      };
    },
  };
}
/** A line that prints `what` on a link that is lost: it ran, and what it printed had the time to go out. */
async function printsOnLost(t: { type(s: string): void }, id: string, what: string, then = "") {
  const ran = `${root}/${id}`;
  t.type(`echo ${what}; : > ${ran}${then}\n`);
  await until(() => existsSync(ran), 20_000);
  await Bun.sleep(200);
}
const times = (out: string, said: string[]) => said.map((x) => [x, out.split(x).length - 1]);

for (const dropped of [true, false])
  test(`what a terminal printed on a lost link arrives, once${dropped ? ", after the control plane's memory was dropped" : ""}`, async () => {
    const { live, open } = await holder();
    const t = open(`lost-${dropped}`);
    t.type("echo one-$((1+1))\n");
    await until(() => t.out().includes("one-2"), 15_000);
    const before = await instance();
    if (dropped) await Bun.sleep(13_000);
    const link = lastLink;
    link.lost = "toPlane";
    await printsOnLost(t, `lost-${dropped}`, "two-$((2+2))");
    link.socket.destroy();
    // Without a word more from either side: what is typed on a link that has not answered yet is another matter.
    await until(() => t.out().includes("two-4"), 15_000);
    t.type("echo three-$((3+3))\n");
    await until(() => t.out().includes("three-6"), 15_000);
    if (dropped) expect(await instance()).not.toBe(before);
    expect(times(t.out(), ["one-2", "two-4", "three-6"])).toEqual([["one-2", 1], ["two-4", 1], ["three-6", 1]]);
    live.close();
  }, 60_000);

test("a client with too many terminals to remember how far each came: it stays connected and gets nothing twice after the memory was dropped", async () => {
  const { live, open } = await holder();
  const t = open("many-terminals-first");
  const some = (from: number, to: number) =>
    Array.from({ length: to - from }, (_, i) => {
      const o = open(`many-terminals-${from + i}`);
      o.type("echo up-$((4+4))\n");
      return o;
    });
  t.type("echo one-$((1+1))\n");
  const others = some(10, 29);
  await until(() => t.out().includes("one-2") && others.every((o) => o.out().includes("up-8")), 30_000);
  await Bun.sleep(600); // how far each came is kept by now, and leaves no room for the next ones
  others.push(...some(29, 35));
  await until(() => others.every((o) => o.out().includes("up-8")), 30_000);
  t.type("echo two-$((2+2))\n");
  await until(() => t.out().includes("two-4"), 15_000);
  const before = await instance();
  await Bun.sleep(13_000);
  const link = lastLink;
  await api.call("GET", "/v1/threads"); // the object is there again, with what it kept
  expect(await instance()).not.toBe(before);
  link.socket.destroy();
  await until(() => lastLink !== link, 10_000);
  await Bun.sleep(1_500);
  t.type("echo three-$((3+3))\n");
  await until(() => t.out().includes("three-6"), 15_000);
  expect(times(t.out(), ["one-2", "two-4", "three-6"])).toEqual([["one-2", 1], ["two-4", 1], ["three-6", 1]]);
  expect(others.map((o) => times(o.out(), ["up-8"])[0]![1])).toEqual(others.map(() => 1));
  live.close();
}, 90_000);

test("a link kept though its hello had no answer, whose answer then comes late: what an earlier link lost comes first, and once", async () => {
  const { live, open } = await holder();
  const t = open("late-answer");
  t.type("echo one-$((1+1))\n");
  await until(() => t.out().includes("one-2"), 15_000);
  const link = lastLink;
  link.lost = "toPlane";
  // The first goes with that link; the second waits in the agent for one that answers.
  await printsOnLost(t, "late", "two-$((2+2))", "; sleep 3; echo three-$((3+3))");
  always = { lateMs: 8_000 }; // longer than the agent waits for the last of its tries
  link.socket.destroy();
  await until(() => t.out().includes("three-6"), 45_000);
  await Bun.sleep(9_000); // the late answer, and what the agent makes of it
  expect(t.out().indexOf("two-4")).toBeLessThan(t.out().indexOf("three-6"));
  expect(times(t.out(), ["one-2", "two-4", "three-6"])).toEqual([["one-2", 1], ["two-4", 1], ["three-6", 1]]);
  always = "pass";
  live.close();
}, 90_000);

test("a slow first connection that opens after the second: one link stays, and each message arrives once", async () => {
  reset([{ slowMs: 900 }]);
  const said = words(30);
  const t = await api.startThread({ prompt: `Reply with exactly: ${said}` });
  expect(links.length).toBeGreaterThanOrEqual(2);
  await settled(t.id, 1, said);
}, 60_000);

test("a path where every connection is slower than the first gap still links", async () => {
  reset([], { slowMs: 700 });
  const said = words(5);
  const t = await api.startThread({ prompt: `Reply with exactly: ${said}` });
  await settled(t.id, 1, said);
}, 60_000);

// A machine that wakes may dial twice in a moment: a message that went out on the first link reached nobody. `toPlane`:
// the message arrived and only the agent's word for it was lost, so what is sent again must not run a second turn.
for (const lost of ["toAgent", "toPlane"] as const)
  test(`a message sent on a link that is then replaced is answered, once (lost: ${lost})`, async () => {
    reset([]);
    const t = await api.startThread({ prompt: "Reply with exactly: one" });
    const link = await openLink();
    link.lost = lost;
    await api.call("POST", `/v1/threads/${t.id}/prompt`, { text: "Reply with exactly: two" });
    await Bun.sleep(200); // it is on the link
    link.socket.destroy();
    await until(async () => (await count(t.id, "turn_end")) === 2, 15_000);
    await settled(t.id, 2, "onetwo");
  }, 60_000);

// Stop, an answer and a steer are lost the same way, and are sent again the same way.
const told = async (id: string) => (await api.events(id)).map((e) => e.ev);
/** What is sent from here on reaches nobody; `replace` ends that link, and the agent dials the next. */
const losing = async (lost: "toAgent" | "toPlane" = "toAgent") => {
  const link = await openLink();
  link.lost = lost;
  return { replace: async () => (await Bun.sleep(200), link.socket.destroy()) };
};

test("a lost message that was then stopped does not start on the next link, and the next message does", async () => {
  reset([]);
  const t = await api.startThread({ prompt: "Reply with exactly: one" });
  const l = await losing();
  await api.call("POST", `/v1/threads/${t.id}/prompt`, { text: "Reply with exactly: two" });
  await api.call("POST", `/v1/threads/${t.id}/cancel`);
  await l.replace();
  await settled(t.id, 1, "one");
  await api.call("POST", `/v1/threads/${t.id}/prompt`, { text: "Reply with exactly: three" });
  await until(async () => (await count(t.id, "turn_end")) === 2, 15_000);
  await settled(t.id, 2, "onethree");
}, 60_000);

test("a message stopped while its machine has no link does not start once it links", async () => {
  reset([]);
  const t = await api.startThread({ prompt: "Reply with exactly: one" });
  modes = ["dead"]; // the next connection opens and carries nothing: no link until the one after it
  (await openLink()).socket.destroy();
  await until(() => links.length >= 2, 10_000);
  const sent = api.call("POST", `/v1/threads/${t.id}/prompt`, { text: "Reply with exactly: two" });
  await Bun.sleep(200);
  expect(await count(t.id, "user")).toBe(1); // it still waits for the machine
  await api.call("POST", `/v1/threads/${t.id}/cancel`);
  await sent;
  await settled(t.id, 1, "one");
  expect(await count(t.id, "user")).toBe(2); // the person's words stay in the chat
}, 60_000);

test("a lost Stop still ends the turn", async () => {
  reset([]);
  const t = await api.createThread({ prompt: `Reply with exactly: ${words(400)}` });
  await until(async () => textOf(await api.events(t.id)).length > 40, 30_000);
  const l = await losing();
  await api.call("POST", `/v1/threads/${t.id}/cancel`);
  await l.replace();
  await until(async () => (await count(t.id, "turn_end")) === 1, 30_000);
  expect((await told(t.id)).find((e) => e.t === "turn_end")).toMatchObject({ stop: "cancelled" });
}, 60_000);

test("a lost answer to a permission card still reaches the agent", async () => {
  reset([]);
  const t = await api.createThread({ prompt: "Ask permission: write a file" });
  const card = await until(async () => (await told(t.id)).find((e) => e.t === "permission") as { id: string } | undefined, 30_000);
  const live = await api.live();
  const l = await losing();
  live.send({ op: "permission", threadId: t.id, requestId: card.id, optionId: "allow" });
  await l.replace();
  await until(async () => (await count(t.id, "turn_end")) === 1, 15_000);
  live.close();
  await settled(t.id, 1, "allowed");
}, 60_000);

test("a lost steer still goes into the running turn, once", async () => {
  reset([]);
  const t = await api.createThread({ prompt: `Reply with exactly: ${words(400)}` });
  await until(async () => textOf(await api.events(t.id)).length > 40, 30_000);
  const l = await losing();
  await api.call("POST", `/v1/threads/${t.id}/prompt`, { text: "Reply with exactly: steered", steer: true });
  await l.replace();
  await until(async () => (await count(t.id, "turn_end")) === 2, 30_000);
  const text = textOf(await api.events(t.id));
  expect(text.endsWith("steered")).toBe(true);
  expect(text.split("steered").length).toBe(2);
  expect((await told(t.id)).filter((e) => e.t === "turn_end").map((e) => (e as { stop: string }).stop)).toEqual(["cancelled", "end_turn"]);
}, 60_000);

// The rest of what a person does, lost on its way there (it must still arrive) and with only the agent's word for it lost
// (it is sent again, and must not count twice): each arrival is one event of the chat.
for (const lost of ["toAgent", "toPlane"] as const) {
  test(`an answer to a question arrives, once (lost: ${lost})`, async () => {
    reset([]);
    const t = await api.createThread({ prompt: "Ask question: which color" });
    const card = await until(async () => (await told(t.id)).find((e) => e.t === "question") as { id: string } | undefined, 30_000);
    const l = await losing(lost);
    await api.call("POST", `/v1/threads/${t.id}/answer`, { requestId: card.id, action: "accept", content: { text: "blue" } });
    await l.replace();
    await until(async () => (await count(t.id, "turn_end")) === 1, 15_000);
    await settled(t.id, 1, "blue");
    expect(await count(t.id, "resolved")).toBe(1);
  }, 60_000);

  test(`a changed setting arrives, once (lost: ${lost})`, async () => {
    reset([]);
    const t = await api.startThread({ prompt: "Reply with exactly: one" });
    const l = await losing(lost);
    await api.call("POST", `/v1/threads/${t.id}/config`, { model: "other" });
    await l.replace();
    await until(async () => (await count(t.id, "config")) >= 1, 15_000);
    await settled(t.id, 1, "one");
    expect((await told(t.id)).filter((e) => e.t === "config")).toEqual([{ t: "config", options: { model: "other" } }]);
  }, 60_000);

  test(`a message taken out of the queue does not run (lost: ${lost})`, async () => {
    reset([]);
    const said = words(200);
    const t = await api.createThread({ prompt: `Reply with exactly: ${said}` });
    await until(async () => textOf(await api.events(t.id)).length > 40, 30_000);
    await api.call("POST", `/v1/threads/${t.id}/prompt`, { text: "Reply with exactly: two" });
    const queues = async () => (await told(t.id)).filter((e) => e.t === "queue") as { items: { id: string }[] }[];
    const waiting = await until(async () => (await queues()).at(-1)?.items[0], 10_000);
    const l = await losing(lost);
    await api.call("POST", `/v1/threads/${t.id}/unqueue`, { promptId: waiting.id });
    await l.replace();
    await until(async () => (await count(t.id, "turn_end")) >= 1, 30_000);
    await settled(t.id, 1, said);
    expect((await queues()).map((q) => q.items.length)).toEqual([1, 0]);
  }, 60_000);
}

test("a link lost in the middle of a turn, then one that opens and carries nothing: no message is lost or doubled", async () => {
  reset([]);
  const said = words(150);
  const t = await api.createThread({ prompt: `Reply with exactly: ${said}` });
  await until(async () => textOf(await api.events(t.id)).length > 40, 30_000);
  modes = ["dead"];
  const before = links.length;
  for (const l of links) l.socket.destroy();
  await until(() => links.length >= before + 2, 20_000); // the dead one, and the one after it
  await until(async () => (await api.thread(t.id)).marks.turn_end !== undefined, 30_000);
  await settled(t.id, 1, said);
}, 90_000);
