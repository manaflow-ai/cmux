import { expect, test } from "bun:test";
import { mkdirSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { type Json, RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A draft's standby ask (`cloud_prewarm`) comes from a session the page makes for it and ends on the answer,
// and ending the session ends the bridge's process. So the answer waits until the backend has the ask: answered
// first, the ask was still reading the backend's capabilities when the process went, and no standby was made.

const BRIDGE = resolve(import.meta.dir, "../apps/cmux-bridge/src/main.ts");

test.each(["empty", "probing", "changed", "during"])("cloud_prewarm waits for the ask without opening the draft twice (%s)", async (scenario) => {
  const dir = tempDir("bridge-prewarm-ask-test");
  const posts: Json[] = [];
  const entered = Promise.withResolvers<void>();
  const release = Promise.withResolvers<void>();
  let reads = 0;
  let probes = 0;
  const backend = Bun.serve({
    port: 0,
    async fetch(req) {
      const path = new URL(req.url).pathname;
      if (path === "/v1/harnesses/echo/probe") probes++;
      // A backend that takes its time, as a hosted one does.
      await Bun.sleep(150);
      if (path === "/v1/capabilities") return Response.json({ features: { prewarm: true }, sizes: [] });
      if (path === "/v1/prewarm" && req.method === "POST") {
        posts.push((await req.json()) as Json);
        entered.resolve();
        if (scenario === "during") await release.promise;
        return Response.json({ state: "made", machineId: "m_spare" });
      }
      if (path === "/v1/harnesses") {
        reads++;
        // An available agent that has not yet reported its options is deliberately not cached.
        return Response.json({ harnesses: scenario === "empty" ? [] : [{ id: "echo", name: "Echo", available: true }] });
      }
      if (path === "/v1/machines") return Response.json({ machines: [] });
      if (path === "/v1/threads") return Response.json({ threads: [] });
      return Response.json({});
    },
  });
  const proc = Bun.spawn(["bun", BRIDGE], {
    stdin: "pipe",
    stdout: "pipe",
    stderr: "inherit",
    env: {
      ...process.env,
      BUN_OPTIONS: "",
      CMUX_CLOUD_V2_URL: `http://127.0.0.1:${backend.port}`,
      CMUX_CLOUD_V2_TOKEN: "tok-test",
      CMUX_CLOUD_V2_AGENT: "echo",
      CMUX_CLOUD_V2_STATE: `${dir}/state`,
      CMUX_CLOUD_V2_GITHUB_LOGIN: "off",
      CMUX_CLOUD_V2_HOST: "off",
      CMUX_CLOUD_V2_AUTO: "off",
      CMUX_CLOUD_V2_FOLDERS: "off",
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
    const s = await peer.request<Json & { sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] });
    if (scenario === "changed") await peer.request("session/set_mode", { sessionId: s.sessionId, modeId: "plan" });
    const warming = peer.request<Json>("session/set_config_option", { sessionId: s.sessionId, configId: "cloud_prewarm", value: "md:claude" });
    if (scenario === "during") {
      await entered.promise;
      await peer.request("session/set_mode", { sessionId: s.sessionId, modeId: "plan" });
      release.resolve();
    }
    const answer = await warming;
    // The page ends the session here.
    proc.kill();
    expect(posts).toEqual([{ size: "md", agent: "claude" }]);
    expect(probes).toBe(scenario === "empty" ? 0 : 1);
    if (scenario === "changed" || scenario === "during") {
      expect(answer.modes).toMatchObject({ currentModeId: "plan" });
      expect(reads).toBeGreaterThan(1);
    } else {
      expect(answer.configOptions).toEqual(s.configOptions);
      expect(answer.models).toEqual(s.models);
      expect(answer.modes).toEqual(s.modes);
      expect(reads).toBe(1);
    }
  } finally {
    release.resolve();
    proc.kill();
    backend.stop(true);
    removeDir(dir);
  }
}, 30_000);

test("a hidden agent-home session with warm harnesses.json still delivers GET /v1/harnesses before announcing machines", async () => {
  const dir = tempDir("bridge-harnesses-warm-test");
  const agentHome = join(dir, "agent-home");
  mkdirSync(agentHome, { recursive: true });
  writeFileSync(join(agentHome, ".cmux-agent-home"), "");
  let harnessesHits = 0;
  let harnessesFinished = false;
  const backend = Bun.serve({
    port: 0,
    async fetch(req) {
      const path = new URL(req.url).pathname;
      if (path === "/v1/harnesses") {
        harnessesHits++;
        // Slower than /v1/machines so the race is real: announceMachines must wait for this refresh to land.
        await Bun.sleep(250);
        harnessesFinished = true;
        return Response.json({
          harnesses: [
            {
              id: "claude",
              name: "Claude Code",
              available: true,
              options: { model: "claude-sonnet-4-5", models: [{ id: "claude-sonnet-4-5", name: "Sonnet 4.5" }] },
            },
          ],
        });
      }
      if (path === "/v1/machines") return Response.json({ machines: [] });
      if (path === "/v1/threads") return Response.json({ threads: [] });
      if (path === "/v1/capabilities") return Response.json({ features: { prewarm: true }, sizes: [] });
      return Response.json({});
    },
  });
  const baseUrl = `http://127.0.0.1:${backend.port}`;
  // Pre-seed harnesses.json so `session/new` takes the cached fast path and triggers `readHarnesses` in the background.
  const stateFile = join(dir, "state", "sessions.json");
  mkdirSync(join(dir, "state"), { recursive: true });
  writeFileSync(
    join(dir, "state", "harnesses.json"),
    JSON.stringify({
      [`${baseUrl}||`]: {
        at: Date.now(),
        list: [
          {
            id: "claude",
            name: "Claude Code",
            available: true,
            options: { model: "claude-sonnet-4-5", models: [{ id: "claude-sonnet-4-5", name: "Sonnet 4.5" }] },
          },
        ],
      },
    }),
  );
  const proc = Bun.spawn(["bun", BRIDGE], {
    stdin: "pipe",
    stdout: "pipe",
    stderr: "inherit",
    env: {
      ...process.env,
      BUN_OPTIONS: "",
      CMUX_CLOUD_V2_URL: baseUrl,
      CMUX_CLOUD_V2_TOKEN: "tok-test",
      CMUX_CLOUD_V2_AGENT: "claude",
      CMUX_CLOUD_V2_STATE: stateFile,
      CMUX_CLOUD_V2_GITHUB_LOGIN: "off",
      CMUX_CLOUD_V2_HOST: "off",
      CMUX_CLOUD_V2_AUTO: "off",
      CMUX_CLOUD_V2_FOLDERS: "off",
    },
  });
  const peer = new RpcPeer((line) => {
    proc.stdin.write(line);
    proc.stdin.flush();
  });
  let announcedMachines!: () => void;
  const gotMachines = new Promise<void>((r) => (announcedMachines = r));
  peer.onNotify = (method, params) => {
    if (method !== "session/update") return;
    const meta = ((params.update as Json)?._meta as Json | undefined)?.["cmux.cloud"] as Json | undefined;
    if (meta?.machines) announcedMachines();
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
    await peer.request("session/new", { cwd: agentHome, mcpServers: [] });
    await gotMachines;
    // `cloudV2Told` kills the bridge immediately upon seeing `machines` in the journal.
    proc.kill();
    expect(harnessesHits).toBe(1);
    expect(harnessesFinished).toBe(true);
  } finally {
    proc.kill();
    backend.stop(true);
    removeDir(dir);
  }
}, 30_000);

test("draft-open GET /v1/harnesses carries cloud.defaultMachineSize so the server prewarms the default size", async () => {
  const dir = tempDir("bridge-harnesses-size-test");
  const configFile = join(dir, "cmux-next.json");
  writeFileSync(configFile, JSON.stringify({ cloud: { defaultMachineSize: "md" } }));
  const harnessQueries: string[] = [];
  const backend = Bun.serve({
    port: 0,
    fetch(req) {
      const url = new URL(req.url);
      if (url.pathname === "/v1/harnesses") {
        harnessQueries.push(url.search);
        return Response.json({ harnesses: [] });
      }
      if (url.pathname === "/v1/machines") return Response.json({ machines: [] });
      if (url.pathname === "/v1/threads") return Response.json({ threads: [] });
      if (url.pathname === "/v1/capabilities") return Response.json({ features: { prewarm: true }, sizes: [] });
      return Response.json({});
    },
  });
  const proc = Bun.spawn(["bun", BRIDGE], {
    stdin: "pipe",
    stdout: "pipe",
    stderr: "inherit",
    env: {
      ...process.env,
      BUN_OPTIONS: "",
      CMUX_NEXT_CONFIG_FILE: configFile,
      CMUX_CLOUD_V2_URL: `http://127.0.0.1:${backend.port}`,
      CMUX_CLOUD_V2_TOKEN: "tok-test",
      CMUX_CLOUD_V2_AGENT: "echo",
      CMUX_CLOUD_V2_STATE: `${dir}/state`,
      CMUX_CLOUD_V2_GITHUB_LOGIN: "off",
      CMUX_CLOUD_V2_HOST: "off",
      CMUX_CLOUD_V2_AUTO: "off",
      CMUX_CLOUD_V2_FOLDERS: "off",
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
    const s = await peer.request<{ _meta?: { "cmux.cloud"?: { size?: { id?: string } } } }>("session/new", { cwd: "/tmp", mcpServers: [] });
    expect(s._meta?.["cmux.cloud"]?.size?.id).toBe("md");
    expect(harnessQueries).toEqual(["?size=md"]);
  } finally {
    proc.kill();
    backend.stop(true);
    removeDir(dir);
  }
}, 30_000);
