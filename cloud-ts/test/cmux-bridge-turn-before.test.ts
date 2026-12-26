import { afterAll, beforeAll, expect, test } from "bun:test";
import { resolve } from "node:path";
import { type Json, RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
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
beforeAll(async () => {
  process.env.ECHO_FIRST_TOKEN_MS = "700"; // a turn is under way long enough to send a prompt into it
  app = await start({ port: 0, dataDir: `${dir}/control`, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, apiToken: "tok-test" });
  proc = spawn();
}, 60_000);
afterAll(() => {
  proc.kill();
  app.stop();
  removeDir(dir);
  if (kept === undefined) delete process.env.ECHO_FIRST_TOKEN_MS;
  else process.env.ECHO_FIRST_TOKEN_MS = kept;
});

async function until(f: () => boolean, ms = 30_000) {
  for (const end = Date.now() + ms; !f(); await Bun.sleep(5)) if (Date.now() > end) throw new Error("timeout");
}

test("a prompt sent while another turn is ending is answered with its own turn", async () => {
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
