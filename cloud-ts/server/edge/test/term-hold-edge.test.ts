import { afterAll, beforeAll, expect, test } from "bun:test";
import type { FromControl, ToControl } from "@cloud-ts/protocol";
import { apiOf, until } from "../../../test/control-suite.ts";
import { removeDir, tempDir } from "../../../test/tmp.ts";
import { type EdgeStack, startEdge } from "../scripts/stack.ts";

// test/term-hold.test.ts has the rules, on a virtual clock. Here: the edge runtime with real sockets, closed in every way
// one can be, and a real shell. The wait is 5 s here instead of 30.

const root = tempDir("term-hold-edge");
let rt: EdgeStack;
const api = apiOf(() => rt.url);
beforeAll(async () => {
  rt = await startEdge({ dataDir: root, quiet: true, vars: { CLOUD_TS_POOL: "sm:1", CLOUD_TS_WARM: "echo:0", CLOUD_TS_IDLE_PAUSE_MS: "0", CLOUD_TS_TERM_HOLD_MS: "5000" } });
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
  return { ...live, pid, tabClosed: () => send({ op: "term.close", termId }) };
}
type Raw = { terminate(): void; close(code?: number, reason?: string): void };

test("the old connection ends first and the new one comes 2 s later: the same shell, however the old one was closed", async () => {
  await api.pooledReady();
  const machineId = (await api.startThread({ prompt: "Reply with exactly: ok" })).machineId!;
  const ways: [string, (ws: Raw) => void][] = [
    ["broken off", (ws) => ws.terminate()],
    ["closed without a code", (ws) => ws.close()],
    ["closed with 1000", (ws) => ws.close(1000, "bye")],
    ["closed with a code of its own", (ws) => ws.close(4001, "switching")],
  ];
  const seen: [string, boolean][] = [];
  const shells = await Promise.all(
    ways.map(async ([name, end], i) => {
      const a = await connect(machineId, `t-${i}`);
      const shell = await a.pid();
      end(a.ws as unknown as Raw);
      await Bun.sleep(2_000);
      const b = await connect(machineId, `t-${i}`);
      seen.push([name, (await b.pid()) === shell]);
      return { shell, b };
    }),
  );
  expect(seen.sort()).toEqual(ways.map(([name]) => [name, true] as [string, boolean]).sort());
  // The first connections ended long ago: the shells have new clients and stay.
  await Bun.sleep(11_000);
  expect(shells.map((s) => alive(s.shell))).toEqual(ways.map(() => true));
  // One whose client stays away ends when the wait is over, one whose tab is closed at once.
  const [away, , , closed] = shells;
  (away!.b.ws as unknown as Raw).close(1000);
  closed!.b.tabClosed();
  await until(() => !alive(closed!.shell), 2_000);
  expect(alive(away!.shell)).toBe(true);
  await until(() => !alive(away!.shell), 20_000);
}, 90_000);
