import { expect, test } from "bun:test";
import { mkdirSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { type Json, RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A draft's standby ask (`cloud_prewarm`) comes from a session the page makes for it and ends on the answer,
// and ending the session ends the bridge's process. So the answer waits until the backend has the ask: answered
// first, the ask was still reading the backend's capabilities when the process went, and no standby was made.

const BRIDGE = resolve(import.meta.dir, "../apps/cmux-bridge/src/main.ts");

test("cloud_prewarm is answered only once the backend has the ask, so a session ended on the answer still made the standby", async () => {
  const dir = tempDir("bridge-prewarm-ask-test");
  const posts: Json[] = [];
  const backend = Bun.serve({
    port: 0,
    async fetch(req) {
      const path = new URL(req.url).pathname;
      // A backend that takes its time, as a hosted one does.
      await Bun.sleep(150);
      if (path === "/v1/capabilities") return Response.json({ features: { prewarm: true }, sizes: [] });
      if (path === "/v1/prewarm" && req.method === "POST") {
        posts.push((await req.json()) as Json);
        return Response.json({ state: "made", machineId: "m_spare" });
      }
      if (path === "/v1/harnesses") return Response.json({ harnesses: [] });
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
    const s = await peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] });
    await peer.request("session/set_config_option", { sessionId: s.sessionId, configId: "cloud_prewarm", value: "md:claude" });
    // The page ends the session here.
    proc.kill();
    expect(posts).toEqual([{ size: "md", agent: "claude" }]);
  } finally {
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
