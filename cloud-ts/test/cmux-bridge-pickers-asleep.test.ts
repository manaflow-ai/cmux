import { afterAll, beforeAll, expect, test } from "bun:test";
import { existsSync, mkdirSync, readFileSync, rmSync } from "node:fs";
import { resolve } from "node:path";
import type { HarnessInfo } from "@cloud-ts/protocol";
import { keepHarnesses, keptHarnesses, withKept } from "../apps/cmux-bridge/src/bridge.ts";
import { RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";

// The composer's pickers while no machine of the account is awake. The control plane lists what its machines
// report, so with all of them asleep (or none made yet) it listed nothing, the bridge answered a new chat with no
// models, and the composer's chip named the bridge profile ("CV Cloud V2") with no model to pick. The bridge now
// keeps the lists it last heard and, with none ever heard, still names the chat's agent.
// The backend here is a stand-in whose harness list a test sets.

const BRIDGE = resolve(import.meta.dir, "../apps/cmux-bridge/src/main.ts");
const dir = `/tmp/cloud-ts-bridge-asleep-test-${process.pid}`;
let backend: ReturnType<typeof Bun.serve>;
let listed: HarnessInfo[] = [];

const CLAUDE: HarnessInfo = {
  id: "claude",
  name: "Claude Code",
  available: true,
  options: {
    model: "claude-opus-5-5",
    effort: "high",
    models: [
      { id: "claude-opus-5-5", name: "Opus 5.5" },
      { id: "claude-sonnet-5-5", name: "Sonnet 5.5" },
    ],
    efforts: [
      { id: "low", name: "Low" },
      { id: "high", name: "High" },
    ],
  },
};

beforeAll(() => {
  mkdirSync(dir, { recursive: true });
  backend = Bun.serve({
    port: 0,
    fetch: (req) => {
      const url = new URL(req.url);
      if (url.pathname === "/v1/harnesses") return Response.json({ harnesses: listed });
      return Response.json({ error: "not here" }, { status: 404 });
    },
  });
});
afterAll(() => {
  backend.stop(true);
  rmSync(dir, { recursive: true, force: true });
});

type Pickers = {
  models?: { currentModelId: string; availableModels: { modelId: string; name: string }[] };
  configOptions: { id: string; currentValue: string; options: { value: string }[] }[];
};

/** A new chat's pickers, as a fresh bridge process (cmux runs one per chat) answers `session/new`. */
async function pickers(state: string, agent = "claude"): Promise<Pickers> {
  const proc = Bun.spawn(["bun", BRIDGE], {
    stdin: "pipe",
    stdout: "pipe",
    stderr: "ignore",
    env: {
      ...process.env,
      BUN_OPTIONS: "",
      CMUX_CLOUD_V2_URL: `http://127.0.0.1:${backend.port}`,
      CMUX_CLOUD_V2_TOKEN: "tok-test",
      CMUX_CLOUD_V2_TEAM: "",
      CMUX_CLOUD_V2_AGENT: agent,
      CMUX_CLOUD_V2_MODELS: "",
      CMUX_CLOUD_V2_STATE: `${dir}/${state}`,
      CMUX_CLOUD_V2_GITHUB_LOGIN: "off",
      CMUX_CLOUD_V2_HOST: "off",
      CMUX_NEXT_CONFIG_FILE: `${dir}/no-settings.json`,
    },
  });
  const peer = new RpcPeer((line) => {
    proc.stdin.write(line);
    proc.stdin.flush();
  });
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
    return await peer.request<Pickers>("session/new", { cwd: "/tmp", mcpServers: [] });
  } finally {
    proc.kill();
  }
}

test("no machine has ever reported: a new chat still has a model, named for its agent, and effort levels", async () => {
  listed = [];
  const made = await pickers("never");
  expect(made.models).toEqual({ currentModelId: "claude/default", availableModels: [{ modelId: "claude/default", name: "Claude Code default" }] });
  expect(made.configOptions.find((o) => o.id === "effort")!.options.map((o) => o.value)).toEqual(["low", "medium", "high", "xhigh", "max"]);
  // An agent the bridge has no name for is named by its id, never left out.
  expect((await pickers("never", "pi")).models!.availableModels).toEqual([{ modelId: "pi/default", name: "pi default" }]);
}, 30_000);

test("every machine asleep: a new chat's models and levels are the ones this computer last heard", async () => {
  listed = [CLAUDE, { id: "codex", name: "Codex", available: true }];
  const awake = await pickers("heard");
  expect(awake.models!.availableModels.map((m) => m.modelId)).toEqual(["claude/claude-opus-5-5", "claude/claude-sonnet-5-5", "codex/default"]);
  expect(existsSync(`${dir}/heard/cloud-v2-harnesses.json`)).toBe(true);
  // Only what has pickers is kept, and nothing of the account (no token, no command line).
  const file = readFileSync(`${dir}/heard/cloud-v2-harnesses.json`, "utf8");
  expect(file).not.toContain("tok-test");
  expect(Object.values(JSON.parse(file) as Record<string, HarnessInfo[]>)[0]!.map((h) => h.id)).toEqual(["claude"]);

  // The machines go to sleep: the control plane lists nothing, as the hosted one does with no link up. The list
  // another chat's bridge read a moment ago (harness-cache.ts, kept five minutes) has aged out by then.
  rmSync(`${dir}/heard/harnesses.json`, { force: true });
  listed = [];
  const asleep = await pickers("heard");
  expect(asleep.models).toEqual({
    currentModelId: "claude/claude-opus-5-5",
    availableModels: [
      { modelId: "claude/claude-opus-5-5", name: "Opus 5.5" },
      { modelId: "claude/claude-sonnet-5-5", name: "Sonnet 5.5" },
    ],
  });
  const effort = asleep.configOptions.find((o) => o.id === "effort")!;
  expect([effort.currentValue, effort.options.map((o) => o.value)]).toEqual(["high", ["low", "high"]]);

  // A machine that lists the harness with no pickers yet (installed, never started) keeps the heard ones.
  listed = [{ id: "claude", name: "Claude Code", available: true }];
  expect((await pickers("heard")).models!.availableModels.map((m) => m.modelId)).toEqual(["claude/claude-opus-5-5", "claude/claude-sonnet-5-5"]);
}, 30_000);

test("the kept lists are per control plane, and what a machine reports now wins over them", () => {
  const state = `${dir}/unit/state.json`;
  keepHarnesses(state, "https://one.test", [CLAUDE, { id: "codex", name: "Codex", available: true }]);
  expect(keptHarnesses(state, "https://one.test").map((h) => h.id)).toEqual(["claude"]);
  expect(keptHarnesses(state, "https://two.test")).toEqual([]);
  expect(keptHarnesses(`${dir}/none/state.json`, "https://one.test")).toEqual([]);
  const newer: HarnessInfo = { ...CLAUDE, options: { ...CLAUDE.options, model: "claude-sonnet-5-5" } };
  expect(withKept([newer], [CLAUDE])).toEqual([newer]);
  expect(withKept([{ id: "claude", name: "Claude Code", available: false }], [CLAUDE])).toEqual([{ id: "claude", name: "Claude Code", available: false, options: CLAUDE.options }]);
  expect(withKept([], [CLAUDE])).toEqual([CLAUDE]);
});
