import { expect, test } from "bun:test";
import type { MachineDriver } from "../server/control/src/drivers/types.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A relay between a plane and its machines (a tunnel to real VMs) can drop a link without a
// close on either end. The plane pings its links and drops one that stays silent; the agent
// answers pings, so a live link stays.
test("a machine link that stops answering pings is dropped and closed; a live one stays", async () => {
  const dataDir = tempDir("test-link-ping");
  const app = await start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, env: { ...process.env, CLOUD_TS_LINK_PING_MS: "100" } });
  try {
    const c = app.control;
    const links = (c as unknown as { links: Map<string, unknown> }).links;
    const t = c.createThread({ agent: "echo", prompt: "Reply with exactly: ok" });
    for (let i = 0; i < 300 && c.getThread(t.id)!.marks.turn_end === undefined; i++) await Bun.sleep(50);
    const machineId = c.getThread(t.id)!.machineId!;
    // The real agent answers: still linked after many periods.
    await Bun.sleep(6000);
    expect(links.has(machineId)).toBe(true);
    // A socket of the same machine that says hello and then nothing (a link the relay lost).
    let closed = false;
    const pings: unknown[] = [];
    const dead = c.onMachineOpen(machineId, (m) => pings.push(m), undefined, () => void (closed = true));
    c.onMachineMessage(machineId, dead, { op: "hello", machineId, version: 1, warm: {} });
    expect(links.get(machineId)).toBe(dead);
    for (let i = 0; i < 200 && !closed; i++) await Bun.sleep(50);
    expect(closed).toBe(true);
    expect(links.get(machineId)).not.toBe(dead);
    expect(pings.some((m) => (m as { op: string }).op === "ping")).toBe(true);
  } finally {
    app.stop();
    removeDir(dataDir);
  }
}, 30_000);

test("a pool spare whose create fails does not hold its place: the pool tries again", async () => {
  const dataDir = tempDir("test-create-fail");
  let creates = 0;
  const driver: MachineDriver = {
    name: "failing",
    capabilities: { pause: false, snapshot: false, resize: false, exec: false },
    async create() {
      creates++;
      throw new Error("provider fault");
    },
    async pause() {},
    async resume() {},
    async snapshot() {
      return { snapshotId: "" };
    },
    async destroy() {},
  };
  const lines: string[] = [];
  const app = await start({ port: 0, dataDir, pool: { sm: 1 }, warmAgents: "", idlePauseMs: 0, development: false, driver: () => driver, log: (l) => lines.push(l) });
  try {
    for (let i = 0; i < 100 && creates === 0; i++) await Bun.sleep(20);
    await Bun.sleep(50);
    expect(app.control.listMachines().filter((m) => m.state === "creating")).toEqual([]);
    expect(lines.some((l) => l.includes("create failed: provider fault"))).toBe(true);
  } finally {
    app.stop();
    removeDir(dataDir);
  }
});
