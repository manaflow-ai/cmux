import { afterAll, beforeAll, expect, test } from "bun:test";
import type { FromControl, ToControl } from "@cloud-ts/protocol";
import { apiOf, until } from "../../../test/control-suite.ts";
import { removeDir, tempDir } from "../../../test/tmp.ts";
import { type EdgeStack, startEdge } from "../scripts/stack.ts";

// test/term-hold.test.ts has the rules, on a virtual clock. Here: the edge runtime, which drops its memory while a
// terminal's client is back on a machine that sleeps, and must still know the terminal when the person types.

const root = tempDir("term-asleep-edge");
let rt: EdgeStack;
const api = apiOf(() => rt.url);
beforeAll(async () => {
  rt = await startEdge({ dataDir: root, quiet: true, vars: { CLOUD_TS_POOL: "sm:1", CLOUD_TS_WARM: "echo:0", CLOUD_TS_IDLE_PAUSE_MS: "2000", CLOUD_TS_TERM_HOLD_MS: "1000" } });
}, 120_000);
afterAll(async () => {
  await rt?.stop();
  removeDir(root);
});

type Status = { instance: string };
const status = () => api.call<Status>("GET", "/v1/edge/status");

test("back on a sleeping machine whose shell is gone: it sleeps on, over a loss of memory, and the first keys reach a new shell", async () => {
  await api.pooledReady();
  const machineId = (await api.startThread({ prompt: "Reply with exactly: ok" })).machineId!;
  const state = async () => (await api.machines()).find((m) => m.id === machineId)!.state;
  const connect = async (open: Partial<ToControl>) => {
    const live = await api.live();
    live.send({ op: "term.open", machineId, termId: "t1", cols: 80, rows: 24, ...open } as ToControl);
    return { ...live, text: () => live.got.map((m: FromControl) => (m.op === "term.data" ? Buffer.from(m.data, "base64").toString() : "")).join("") };
  };
  const a = await connect({});
  await until(() => a.text().length > 0);
  await until(async () => (await state()) === "paused", 30_000);
  (a.ws as unknown as { terminate(): void }).terminate();
  await Bun.sleep(7_000); // longer than the shell waits for it
  const asked = rt.calls.length;
  const b = await connect({ wake: false } as Partial<ToControl>);
  await until(async () => (await state()) === "paused");
  const before = (await status()).instance;
  await Bun.sleep(16_000); // nothing asks it anything: it leaves memory
  const after = (await status()).instance;
  expect([before !== after, await state(), rt.calls.slice(asked).map((c) => c.method)]).toEqual([true, "paused", []]);
  b.send({ op: "term.input", termId: "t1", data: btoa("echo here-$((40+2))\n") });
  await until(() => b.text().includes("here-42"), 30_000);
  expect(await state()).not.toBe("paused");
  b.close();
}, 120_000);
