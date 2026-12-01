import { runInDurableObject } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { Device, hubEnv, signIn } from "./helpers";

const userStub = (userId: string) => hubEnv.USER_DO.get(hubEnv.USER_DO.idFromName(userId));

/** Copies `like`'s row `n` times under fresh ids: stale probe devices, never connected. */
async function seed(userId: string, like: string, n: number) {
  await runInDurableObject(userStub(userId), (_i, s) => {
    const cols = s.storage.sql.exec("PRAGMA table_info(devices)").toArray().map((c) => c.name as string).filter((c) => c !== "id");
    const list = cols.join(", ");
    for (let i = 0; i < n; i++) {
      s.storage.sql.exec(`INSERT INTO devices(id, ${list}) SELECT ?, ${list} FROM devices WHERE id = ?`, crypto.randomUUID(), like);
    }
  });
}

async function timed<T>(f: () => Promise<T>): Promise<[T, number]> {
  const t = performance.now();
  const v = await f();
  return [v, performance.now() - t];
}

async function run(stale: number, live: number) {
  const account = await signIn();
  const peers: Device[] = [];
  for (let i = 0; i < live; i++) {
    const d = await Device.create(account, `Mac ${i}`);
    await d.register();
    await d.connect();
    peers.push(d);
  }
  const probe = await Device.create(account, "Probe");
  await probe.register();
  if (stale) await seed(account.userId, probe.id, stale);
  // warm
  await probe.call("GET", "/v1/devices");
  const [list, getMs] = await timed(() => probe.call("GET", "/v1/devices"));
  const bytes = JSON.stringify(list.json).length;
  // Each live app refetches on devices.changed, as the Mac app does; time the open plus that storm.
  const storm = peers.map((p) => p.user!.next((f) => f.type === "devices.changed", 10_000).then(() => p.call("GET", "/v1/devices")));
  const [, openMs] = await timed(() => probe.connect());
  const [, stormMs] = await timed(() => Promise.all(storm));
  const [, openAfterMs] = await timed(async () => { await probe.connect(); });
  const row = { stale, live, devices: list.json.devices.length, getMs: Math.round(getMs), bytes, openMs: Math.round(openMs), stormMs: Math.round(stormMs), reopenMs: Math.round(openAfterMs) };
  console.log("BENCH " + JSON.stringify(row));
  return row;
}

describe("many devices (bench)", () => {
  it("measures socket open and the device list at 10 and 2300 devices", { timeout: 600_000 }, async () => {
    for (const [stale, live] of [[10, 0], [2300, 0], [10, 30], [2300, 30], [10, 100], [2300, 100]] as const) {
      const r = await run(stale, live);
      expect(r.devices).toBeGreaterThanOrEqual(stale);
    }
  });
});
