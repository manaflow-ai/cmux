import { expect, test } from "bun:test";
import { resolve } from "node:path";
import { removeDir, tempDir } from "./tmp.ts";

// The bundled bridge's CLI against a local stand-in. Between admission and the start a different machine
// takes the name. A second lookup would silently send the prompt to that machine.
async function start(machine?: string, gone = false) {
  const dir = tempDir("start-machine");
  const calls: string[] = [];
  const admissions: unknown[] = [];
  const starts: { machineId?: string; prompt?: string }[] = [];
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(req) {
      const call = req.method + " " + new URL(req.url).pathname;
      calls.push(call);
      if (call === "GET /v1/machines") {
        const machines = admissions.length
          ? [{ id: "m_other", name: "studio" }, ...(gone ? [] : [{ id: "m_original", name: "renamed" }])]
          : [{ id: "m_original", name: "studio" }];
        return Response.json({ machines });
      }
      if (call === "POST /v1/plan/admit") {
        admissions.push(await req.json());
        return Response.json({});
      }
      if (call === "POST /v1/threads") {
        const body = (await req.json()) as (typeof starts)[number];
        starts.push(body);
        if (gone && body.machineId === "m_original") return Response.json({ error: "machine gone" }, { status: 404 });
        return Response.json({ thread: { id: "th_1", sessionId: "s_1", agent: "echo", machineId: body.machineId ?? "m_new", marks: {} } });
      }
      return new Response(null, { status: 404 });
    },
  });
  try {
    const args = machine ? ["--machine", machine] : ["--size", "sm"];
    const bridge = resolve(import.meta.dir, "../apps/cmux-bridge/src/main.ts");
    const proc = Bun.spawn([process.execPath, bridge, "cloud", "start-chat", ...args, "--prompt", "one", "--no-github-login", "--no-model-login", "--json"], {
      env: {
        PATH: process.env.PATH,
        HOME: dir,
        CMUX_CLOUD_V2_STATE: dir,
        CMUX_CLOUD_V2_URL: server.url.origin,
        CMUX_CLOUD_V2_TOKEN: "fixture",
        CMUX_CLOUD_V2_AGENT: "echo",
      },
      stdout: "pipe",
      stderr: "inherit",
    });
    const output = await new Response(proc.stdout).json();
    return { code: await proc.exited, output, calls, admissions, starts };
  } finally {
    server.stop(true);
    removeDir(dir);
  }
}

test("cloud start-chat keeps the admitted machine when another machine takes its name", async () => {
  const run = await start("studio");
  expect(run.admissions).toEqual([{ machineId: "m_original" }]);
  expect(run.starts.map((s) => [s.machineId, s.prompt])).toEqual([["m_original", "one"]]);
  expect(run.calls).toEqual(["GET /v1/machines", "POST /v1/plan/admit", "POST /v1/threads"]);
  expect(run.code).toBe(0);
  expect(run.output).toMatchObject({ machine_id: "m_original", machine_name: "studio", new_machine: false });
});

test("cloud start-chat surfaces a lost machine without switching to its namesake or starting a new one", async () => {
  const run = await start("studio", true);
  expect(run.code).not.toBe(0);
  expect(run.starts.map((s) => s.machineId)).toEqual(["m_original"]);
  expect(run.calls).toEqual(["GET /v1/machines", "POST /v1/plan/admit", "POST /v1/threads"]);
});

test("cloud start-chat with no machine leaves placement to Cloud", async () => {
  const run = await start();
  expect(run.code).toBe(0);
  expect(run.calls).toEqual(["POST /v1/plan/admit", "POST /v1/threads"]);
  expect(run.admissions).toEqual([{ size: "sm" }]);
  expect(run.starts[0]).not.toHaveProperty("machineId");
  expect(run.output).toMatchObject({ machine_id: "m_new" });
});
