import { expect, test } from "bun:test";
import { resolve } from "node:path";
import { CloudClient } from "@cloud-ts/client";
import { Ops } from "../packages/client/src/ops.ts";
import { FEATURES } from "../server/control/src/features/index.ts";
import { plans } from "../server/control/src/features/plans.ts";
import type { Feature } from "../server/control/src/features/types.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

const bridge = resolve(import.meta.dir, "../apps/cmux-bridge/src/main.ts");

async function run(url: string, dir: string, mcp: boolean, wait: boolean, machine?: string) {
  const args = machine !== undefined ? ["--machine", machine] : ["--size", "sm"];
  const cli = ["cloud", "start-chat", ...args, "--prompt", "one", "--no-github-login", "--no-model-login", "--json"];
  if (wait) cli.push("--wait", "--timeout", "30");
  const params = { name: "cloud_start_chat", arguments: { machine, size: machine === undefined ? "sm" : undefined, prompt: "one", github_login: false, model_login: false, wait, timeout: 30 } };
  const call = JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/call", params });
  const proc = Bun.spawn([process.execPath, bridge, ...(mcp ? ["mcp"] : cli)], {
    env: {
      PATH: process.env.PATH,
      HOME: dir,
      CMUX_CLOUD_V2_STATE: dir,
      CMUX_CLOUD_V2_URL: url,
      CMUX_CLOUD_V2_TOKEN: "fixture",
      CMUX_CLOUD_V2_AGENT: "echo",
    },
    stdin: mcp ? new Blob([call + "\n"]) : "ignore",
    stdout: "pipe",
    stderr: "inherit",
  });
  type Answer = { code?: string; error?: { code: string }; thread_id?: string };
  const output = await new Response(proc.stdout).json() as Answer & { result: { structuredContent: Answer; isError?: boolean } };
  const code = await proc.exited;
  return { code, result: mcp ? output.result.structuredContent : output, isError: mcp ? output.result.isError === true : code !== 0 };
}

for (const mcp of [false, true]) for (const machine of ["", "  "]) {
  test(`${mcp ? "cloud_start_chat" : "cloud start-chat"} refuses machine ${JSON.stringify(machine)} before admission`, async () => {
    const dir = tempDir("blank-machine");
    const calls: string[] = [];
    const server = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      fetch(req) {
        calls.push(req.method + " " + new URL(req.url).pathname);
        return Response.json({});
      },
    });
    try {
      const answer = await run(server.url.origin, dir, mcp, false, machine);
      expect(calls).toEqual([]);
      expect(answer.isError).toBe(true);
      expect(answer.code).toBe(mcp ? 0 : 2);
      expect(mcp ? answer.result.error?.code : answer.result.code).toBe("usage");
    } finally {
      server.stop(true);
      removeDir(dir);
    }
  });
}

// Let the local control plane answer admission, then change the machines before the client gets that answer.
// A real thread can be accepted before placement fails. A missing machine must stop the start before that POST.
for (const mcp of [false, true]) for (const wait of [false, true]) for (const gone of [false, true]) {
  test(`${mcp ? "cloud_start_chat" : "cloud start-chat"} ${wait ? "with wait" : "without wait"} when the admitted machine is ${gone ? "deleted" : "renamed"}`, async () => {
    const dir = tempDir("start-machine");
    let original: string;
    let other: string;
    const admissions: unknown[] = [];
    const change: Feature = {
      ...plans,
      routes(ctx) {
        const routes = plans.routes!(ctx);
        const admit = routes["POST /v1/plan/admit"];
        if (typeof admit !== "function") throw new Error("missing admission route");
        routes["POST /v1/plan/admit"] = async (req, rc) => {
          const body = await req.clone().json();
          const response = await admit(req, rc);
          if (response.ok) {
            admissions.push(body);
            if (gone) await ctx.control.deleteMachine(original);
            else ctx.control.updateMachine(original, { name: "renamed" });
            // Even the old id can now be another machine's name.
            ctx.control.updateMachine(other, { name: gone && wait ? original : "studio" });
          }
          return response;
        };
        return routes;
      },
    };
    const app = await start({
      port: 0, dataDir: dir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, apiToken: "fixture",
      env: { CLOUD_TS_DRIVER: "local" },
      features: FEATURES.map((f) => f === plans ? change : f),
    });
    try {
      const client = new CloudClient({ baseUrl: app.url, token: "fixture" });
      original = (await client.createMachine("sm", "studio")).id;
      other = (await client.createMachine("sm", "other")).id;
      await Promise.all([app.control.waitLink(original), app.control.waitLink(other)]);
      const answer = await run(app.url, dir, mcp, wait, "studio");
      expect(admissions).toEqual([{ machineId: original }]);
      expect(app.control.listMachines().map((m) => m.id).sort()).toEqual(gone ? [other] : [original, other].sort());
      if (gone) {
        expect(answer.isError).toBe(true);
        expect(answer.code).toBe(mcp ? 0 : 5);
        expect(mcp ? answer.result.error?.code : answer.result.code).toBe("machine.not_found");
        expect(app.control.listThreads()).toHaveLength(0);
        return;
      }
      expect(answer.code).toBe(0);
      expect(answer.isError).toBe(false);
      expect(answer.result).toMatchObject({ machine_name: "renamed", new_machine: false, sent: true });
      if (wait) expect(answer.result).toMatchObject({ machine_id: original, state: "ended", reply: "echo: one" });
      const id = answer.result.thread_id!;
      const settled = await new Ops(client).chatState({ thread: id, wait_s: 30 });
      expect(settled).toMatchObject({ machine_id: original, state: "ended", reply: "echo: one" });
      expect(app.control.listThreads()).toHaveLength(1);
      expect(app.control.events(id).filter((e) => e.ev.t === "turn_end")).toHaveLength(1);
    } finally {
      app.stop();
      removeDir(dir);
    }
  }, 60_000);
}

// Check the HTTP request sequence, including a server refusing the POST after a successful exact-id read.
const cases = {
  unselected: "a start with no machine leaves placement to Cloud",
  unselectedTool: "cloud_start_chat with no machine leaves placement to Cloud",
  lost: "a late start refusal never retries on a namesake",
  mismatch: "a read that returns a different machine stops the start",
};
for (const [scenario, title] of Object.entries(cases)) {
  const selected = scenario === "lost" || scenario === "mismatch";
  test(title, async () => {
    const dir = tempDir("start-requests");
    const calls: string[] = [];
    const admissions: unknown[] = [];
    const starts: unknown[] = [];
    const server = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      async fetch(req) {
        const call = req.method + " " + new URL(req.url).pathname;
        calls.push(call);
        if (call === "GET /v1/machines") return Response.json({ machines: [{ id: "m_original", name: "studio" }] });
        if (call === "GET /v1/machines/m_original") {
          return Response.json({ machine: { id: scenario === "mismatch" ? "m_other" : "m_original", name: "renamed" } });
        }
        if (call === "POST /v1/plan/admit") {
          admissions.push(await req.json());
          return Response.json({});
        }
        if (call === "POST /v1/threads") {
          starts.push(await req.json());
          if (selected) return Response.json({ error: "machine gone" }, { status: 404 });
          return Response.json({ thread: { id: "th_1", sessionId: "s_1", agent: "echo", machineId: "m_new", marks: {} } });
        }
        return new Response(null, { status: 404 });
      },
    });
    try {
      const answer = await run(server.url.origin, dir, scenario === "unselectedTool", false, selected ? "studio" : undefined);
      if (scenario === "mismatch") {
        expect(answer.code).toBe(5);
        expect(starts).toHaveLength(0);
        expect(calls).toEqual(["GET /v1/machines", "POST /v1/plan/admit", "GET /v1/machines/m_original"]);
        return;
      }
      expect(starts).toHaveLength(1);
      if (selected) {
        expect(answer.code).toBe(5);
        expect(calls).toEqual(["GET /v1/machines", "POST /v1/plan/admit", "GET /v1/machines/m_original", "POST /v1/threads"]);
        expect(admissions).toEqual([{ machineId: "m_original" }]);
        expect(starts[0]).toMatchObject({ machineId: "m_original", prompt: "one" });
      } else {
        expect(answer.code).toBe(0);
        expect(answer.isError).toBe(false);
        expect(calls).toEqual(["POST /v1/plan/admit", "POST /v1/threads"]);
        expect(admissions).toEqual([{ size: "sm" }]);
        expect(starts[0]).not.toHaveProperty("machineId");
        expect(answer.result).toMatchObject({ machine_id: "m_new" });
      }
    } finally {
      server.stop(true);
      removeDir(dir);
    }
  });
}
