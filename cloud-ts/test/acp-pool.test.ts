import { afterAll, beforeAll, expect, test } from "bun:test";
import { resolve } from "node:path";
import type { ThreadInfo } from "@cloud-ts/protocol";
import { start } from "../server/control/src/main.ts";

// The machine's warm ACP pool, against a fake ACP agent whose initialize takes 300 ms.
let app: Awaited<ReturnType<typeof start>>;
beforeAll(async () => {
  process.env.CLOUD_TS_CLAUDE_ACP = `bun ${resolve(import.meta.dir, "fake-acp.ts")}`;
  process.env.FAKE_ACP_INIT_MS = "300";
  app = await start({ port: 0, dataDir: `/tmp/cloud-ts-acp-test-${process.pid}`, pool: { sm: 1 }, warmAgents: "claude:1", idlePauseMs: 0, development: false });
});
afterAll(() => app.stop());

const links = () => (app.control as unknown as { links: Map<string, { warm: Record<string, number> }> }).links;

async function until<T>(f: () => T | undefined | false, ms = 15_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(5);
  }
}

test("a warm refill reaches the control plane without any session start (regression)", async () => {
  const m = await until(() => app.control.listMachines().find((x) => x.pooled && x.state === "ready"));
  await until(() => (links().get(m.id)?.warm.claude ?? 0) > 0);
});

test("a thread on a warm machine skips the harness start and streams ACP updates", async () => {
  const m = await until(() => app.control.listMachines().find((x) => x.pooled && (links().get(x.id)?.warm.claude ?? 0) > 0));
  const r = (await fetch(`${app.url}/v1/threads`, { method: "POST", body: JSON.stringify({ agent: "claude", prompt: "hi there" }) }).then((x) => x.json())) as {
    thread: ThreadInfo;
  };
  const t = await until(() => {
    const x = app.control.getThread(r.thread.id)!;
    return x.marks.turn_end !== undefined && x;
  });
  expect(t.machineId).toBe(m.id);
  // A warm hit is far below the fake's 300 ms initialize.
  expect(t.marks.session_ready! - t.marks.session_sent!).toBeLessThan(150);
  const evs = app.store.events(t.id).map((e) => e.ev);
  expect(evs.filter((e) => e.t === "text").map((e) => (e as { text: string }).text).join("")).toBe("hi there");
  expect(evs.some((e) => e.t === "tool" && e.status === "done")).toBe(true);
  // ...and the machine refills its warm session.
  await until(() => (links().get(m.id)?.warm.claude ?? 0) > 0);
});
