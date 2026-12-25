import { afterAll, beforeAll, expect, test } from "bun:test";
import type { FromControl, ToControl } from "@cloud-ts/protocol";
import { apiOf, until } from "../../../test/control-suite.ts";
import { removeDir, tempDir } from "../../../test/tmp.ts";
import { type EdgeStack, startEdge } from "../scripts/stack.ts";

// test/term-hold.test.ts has the rules, on a virtual clock. Here: how the edge runtime names a connection that broke
// off, against one its client closed, with real sockets and a real shell. The wait is 3 s here instead of 30.

const root = tempDir("term-hold-edge");
let rt: EdgeStack;
const api = apiOf(() => rt.url);
beforeAll(async () => {
  rt = await startEdge({ dataDir: root, quiet: true, vars: { CLOUD_TS_POOL: "sm:1", CLOUD_TS_WARM: "echo:0", CLOUD_TS_IDLE_PAUSE_MS: "0", CLOUD_TS_TERM_HOLD_MS: "3000" } });
}, 120_000);
afterAll(async () => {
  await rt?.stop();
  removeDir(root);
});

const alive = (pid: number) => {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
};

async function connect(machineId: string, termId: string) {
  const live = await api.live();
  const send = (m: ToControl) => live.send(m);
  send({ op: "term.open", machineId, termId, cols: 80, rows: 24 });
  const text = () => live.got.map((m: FromControl) => (m.op === "term.data" && m.termId === termId ? Buffer.from(m.data, "base64").toString() : "")).join("");
  let n = 0;
  const pid = async () => {
    const mark = `p${++n}`;
    send({ op: "term.input", termId, data: btoa(`echo ${mark}-$$-end\n`) });
    return Number(await until(() => text().match(new RegExp(`${mark}-(\\d+)-end`))?.[1]));
  };
  return { ...live, pid, broken: () => (live.ws as unknown as { terminate(): void }).terminate() };
}

test("a connection that broke off finds its shell again; one that stays away does not; a closed one ends it at once", async () => {
  await api.pooledReady();
  const machineId = (await api.startThread({ prompt: "Reply with exactly: ok" })).machineId!;

  const a = await connect(machineId, "t-broken");
  const shell = await a.pid();
  a.broken();
  await Bun.sleep(1_000);
  expect(alive(shell)).toBe(true);
  const b = await connect(machineId, "t-broken");
  expect(await b.pid()).toBe(shell);
  // The first connection's end was heard long ago: the shell has a new client and stays.
  await Bun.sleep(9_000);
  expect(alive(shell)).toBe(true);
  b.broken();
  await until(() => !alive(shell), 20_000);

  const c = await connect(machineId, "t-closed");
  const other = await c.pid();
  c.close();
  await until(() => !alive(other), 2_000);
}, 90_000);
