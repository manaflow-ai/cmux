// What every MachineDriver must do, as one suite: a driver's only job is that after its
// call a machine agent dials in (or stops, or comes back), and that every call is safe to
// repeat. The suite drives a real control plane, so it also covers the agent's side of the
// contract. drivers.test.ts runs it against the local driver, the provider driver over a fake
// of the provider's API, and real VMs when asked to.

import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import type { ThreadInfo } from "@cloud-ts/protocol";
import { start } from "../main.ts";
import type { MachineBoot, MachineDriver } from "./types.ts";

export type Subject = {
  name: string;
  make(): Promise<{
    driver: MachineDriver;
    /** Fixed port and public WebSocket URL, when machines cannot reach 127.0.0.1. */
    port?: number;
    publicWs?: string;
    cleanup?(): void | Promise<void>;
  }>;
  /** Per-step time limit. Local machines link in milliseconds; a VM create takes seconds. */
  stepMs?: number;
  /** How long to leave a machine paused before resuming it. */
  pauseMs?: number;
};

export function driverConformance(s: Subject) {
  const stepMs = s.stepMs ?? 20_000;
  describe(`driver conformance: ${s.name}`, () => {
    let app: Awaited<ReturnType<typeof start>>;
    let driver: MachineDriver;
    let made: Awaited<ReturnType<Subject["make"]>>;
    let mid = "";
    let pid = "";
    const others: string[] = [];

    beforeAll(async () => {
      made = await s.make();
      driver = made.driver;
      app = await start({
        port: made.port ?? 0,
        dataDir: `/tmp/cloud-ts-conformance-${process.pid}-${Math.random().toString(16).slice(2, 8)}`,
        pool: {},
        warmAgents: "",
        idlePauseMs: 0,
        development: false,
        features: [],
        driver: () => driver,
        // Only this subject's own public URL: one set for the real-VM subject must not reach the others.
        env: { ...process.env, CLOUD_TS_PUBLIC_WS: made.publicWs },
      });
    }, stepMs);

    afterAll(async () => {
      // Whatever a failed step left behind.
      for (const m of app?.control.machines.values() ?? []) await driver.destroy(m.providerId).catch(() => {});
      for (const id of others) await driver.destroy(id).catch(() => {});
      app?.stop();
      await made?.cleanup?.();
    }, stepMs * 3);

    async function until<T>(f: () => T | undefined | false | null, what: string, ms = stepMs): Promise<T> {
      const end = Date.now() + ms;
      for (;;) {
        const v = f();
        if (v) return v;
        if (Date.now() > end) throw new Error(`timeout waiting for ${what}`);
        await Bun.sleep(5);
      }
    }
    const linked = (id: string) => until(() => app.control.isLinked(id), `machine ${id} to link`);
    const boot = (id: string): MachineBoot => ({
      machineId: id,
      token: app.control.machineToken(id)!,
      controlUrl: made.publicWs ?? `ws://127.0.0.1:${app.server.port}/v1/machine`,
      warm: "",
      env: {},
    });
    async function answers(body: Record<string, unknown>, word: string): Promise<ThreadInfo> {
      const r = (await fetch(`${app.url}/v1/threads`, { method: "POST", body: JSON.stringify({ agent: "echo", prompt: `Reply with exactly: ${word}`, ...body }) }).then((x) =>
        x.json(),
      )) as { thread: ThreadInfo };
      const t = await until(() => {
        const t = app.control.getThread(r.thread.id)!;
        if (t.status === "error") throw new Error(`thread error: ${JSON.stringify(app.store.events(t.id).slice(-2))}`);
        return t.marks.turn_end !== undefined && t;
      }, "the thread to answer");
      const text = app.store
        .events(t.id)
        .filter((e) => e.ev.t === "text")
        .map((e) => (e.ev as { text: string }).text)
        .join("");
      expect(text).toBe(word);
      return t;
    }

    test(
      "create: the machine's agent dials in and runs commands",
      async () => {
        const m = await app.control.createMachine({ size: "sm" });
        mid = m.id;
        await linked(mid);
        pid = app.control.providerId(mid)!;
        expect(pid).toBeTruthy();
        const r = await app.control.exec(mid, ["sh", "-c", "echo linked"]);
        expect(r.stdout.trim()).toBe("linked");
        await answers({ machineId: mid }, "one");
      },
      stepMs * 2,
    );

    test(
      "pause and resume: memory kept, the link comes back, both safe to repeat",
      async () => {
        expect(driver.capabilities.pause).toBe(true);
        // Something only memory holds: a background process started over the link.
        await app.control.exec(mid, ["sh", "-c", "nohup sleep 600 >/dev/null 2>&1 & echo $! > keep.pid"]);
        await app.control.pauseMachine(mid);
        await driver.pause(pid); // again: no error, still paused
        await Bun.sleep(s.pauseMs ?? 800);
        const t = await answers({ machineId: mid }, "two"); // resumes on demand
        expect(t.marks.path).toBe("resume");
        await driver.resume(pid, boot(mid)); // again: no error, still linked
        await linked(mid);
        const alive = await app.control.exec(mid, ["sh", "-c", 'kill -0 "$(cat keep.pid)" && echo alive; kill "$(cat keep.pid)"']);
        expect(alive.stdout.trim()).toBe("alive");
        await answers({ machineId: mid }, "three");
      },
      stepMs * 3,
    );

    test(
      "exec: provider-side, with exit code and output",
      async () => {
        if (!driver.capabilities.exec) return expect(driver.exec).toBeUndefined();
        const r = await driver.exec!(pid, ["sh", "-c", "echo out; echo err >&2; exit 3"]);
        expect(r).toEqual({ code: 3, stdout: "out\n", stderr: "err\n" });
        const quoted = await driver.exec!(pid, ["printf", "%s", "it's a 'test'"]);
        expect(quoted.stdout).toBe("it's a 'test'");
      },
      stepMs,
    );

    test(
      "resize: grows the machine, safe to repeat, the link survives",
      async () => {
        if (!driver.capabilities.resize) return expect(driver.resize).toBeUndefined();
        await driver.resize!(pid, "md");
        await driver.resize!(pid, "md");
        await linked(mid);
        await answers({ machineId: mid }, "four");
      },
      stepMs * 2,
    );

    test(
      "snapshot: a machine created from it is its own machine, and the source keeps its link",
      async () => {
        expect(driver.capabilities.snapshot).toBe(true);
        await app.control.exec(mid, ["sh", "-c", "echo from-source > marker.txt"]);
        const { snapshotId } = await app.control.snapshotMachine(mid);
        expect(snapshotId).toBeTruthy();
        const clone = await app.control.createMachine({ size: "sm", snapshot: snapshotId });
        await linked(clone.id);
        const clonePid = app.control.providerId(clone.id)!;
        others.push(clonePid);
        expect(clonePid).not.toBe(pid);
        // The clone carries the source's disk, and answers as itself.
        const marker = await app.control.exec(clone.id, ["cat", "marker.txt"]);
        expect(marker.stdout.trim()).toBe("from-source");
        await answers({ machineId: clone.id }, "clone");
        // The source was not displaced by a clone waking with its identity.
        await Bun.sleep(300);
        expect(app.control.isLinked(mid)).toBe(true);
        await answers({ machineId: mid }, "source");
        await app.control.deleteMachine(clone.id);
        if (driver.deleteSnapshot) {
          await driver.deleteSnapshot(snapshotId);
          await driver.deleteSnapshot(snapshotId); // again: no error
        }
      },
      stepMs * 4,
    );

    test(
      "destroy: the machine is gone, and every call on its id stays safe",
      async () => {
        await app.control.pauseMachine(mid); // a paused machine can be destroyed
        await app.control.deleteMachine(mid);
        await driver.destroy(pid); // again: no error
        await driver.pause(pid); // nothing to pause: no error
        expect(app.control.isLinked(mid)).toBe(false);
      },
      stepMs * 2,
    );
  });
}
