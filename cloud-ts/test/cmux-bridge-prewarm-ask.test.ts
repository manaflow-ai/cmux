import { expect, test } from "bun:test";
import { resolve } from "node:path";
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
