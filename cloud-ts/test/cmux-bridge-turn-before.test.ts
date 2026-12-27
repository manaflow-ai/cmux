import { afterAll, afterEach, beforeAll, beforeEach, expect, test } from "bun:test";
import { resolve } from "node:path";
import { type Json, RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { CloudClient } from "../packages/client/src/index.ts";
import { FEATURES } from "../server/control/src/features/index.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A prompt of cmux's is answered with its own turn. A chat can have another turn under way that cmux did not send (a
// move to Cloud goes on with "Continue.", another client writes in it), and that one can end when the prompt is already
// sent: before the prompt is in the chat's log, or after it, while it waits in the machine's queue.

const dir = tempDir("bridge-turn-before");
const kept = process.env.ECHO_FIRST_TOKEN_MS;
let app: Awaited<ReturnType<typeof start>>;
let proc: ReturnType<typeof spawn>;
const spawn = () =>
  Bun.spawn(["bun", resolve(import.meta.dir, "../apps/cmux-bridge/src/main.ts")], {
    stdin: "pipe",
    stdout: "pipe",
    stderr: "inherit",
    env: {
      ...process.env,
      BUN_OPTIONS: "",
      CMUX_CLOUD_V2_URL: app.url,
      CMUX_CLOUD_V2_TOKEN: "tok-test",
      CMUX_CLOUD_V2_AGENT: "echo",
      CMUX_CLOUD_V2_STATE: `${dir}/state`,
      CMUX_CLOUD_V2_GITHUB_LOGIN: "off",
      CMUX_CLOUD_V2_HOST: "off",
      CMUX_NEXT_CONFIG_FILE: `${dir}/no-settings.json`,
    },
  });
const placing = Promise.withResolvers<void>();
const release = Promise.withResolvers<void>();
beforeAll(async () => {
  process.env.ECHO_FIRST_TOKEN_MS = "700"; // a turn is under way long enough to send a prompt into it
  app = await start({
    port: 0, dataDir: `${dir}/control`, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, apiToken: "tok-test",
    features: [...FEATURES, {
      name: "hold-first-prompt",
      async placeThread(req) {
        if (req.prompt === "Reply with exactly: interrupted") {
          placing.resolve();
          await release.promise;
        }
        return null;
      },
    }],
  });
}, 60_000);
beforeEach(() => { proc = spawn(); });
afterEach(() => { proc.kill(); });
afterAll(() => {
  app.stop();
  removeDir(dir);
  if (kept === undefined) delete process.env.ECHO_FIRST_TOKEN_MS;
  else process.env.ECHO_FIRST_TOKEN_MS = kept;
});

async function until(f: () => boolean, ms = 30_000) {
  for (const end = Date.now() + ms; !f(); await Bun.sleep(5)) if (Date.now() > end) throw new Error("timeout");
}

async function chat() {
  const peer = new RpcPeer((line) => {
    proc.stdin.write(line);
    proc.stdin.flush();
  });
  let said = "";
  peer.onNotify = (method, params) => {
    const u = (params as { update?: { sessionUpdate: string; content?: { text?: string } } }).update;
    if (method === "session/update" && u?.sessionUpdate === "agent_message_chunk") said += u.content?.text ?? "";
  };
  void (async () => {
    const dec = new TextDecoder();
    const reader = proc.stdout.getReader();
    for (let r = await reader.read(); !r.done; r = await reader.read()) peer.feed(dec.decode(r.value, { stream: true }));
  })();
  await peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const { sessionId } = await peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] });
  const send = async (word: string) => {
    const r = await peer.request<{ stopReason: string; _meta: Json }>("session/prompt", { sessionId, prompt: [{ type: "text", text: `Reply with exactly: ${word}` }] });
    return { stop: r.stopReason, threadId: (r._meta["cmux.cloud"] as { threadId: string }).threadId, said };
  };
  return { sessionId, send };
}

test("another client stops the first prompt before its machine starts", async () => {
  const { sessionId, send } = await chat();
  const first = send("interrupted");
  await placing.promise;
  const thread = app.control.listThreads().find((t) => t.clientRef === sessionId)!;
  try {
    expect(thread.status).toBe("starting");
    expect(thread.marks.session_sent).toBeUndefined();
    const other = new CloudClient({ baseUrl: app.url, token: "tok-test" });
    await other.cancel(thread.id);
  } finally {
    release.resolve();
  }
  await until(() => thread.marks.session_ready !== undefined);
  const events = app.store.events(thread.id).map((e) => e.ev);
  expect(events.filter((e) => e.t === "user")).toHaveLength(1);
  expect(events.filter((e) => e.t === "turn_start" || e.t === "turn_end")).toEqual([{ t: "turn_end", stop: "cancelled" }]);
  expect(await Promise.race([first, Bun.sleep(3000).then(() => "still waiting")])).toEqual({ threadId: thread.id, stop: "cancelled", said: "" });
  expect(await send("after stop")).toEqual({ threadId: thread.id, stop: "end_turn", said: "after stop" });
}, 60_000);

test("a prompt sent while another turn is ending is answered with its own turn", async () => {
  const { send } = await chat();
  const { threadId } = await send("one");
  const events = () => app.store.events(threadId).map((e) => e.ev);
  const count = (t: string) => events().filter((e) => e.t === t).length;
  const control = app.control as { prompt: typeof app.control.prompt };
  const real = control.prompt.bind(app.control);

  // It waits in the machine's queue when the other turn ends.
  await real(threadId, "Reply with exactly: other");
  await until(() => count("turn_start") === 2);
  const queued = await send("two");
  expect(queued.stop).toBe("end_turn");
  expect(queued.said).toBe("oneothertwo");

  // The other turn ends before the prompt is in the log.
  await real(threadId, "Reply with exactly: more");
  await until(() => count("turn_start") === 4);
  control.prompt = async (...a) => {
    await until(() => count("turn_end") === 4);
    await Bun.sleep(200); // the bridge has heard of that end
    return real(...a);
  };
  try {
    const late = await send("three");
    expect(late.stop).toBe("end_turn");
    expect(late.said).toBe("oneothertwomorethree");
  } finally {
    control.prompt = real;
  }
}, 120_000);
