import { expect } from "bun:test";
import { existsSync } from "node:fs";
import { resolve } from "node:path";
import { type Json, RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { afterAll, beforeAll, type Plane, start, test } from "./plane.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A start Cloud refuses by a rule only once its machine is up (the hosted backend's model access check:
// `cloud_setup_required`, no model login reaches the machine). The refusal arrives as the thread's `error` event
// with a code, after the start was let in. The bridge ends the chat's turn as it does a refusal at the gates:
// Cloud's words on the chat, the code on the chat's state, and no failed request for the pane to read a cause from.

const BRIDGE = resolve(import.meta.dir, "../apps/cmux-bridge/src/main.ts");
const SERVER = resolve(import.meta.dir, "../server/control/src");
const dir = tempDir("bridge-late-refusal-test");
const WORDS = "Claude is not set up for Cloud: no team model route reaches this machine (team-unreachable) and Claude is not signed in on it.";
let app: Plane | undefined;

beforeAll(async () => {
  // The refusing rule is a feature of the plane's own kind: only a tree that still holds the plane has it.
  if (!existsSync(`${SERVER}/refusal.ts`)) return;
  const { Refused } = (await import(`${SERVER}/refusal.ts`)) as { Refused: new (code: string, message: string, details?: Json, status?: number) => Error };
  const { FEATURES } = (await import(`${SERVER}/features/index.ts`)) as { FEATURES: unknown[] };
  const refusing = {
    name: "test-model-access",
    beforeSessionStart() {
      throw new Refused("cloud_setup_required", WORDS, { family: "claude", reason: "team-unreachable" }, 409);
    },
  };
  app = await start({ port: 0, dataDir: `${dir}/control`, pool: { sm: 1 }, warmAgents: "", idlePauseMs: 0, development: false, apiToken: "tok-test", features: [...FEATURES, refusing] });
});
afterAll(() => {
  app?.stop();
  removeDir(dir);
});

type Update = { sessionUpdate: string; content?: { text?: string }; _meta?: Json } & Json;

test("a refusal that comes once the machine is up ends the turn in Cloud's words, with its code on the chat", async () => {
  if (!app) return;
  const proc = Bun.spawn(["bun", BRIDGE], {
    stdin: "pipe",
    stdout: "pipe",
    stderr: "ignore",
    env: { ...process.env, BUN_OPTIONS: "", CMUX_CLOUD_V2_URL: app.url, CMUX_CLOUD_V2_TOKEN: "tok-test", CMUX_CLOUD_V2_AGENT: "echo", CMUX_CLOUD_V2_STATE: `${dir}/state` },
  });
  const peer = new RpcPeer((line) => {
    proc.stdin.write(line);
    proc.stdin.flush();
  });
  const updates: Update[] = [];
  peer.onNotify = (method, params) => {
    if (method === "session/update") updates.push(params.update as Update);
  };
  void (async () => {
    const dec = new TextDecoder();
    const reader = proc.stdout.getReader();
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      peer.feed(dec.decode(value, { stream: true }));
    }
  })();
  try {
    await peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    const { sessionId } = await peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] });
    // Not a failed request: the prompt ends, as a refusal at the gates ends it.
    const ended = await peer.request<{ stopReason: string }>("session/prompt", { sessionId, prompt: [{ type: "text", text: "hello" }] });
    expect(ended.stopReason).toBe("end_turn");
    const said = updates.filter((u) => u.sessionUpdate === "session_info_update").map((u) => u._meta?.["cmux.cloud"] as Json | undefined);
    // Let in first (the gates passed), refused after.
    expect(said.some((m) => m?.admitted === true && m.refusal === null)).toBe(true);
    const refusal = said.map((m) => m?.refusal as { code: string; message: string; details?: Json } | null | undefined).filter(Boolean).at(-1);
    expect(refusal).toMatchObject({ code: "cloud_setup_required", details: { family: "claude" } });
    const text = updates
      .filter((u) => u.sessionUpdate === "agent_message_chunk")
      .map((u) => u.content?.text ?? "")
      .join("");
    expect(text).toContain("Claude is not set up for Cloud");
  } finally {
    proc.kill();
  }
}, 60_000);
