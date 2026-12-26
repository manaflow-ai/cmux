import { afterAll, expect, test } from "bun:test";
import { mkdirSync, writeFileSync } from "node:fs";
import { createServer, type Socket } from "node:net";
import { join, resolve } from "node:path";
import { removeDir, tempDir } from "./tmp.ts";

// A pause is announced while the real machine agent is still opening its link. Whatever answers a connection of a frozen
// machine wakes it, so an attempt under way ends as an open link does, and none follows until the machine runs again.

const MAIN = resolve(import.meta.dir, "../apps/machine/src/main.ts");
/** The platform freezes a machine at the earliest this long after the announcement. */
const FREEZE_MS = 350;
const stops: (() => void)[] = [];
afterAll(() => {
  for (const s of stops.splice(0).reverse()) s();
});
const until = async (what: string, ok: () => boolean, ms: number) => {
  const end = performance.now() + ms;
  while (!ok()) {
    if (performance.now() > end) throw new Error(`timeout: ${what}`);
    await Bun.sleep(5);
  }
};

/** A far end that takes every connection and never says a word, and an agent that dials it. */
async function world(lateMs: number) {
  const calls: { at: number; open: boolean }[] = [];
  const held: Socket[] = [];
  const line = createServer((c) => {
    const call = { at: performance.now(), open: true };
    calls.push(call);
    held.push(c);
    c.on("data", () => {}).on("error", () => {}).on("close", () => (call.open = false));
  });
  await new Promise<void>((r) => line.listen(0, "127.0.0.1", r));
  stops.push(() => {
    for (const s of held) s.destroy();
    line.close();
  });
  const dir = tempDir("link-parked");
  stops.push(() => removeDir(dir));
  mkdirSync(join(dir, "boot"));
  const bootFile = join(dir, "boot", "boot.json");
  const boot = (token: string) =>
    writeFileSync(bootFile, JSON.stringify({ machineId: "m_lp", token, controlUrl: `ws://127.0.0.1:${(line.address() as { port: number }).port}/v1/machine`, t0: 1 }));
  boot("one");
  const proc = Bun.spawn(["bun", MAIN], {
    env: { ...process.env, BUN_OPTIONS: "", CLOUD_TS_LOCAL: "1", CLOUD_TS_BOOT_FILE: bootFile, CLOUD_TS_HOME: join(dir, "home"), CLOUD_TS_PAUSING_MARK: join(dir, "pausing"), CLOUD_TS_WARM: "", CLOUD_TS_DIAL_LATE_MS: String(lateMs) },
    stdout: "ignore",
    stderr: "ignore",
  });
  stops.push(() => proc.kill("SIGKILL"));
  await until("the first attempt", () => calls.length > 0, 15_000);
  return { calls, boot, proc, open: () => calls.filter((c) => c.open).length, announce: () => writeFileSync(join(dir, "pausing"), "1") };
}

test.concurrent("a pause announced while the link is still being opened: every attempt ends before the freeze, and none follows", async () => {
  const w = await world(300);
  // An attempt of this round, then a new identity: the earlier round's are still under way beside the new one's.
  w.boot("two");
  await until("attempts of two rounds", () => w.open() >= 3, 10_000);
  const announced = performance.now();
  w.announce();
  await until("every attempt to end", () => w.open() === 0, FREEZE_MS);
  const n = w.calls.length;
  await Bun.sleep(2_500); // several times the gap to a next attempt
  expect({ open: w.open(), later: w.calls.slice(n).length, sinceAnnounced: w.calls.filter((c) => c.at > announced + FREEZE_MS).length }).toEqual({ open: 0, later: 0, sinceAnnounced: 0 });
}, 30_000);

test.concurrent("awake again: one new attempt, at once", async () => {
  const w = await world(5_000);
  w.announce();
  await until("the attempt to end", () => w.open() === 0, FREEZE_MS);
  const n = w.calls.length;
  // A stopped process is what a frozen machine's is: it runs nothing, and its clock has moved on.
  w.proc.kill("SIGSTOP");
  await Bun.sleep(1_000);
  expect(w.calls.length).toBe(n);
  const woke = performance.now();
  w.proc.kill("SIGCONT");
  await until("a new attempt", () => w.calls.length > n, 5_000);
  expect(w.calls[n]!.at - woke).toBeLessThan(1_000);
  await Bun.sleep(1_500);
  expect(w.calls.length - n).toBe(1);
}, 30_000);
