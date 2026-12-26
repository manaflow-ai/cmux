import { afterAll, beforeAll, expect } from "bun:test";
import { existsSync } from "node:fs";
import { connect, createServer, type Server, type Socket } from "node:net";
import { Typing } from "../../../packages/client/src/typing.ts";
import { apiOf, textOf, until } from "../../../test/control-suite.ts";
import { removeDir, tempDir } from "../../../test/tmp.ts";
import { type EdgeStack, freePort, startEdge } from "../scripts/stack.ts";

// A machine's agent may dial a second time while its first connection is only slow, or after one that opened and then
// carried nothing. The real agent and the real Worker, with a proxy between them that makes a connection slow or dead:
// the control plane is left with one link, and every message of the chat arrives, once.
//
// The stack the machine-two-links*.test.ts files share the code of. Each file starts its own (`stack()`), so they run side
// by side: together they wait two minutes for real delays, most of it for the platform to drop an idle object's memory.

export let root: string;
/** How the next machine connections behave, in order; past the list they pass. */
/** `lateMs`: it opens at once, and what the control plane says on it comes that much later. */
type Mode = "pass" | "dead" | { slowMs: number } | { lateMs: number };
let modes: Mode[] = [];
let always: Mode = "pass";
/** The machine connections since the last reset, and whether the control plane still keeps each. */
export let links: { socket: Socket; open: boolean; lost?: "toAgent" | "toPlane" }[] = [];
/** The newest of them, past a reset. */
export let lastLink: (typeof links)[number];
export const reset = (next: Mode[], rest: Mode = "pass") => {
  modes = next;
  always = rest;
  links = [];
};

/** How the next connections behave, the links still counted from the last `reset`. */
export const nextModes = (next: Mode[]) => void (modes = next);
/** Where the machine's agent dialed last, past the proxy: what a second dial of it asks the control plane for. */
let dialed: string;
export const secondDial = () => new WebSocket(`${rt.url.replace("http", "ws")}${dialed}`);
/** How every connection past the list behaves from now on; `reset` counts the links anew, this does not. */
export const passAs = (rest: Mode) => void (always = rest);

/** The machine's connection. For a moment there is none, when a second dial ended the first and is given up itself. */
export const openLink = () => until(() => links.findLast((l) => l.open));

const proxyTo = (port: number): Server =>
  createServer((c) => {
    const up = connect(port, "127.0.0.1");
    for (const s of [c, up]) s.on("error", () => {});
    c.on("close", () => up.destroy());
    c.once("data", (head: Buffer) => {
      up.write(head);
      const link: (typeof links)[number] = { socket: c, open: true };
      dialed = /^GET (\/v1\/machine[/?]\S*)/.exec(head.toString("latin1"))?.[1] ?? dialed;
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
export const api = apiOf(() => rt.url);

/** Starts this file's stack before its tests and stops it after them. */
export function stack() {
  beforeAll(async () => {
    root = tempDir("edge-two-links");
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
}

export const words = (n: number) => Array.from({ length: n }, (_, i) => `w${i}`).join(" ");
export const count = async (id: string, t: string) => (await api.events(id)).filter((e) => e.ev.t === t).length;
/** One link is left, and what the chat holds is each message once. */
export const settled = async (threadId: string, turns: number, text: string) => {
  await until(() => links.filter((l) => l.open).length === 1, 10_000);
  await Bun.sleep(1_500); // past every timer of the agent's dial
  expect(links.filter((l) => l.open).length).toBe(1);
  expect(textOf(await api.events(threadId))).toBe(text);
  expect(await count(threadId, "turn_start")).toBe(turns);
  expect(await count(threadId, "turn_end")).toBe(turns);
};

// The cmux app's terminals: what a shell printed on a link that died is sent again on the next one, also when the control
// plane's memory was dropped before (a machine that slept).
export const usable = async () => (await api.machines()).find((x) => x.state === "ready" || x.state === "busy");
export const instance = async () => (await api.call<{ instance: string }>("GET", "/v1/edge/status")).instance;
/** A client with a machine, and terminals on it. */
export async function holder() {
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
    /** The same, typed as cmux's own terminal does: numbered, and sent again until the machine has confirmed it. */
    openNumbered(termId: string) {
      let asked = false;
      let read = 0;
      const open = () => {
        asked = true;
        live.send({ op: "term.open", machineId: m.id, termId, cols: 80, rows: 24, typed: typing.from });
      };
      const typing = new Typing({
        send: (d, typed) => (live.send({ op: "term.input", termId, data: Buffer.from(d).toString("base64"), typed, ...(typed.again ? { wake: false } : {}) }), true),
        reopen: open,
        note: () => {},
      });
      setInterval(() => {
        for (; read < live.got.length; read++) {
          const x = live.got[read]!;
          if (x.op !== "term.typed" || x.termId !== termId) continue;
          if (asked && x.w === typing.from.w) typing.opened(x.at);
          else typing.typed(x.at, x.w);
          asked = false;
        }
        typing.tick();
      }, 50).unref();
      open();
      return {
        out: () => live.got.flatMap((x) => (x.op === "term.data" && x.termId === termId ? [Buffer.from(x.data, "base64").toString()] : [])).join(""),
        type: (s: string) => typing.type(Buffer.from(s)),
      };
    },
  };
}
/** A line that prints `what` on a link that is lost: it ran, and what it printed had the time to go out. */
export async function printsOnLost(t: { type(s: string): void }, id: string, what: string, then = "") {
  const ran = `${root}/${id}`;
  t.type(`echo ${what}; : > ${ran}${then}\n`);
  await until(() => existsSync(ran), 20_000);
  await Bun.sleep(200);
}
export const times = (out: string, said: string[]) => said.map((x) => [x, out.split(x).length - 1]);
