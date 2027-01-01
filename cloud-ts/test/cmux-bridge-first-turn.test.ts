import { expect, test } from "bun:test";
import { resolve } from "node:path";
import { removeDir, tempDir } from "./tmp.ts";

const bridge = resolve(import.meta.dir, "../apps/cmux-bridge/src/main.ts");
const mount = "/v1/cloud/v2";

// Exercise the signed-in bridge contract. The server chooses the backend and may assign a machine later.
for (const mcp of [false, true]) {
  for (const scenario of ["new", "legacy", "pending", "refused", "missing-thread", "missing-session", "blank-thread", "wrong-start", "wrong-machine"]) {
    test(`${mcp ? "cloud_start_chat" : "cloud start-chat"} first turn: ${scenario}`, async () => {
      const dir = tempDir("first-turn");
      const calls: string[] = [];
      const starts: Record<string, unknown>[] = [];
      const selected = scenario === "wrong-machine" || scenario === "pending";
      const server = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        async fetch(req) {
          const path = new URL(req.url).pathname;
          calls.push(req.method + " " + path);
          if (req.headers.get("authorization") !== "Bearer fixture" || req.headers.get("x-cmux-team") !== "team_fixture" || req.headers.get("x-cmux-build-space") !== "dev:fixture")
            return new Response(null, { status: 401 });
          const machine = { id: "m_one", name: "studio" };
          if (path === mount + "/v1/machines") return Response.json({ machines: [machine] });
          if (path === mount + "/v1/machines/m_one") return Response.json({ machine });
          if (path === mount + "/v1/plan/admit") return Response.json({ ok: true });
          if (path !== mount + "/v1/threads") return new Response(null, { status: 404 });
          const body = await req.json() as Record<string, unknown>;
          starts.push(body);
          if (scenario === "refused") return Response.json({ code: "plan.denied", error: "denied" }, { status: 403 });
          if (scenario === "missing-thread") return Response.json({});
          return Response.json({
            thread: {
              id: scenario === "blank-thread" ? "  " : "th_one",
              sessionId: scenario === "missing-session" ? undefined : "s_one",
              clientRef: scenario === "legacy" ? undefined : scenario === "wrong-start" ? "cli_other" : body.clientRef,
              machineId: scenario === "wrong-machine" ? "m_other" : null,
              agent: "echo",
              marks: {},
            },
          });
        },
      });
      try {
        const args = { prompt: "first turn", mode: "default", machine: selected ? "studio" : undefined, github_login: false, model_login: false };
        const call = { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "cloud_start_chat", arguments: args } };
        const cli = ["cloud", "start-chat", "--json", "--prompt=first turn", "--mode=default", "--no-github-login", "--no-model-login"];
        if (selected) cli.push("--machine=studio");
        const proc = Bun.spawn([process.execPath, bridge, ...(mcp ? ["mcp"] : cli)], {
          env: {
            HOME: dir, PATH: process.env.PATH, CMUX_CLOUD_V2_STATE: dir,
            CMUX_CLOUD_V2_URL: server.url.origin + mount, CMUX_CLOUD_V2_TOKEN: "fixture",
            CMUX_CLOUD_V2_AGENT: "echo", CMUX_CLOUD_V2_TEAM: "team_fixture", CMUX_BUILD_SPACE: "dev:fixture",
            ...(mcp ? { CMUX_CALLER_HOME_CHAT: "1" } : { CMUX_AGENT_SESSION: "fixture" }),
          },
          stdin: mcp ? new Blob([JSON.stringify(call) + "\n"]) : "ignore",
          stdout: "pipe",
          stderr: "inherit",
        });
        const output = (await new Response(proc.stdout).json()) as { code?: string; result: { isError?: boolean; structuredContent: { error: { code: string } } } };
        const code = await proc.exited;
        const answer = mcp ? output.result.structuredContent : output;
        expect(calls).toEqual([
          ...(selected ? ["GET " + mount + "/v1/machines"] : []),
          "POST " + mount + "/v1/plan/admit",
          ...(selected ? ["GET " + mount + "/v1/machines/m_one"] : []),
          "POST " + mount + "/v1/threads",
        ]);
        expect(starts).toHaveLength(1);
        expect(starts[0]).toMatchObject({ prompt: "first turn", agent: "echo", clientRef: expect.stringMatching(/^cli_/) });
        expect(starts[0]?.machineId).toBe(selected ? "m_one" : undefined);
        if (scenario === "new" || scenario === "legacy" || scenario === "pending") {
          expect(code).toBe(0);
          expect(answer).toMatchObject({ thread_id: "th_one", session_id: "s_one", sent: true });
        } else {
          expect(mcp ? output.result.isError : code !== 0).toBe(true);
          expect(mcp ? output.result.structuredContent.error.code : output.code).toBe(scenario === "refused" ? "plan.denied" : "chat.start_unconfirmed");
          expect(answer).not.toHaveProperty("sent");
        }
      } finally {
        server.stop(true);
        removeDir(dir);
      }
    });
  }
}
