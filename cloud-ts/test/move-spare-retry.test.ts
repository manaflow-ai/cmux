import { expect, test } from "bun:test";
import { realpathSync } from "node:fs";
import { join, resolve } from "node:path";
import { newId, type ChatEvent } from "@cloud-ts/protocol";
import type { LocalChats } from "../apps/cmux-bridge/src/acpmux.ts";
import { MoveRegistry, place } from "../apps/cmux-bridge/src/moves.ts";
import { AcpHost } from "../apps/machine/src/agents/acp.ts";
import { CloudClient } from "../packages/client/src/index.ts";
import { Ops } from "../packages/client/src/ops.ts";
import { LocalDriver } from "../server/control/src/drivers/local.ts";
import { moveFeature } from "../server/control/src/features/move.ts";
import { start } from "../server/control/src/main.ts";
import { makeRepo, until } from "./repo-fixture.ts";
import { removeDir, tempDir } from "./tmp.ts";

const harness = { CLOUD_TS_CLAUDE_ACP: `bun ${resolve(import.meta.dir, "fake-acp-session.ts")}` };

// The daemon's side of "chat move": a local ACP session that can stop and load its own transcript.
async function localChat(cwd: string, home: string) {
  const sessionId = newId("s");
  const events: ChatEvent[] = [];
  const open = async (agentSessionId?: string) => {
    const host = new AcpHost("claude", join(home, "chats"), { ...process.env, ...harness, CLOUD_TS_HOME: home });
    return (await host.start({ sessionId, cwd, load: agentSessionId ? { agentSessionId } : undefined }, (e) => events.push(e))).session;
  };
  let session = await open();
  const agentSessionId = session.agentSessionId!;
  const calls: string[] = [];
  const local: LocalChats = {
    async get(id) {
      expect(id).toBe(sessionId);
      return { sessionId, agentSessionId, cwd, harness: "claude", agent: "claude", working: false };
    },
    async stop() {
      calls.push("stop");
      await session.close();
    },
    async open() {
      calls.push("open");
      return "cloud-view";
    },
    async resume(id) {
      expect(id).toBe(sessionId);
      calls.push("resume");
      session = await open(agentSessionId);
    },
    close: () => session.close(),
  };
  const say = async (text: string) => {
    const from = events.length;
    await session.prompt(text);
    return events.slice(from).filter((e) => e.t === "text").map((e) => e.text).join("");
  };
  return { local, calls, sessionId, say };
}

test("a move that times out before the spare links leaves the chat here and can retry on that spare and come back", async () => {
  const dir = realpathSync(tempDir("move-spare-retry"));
  const home = join(dir, "home");
  const chat = await localChat(makeRepo(dir, "me", "project").dir, home);
  const driver = new LocalDriver(join(dir, "machines"));
  // Make just one spare by hand so a routine pool refill cannot mask a duplicate allocation.
  const app = await start({
    port: 0, dataDir: join(dir, "control"), pool: {}, warmAgents: "", idlePauseMs: 0, development: false,
    driver: () => driver, features: [moveFeature({ sweepMs: 0 })], linkWaitMs: 100,
    env: { CLOUD_TS_MACHINE_ENV: JSON.stringify(harness) },
  });
  const c = app.control;
  const client = new CloudClient({ baseUrl: app.url });
  const deps = { client, home, local: chat.local, registry: new MoveRegistry(join(dir, "moves.json")), hostId: "mac" };
  try {
    expect(await chat.say("before")).toBe("turn 1: before");
    // Keep the real agent's hello behind a barrier, independent of how long the machine takes to start.
    const receive = c.onMachineMessage.bind(c);
    const held: Parameters<typeof receive>[] = [];
    c.onMachineMessage = (...args) => { held.push(args); };
    const spare = await c.createMachine({ size: "sm", pooled: true });
    await until(() => held.some(([, , m]) => m.op === "hello"));
    const released: string[] = [];
    const release = c.releaseSpare.bind(c);
    c.releaseSpare = (id, by) => {
      if (id === spare.id && spare.held?.by === by) released.push(by);
      release(id, by);
    };
    const probes: string[] = [];
    const request = c.ctx.requestMachine;
    c.ctx.requestMachine = (id, ns, type, ...rest) => {
      if (ns === "move" && type === "ready") probes.push(id);
      return request(id, ns, type, ...rest);
    };

    // Another caller waiting for the same hello must survive the move's timeout.
    const other = c.waitLink(spare.id);
    await expect(place(deps, chat.sessionId, "cloud")).rejects.toMatchObject({
      status: 502, refusal: { code: "ready_failed" }, message: "the machine did not connect",
    });
    expect(released).toHaveLength(1);
    expect(spare.held).toBeUndefined();
    expect(spare.pooled).toBe(true);
    expect(driver.sizes.size).toBe(1);
    expect(probes).toEqual([]);
    expect(await client.threads()).toEqual([]);
    expect(chat.calls).toEqual([]);
    expect(await chat.say("still here")).toBe("turn 2: still here");
    expect({ waiters: c["linkWaiters"].get(spare.id)?.length, placing: c["placing"].has(spare.id) }).toEqual({ waiters: 1, placing: false });

    c.onMachineMessage = receive;
    for (const args of held) receive(...args);
    await other;
    const moved = await place(deps, chat.sessionId, "cloud");
    expect(moved).toMatchObject({ status: "moved", chatId: released[0] });
    const thread = moved.threadId!;
    expect((await client.threads()).map((t) => [t.id, t.machineId, t.marks.path])).toEqual([[thread, spare.id, "pool"]]);
    expect(probes).toEqual([spare.id]);
    expect(driver.sizes.size).toBe(1);
    expect(chat.calls).toEqual(["stop", "open"]);
    const ops = new Ops(client);
    expect(await ops.chatSend({ thread, text: "away", wait: true, timeout_s: 15 })).toMatchObject({ reply: "turn 3: away" });
    const { events } = await ops.chatRead({ thread });
    expect(events.filter((e) => e.t === "user").map((e) => e.text)).toEqual(["before", "still here", "away"]);

    expect(await place(deps, chat.sessionId, "local")).toMatchObject({ status: "moved", place: "local", chatId: moved.chatId });
    expect(chat.calls).toEqual(["stop", "open", "resume"]);
    expect(await chat.say("home")).toBe("turn 4: home");
  } finally {
    chat.local.close();
    app.stop();
    removeDir(dir);
  }
}, 60_000);
