import { expect, test } from "bun:test";
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { start } from "../server/control/src/main.ts";
import type { MachineBoot, MachineDriver } from "../server/control/src/drivers/types.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A host names the agent it installs by the SHA-256 of its file (`agentBuild`), and an agent names itself the same way.
// Were the two ever of different forms, every wake would wait for an agent that never comes. So: the real agent, and an
// install that never ends. A machine that has the current agent answers at once all the same.

const MAIN = resolve(import.meta.dir, "../apps/machine/src/main.ts");
const NOW = createHash("sha256").update(readFileSync(MAIN)).digest("hex");

async function until<T>(f: () => T | undefined | false | null, ms = 20_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(5);
  }
}

for (const [what, spares] of [["a new machine", 0], ["a spare of the pool", 1]] as const)
  test(`${what} with the current agent answers its first message, and the one that wakes it, without waiting for the install`, async () => {
    const dir = tempDir("names-itself");
    const procs = new Map<string, ReturnType<typeof Bun.spawn>>();
    const write = (id: string, boot: MachineBoot) => {
      mkdirSync(join(dir, id), { recursive: true });
      writeFileSync(join(dir, id, "boot.next"), JSON.stringify(boot));
      renameSync(join(dir, id, "boot.next"), join(dir, id, "boot.json"));
    };
    let installs = 0;
    const driver = (): MachineDriver => ({
      name: "real-agent",
      capabilities: { pause: true, snapshot: false, resize: false, exec: false, pausesIdle: true },
      create: async ({ boot }) => {
        const id = `p-${procs.size + 1}`;
        write(id, boot);
        procs.set(
          id,
          Bun.spawn(["bun", MAIN], {
            env: { ...process.env, BUN_OPTIONS: "", CLOUD_TS_LOCAL: "1", CLOUD_TS_BOOT_FILE: join(dir, id, "boot.json"), CLOUD_TS_HOME: join(dir, id, "home"), CLOUD_TS_PAUSING_MARK: join(dir, id, "pausing"), CLOUD_TS_WARM: "" },
            stdout: "ignore",
            stderr: "ignore",
          }),
        );
        return { providerId: id };
      },
      pause: async (id) => {
        procs.get(id)!.kill("SIGUSR1");
        await Bun.sleep(200);
        procs.get(id)!.kill("SIGSTOP");
        await Bun.sleep(700);
      },
      resume: (id, boot, _owner, o) => {
        installs++;
        procs.get(id)!.kill("SIGCONT");
        o?.started?.(1);
        write(id, boot);
        return new Promise<void>(() => {});
      },
      state: async () => ({ state: "running" }),
      snapshot: async () => ({ snapshotId: "" }),
      destroy: async (id) => void procs.get(id)?.kill("SIGKILL"),
    });
    const app = await start({ port: 0, dataDir: join(dir, "data"), pool: { sm: spares }, warmAgents: "", idlePauseMs: 0, development: false, features: [], driver, agentBuild: NOW });
    try {
      const c = app.control;
      if (spares) await until(() => c.listMachines().some((m) => m.state === "ready"));
      const spare = c.listMachines()[0]?.id;
      const asked = performance.now();
      const t = c.createThread({ agent: "echo", prompt: "one" });
      const ends = () => c.events(t.id).filter((e) => e.ev.t === "turn_end").length;
      await until(() => ends() === 1);
      const machineId = c.getThread(t.id)!.machineId!;
      if (spares) expect(machineId).toBe(spare!);
      const first = performance.now() - asked;
      expect(installs).toBe(0); // nothing is put on a machine that is being made, or one that runs
      await c.pauseMachine(machineId);
      const woke = performance.now();
      await c.prompt(t.id, "two");
      await until(() => ends() === 2);
      const wake = performance.now() - woke;
      expect(installs).toBe(1);
      console.log(`${what}: first answer after ${Math.round(first)} ms, after a wake ${Math.round(wake)} ms`);
      expect(wake).toBeLessThan(4_000);
    } finally {
      for (const p of procs.values()) p.kill("SIGKILL");
      app.stop();
      removeDir(dir);
    }
  }, 60_000);
