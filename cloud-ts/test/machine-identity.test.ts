import { expect, test } from "bun:test";
import { controlBlobs } from "../apps/machine/src/ext/move.ts";
import { controlIdentity, setControlIdentity } from "../apps/machine/src/identity.ts";

// A machine made from an image learns who it is from a boot file: CLOUD_TS_CONTROL and the
// machine id and token are never in its environment. Folder starts and moves fetch chunks
// with that identity; reading the environment instead failed every folder start on a real VM
// with "Invalid URL".
test("the chunk store is reached with the boot file's identity when the environment has none", async () => {
  const saved = { c: process.env.CLOUD_TS_CONTROL, m: process.env.CLOUD_TS_MACHINE_ID, t: process.env.CLOUD_TS_MACHINE_TOKEN };
  delete process.env.CLOUD_TS_CONTROL;
  delete process.env.CLOUD_TS_MACHINE_ID;
  delete process.env.CLOUD_TS_MACHINE_TOKEN;
  const seen: string[] = [];
  const server = Bun.serve({ port: 0, hostname: "127.0.0.1", fetch: (req) => (seen.push(req.url), Response.json({ missing: ["x"] })) });
  try {
    setControlIdentity(null);
    expect(() => controlIdentity()).toThrow(/does not know its control plane/);
    setControlIdentity({ machineId: "m_boot", token: "tok_boot", controlUrl: `ws://127.0.0.1:${server.port}/v1/machine` });
    expect(await controlBlobs().missing(["x"])).toEqual(["x"]);
    const u = new URL(seen[0]!);
    expect([u.pathname, u.searchParams.get("machine"), u.searchParams.get("token")]).toEqual(["/v1/move/machine/missing", "m_boot", "tok_boot"]);
  } finally {
    setControlIdentity(null);
    server.stop(true);
    for (const [k, v] of [["CLOUD_TS_CONTROL", saved.c], ["CLOUD_TS_MACHINE_ID", saved.m], ["CLOUD_TS_MACHINE_TOKEN", saved.t]] as const) if (v !== undefined) process.env[k] = v;
  }
});
