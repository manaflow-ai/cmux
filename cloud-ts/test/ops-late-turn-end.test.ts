import { afterAll, beforeAll, expect, test } from "bun:test";
import type { ChatEvent } from "@cloud-ts/protocol";
import { CloudClient } from "../packages/client/src/index.ts";
import { Ops } from "../packages/client/src/ops.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// Whoever sends a prompt and waits for its answer (`chat send --wait`, the MCP tools) hears of that prompt's turn, not
// of the one before: a refused turn's error is on the chat a moment before the turn ends, and the next prompt can come
// in between.

const dir = tempDir("ops-late-turn-end");
let app: Awaited<ReturnType<typeof start>>;
const kept = process.env.ECHO_FIRST_TOKEN_MS;
beforeAll(async () => {
  // Slower than this side is with watching the chat: what comes first is seen first. Machines inherit it.
  process.env.ECHO_FIRST_TOKEN_MS = "500";
  app = await start({ port: 0, dataDir: dir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false });
}, 60_000);
afterAll(() => {
  app.stop();
  removeDir(dir);
  if (kept === undefined) delete process.env.ECHO_FIRST_TOKEN_MS;
  else process.env.ECHO_FIRST_TOKEN_MS = kept;
});

/** Puts `ev` on the chat right behind the next prompt, before its agent can say a word. */
function behindTheNextPrompt(ev: ChatEvent) {
  const append = app.control.append.bind(app.control);
  app.control.append = ((id: string, e: ChatEvent) => {
    const r = append(id, e);
    if (e.t === "user") {
      app.control.append = append;
      append(id, ev);
    }
    return r;
  }) as typeof app.control.append;
}

test("an agent that cannot start is said at once: an error and the turn's end, with no start", async () => {
  const client = new CloudClient({ baseUrl: app.url });
  const ops = new Ops(client);
  const machine = await client.createMachine("sm");
  const chat = await client.createThread({ agent: "echo", machineId: machine.id, prompt: "Reply with exactly: one" } as never);
  const send = async (text: string) => (await ops.chatSend({ thread: chat.id, text, wait: true, timeout_s: 20 })) as { state?: string; error?: string };
  expect(await send("Reply with exactly: two")).toMatchObject({ state: "ended" });
  const plane = app.control as unknown as { sendNamed: (...a: unknown[]) => void };
  const real = plane.sendNamed;
  plane.sendNamed = () => {}; // the prompt reaches no agent
  const append = app.control.append.bind(app.control);
  try {
    const error: ChatEvent = { t: "error", message: "the agent cannot start" };
    const end: ChatEvent = { t: "turn_end", stop: "error" };
    for (const events of [[error, end], [end, error]]) {
      app.control.append = ((id: string, e: ChatEvent) => {
        const r = append(id, e);
        if (e.t === "user") for (const ev of events) append(id, ev);
        return r;
      }) as typeof app.control.append;
      const t0 = performance.now();
      expect(await send("Reply with exactly: three")).toMatchObject({ state: "failed", error: "the agent cannot start" });
      expect(performance.now() - t0).toBeLessThan(5_000); // not at the end of the 20 s it may wait
    }
  } finally {
    app.control.append = append;
    plane.sendNamed = real;
  }
}, 60_000);

test("the end of the turn before, coming after the next prompt, is not taken for that prompt's answer", async () => {
  const client = new CloudClient({ baseUrl: app.url });
  const ops = new Ops(client);
  const machine = await client.createMachine("sm");
  const chat = await client.createThread({ agent: "echo", machineId: machine.id, prompt: "Reply with exactly: one" } as never);
  const send = async (text: string) => (await ops.chatSend({ thread: chat.id, text, wait: true, timeout_s: 20 })) as { state?: string; reply?: string; stop?: string };
  expect(await send("Reply with exactly: two")).toMatchObject({ state: "ended", reply: "two" });
  behindTheNextPrompt({ t: "turn_end", stop: "error" });
  expect(await send("Reply with exactly: three")).toMatchObject({ state: "ended", reply: "three", stop: "end_turn" });
  // A prompt stopped before the agent took it has no start: its end counts. (This one never reaches the agent.)
  behindTheNextPrompt({ t: "turn_end", stop: "cancelled" });
  const plane = app.control as unknown as { sendNamed: (...a: unknown[]) => void };
  plane.sendNamed = () => {};
  expect(await send("Reply with exactly: four")).toMatchObject({ state: "ended", stop: "cancelled" });
}, 60_000);
