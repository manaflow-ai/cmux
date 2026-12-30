import { expect, test } from "bun:test";
import { cloudSnapshotsFromReply } from "./cloudOptions/cloudOptionsModel";
import { cloudV2CatalogCall, cloudV2CatalogOf, type CloudV2Catalog, type CloudV2CatalogPort } from "./cloudV2Catalog";

const lists: CloudV2Catalog = {
  snapshots: [
    { id: "snap_old", name: "old", created_at: "2026-11-01T00:00:00.000Z" },
    { id: "snap_new", name: "new", created_at: "2026-12-01T00:00:00.000Z" },
  ],
};
const meta = (catalog: unknown) => ({ "cmux.cloud": { catalog } });

/// A page whose bridge tells `told` to a hidden chat.
function page(told: unknown[], over: Partial<CloudV2CatalogPort> = {}) {
  const hosted: string[] = [];
  let reads = 0;
  const port: CloudV2CatalogPort = {
    on: () => true,
    told: async (heard) => {
      reads += 1;
      for (const said of told) if (heard(said)) return;
    },
    ...over,
  };
  const host = async (method: string) => {
    hosted.push(method);
    return method === "cloud.snapshot.list" ? { snapshots: [{ id: "v1" }] } : [{ id: "env_app" }];
  };
  return { port, hosted, reads: () => reads, host };
}

test("off, every call is the app's own", async () => {
  const p = page([meta(lists)], { on: () => false });
  const call = cloudV2CatalogCall(p.port, p.host);
  expect(await call("cloud.snapshot.list", {})).toEqual({ snapshots: [{ id: "v1" }] });
  expect(p.hosted).toEqual(["cloud.snapshot.list"]);
  expect(p.reads()).toBe(0);
});

test("the snapshots are told once and serve the menu, newest first", async () => {
  // The bridge says other things of the hidden chat first (the repository picker): skipped.
  const p = page([{ "cmux.cloud": { githubPicker: { accounts: [], repos: [] } } }, undefined, meta(lists)]);
  const call = cloudV2CatalogCall(p.port, p.host, () => 1000);
  const snapshots = cloudSnapshotsFromReply(await call("cloud.snapshot.list", {}));
  expect(snapshots.map((row) => row.id)).toEqual(["snap_new", "snap_old"]);
  await call("cloud.snapshot.list", { team: "t_1" });
  expect(p.reads()).toBe(1);
  expect(p.hosted).toEqual([]);
});

test("environments stay the app's own store, on or off", async () => {
  const p = page([meta(lists)]);
  const call = cloudV2CatalogCall(p.port, p.host);
  for (const method of [
    "cloud.environment.list",
    "cloud.environment.get",
    "cloud.environment.update",
    "cloud.environment.create",
    "cloud.environment.derive",
  ])
    expect(await call(method, {})).toEqual([{ id: "env_app" }]);
  expect(p.hosted).toHaveLength(5);
  expect(p.reads()).toBe(0);
});

test("a silent bridge offers no snapshot of the current Cloud; a stale or failed read is read again", async () => {
  const silent = page([undefined]);
  expect(await cloudV2CatalogCall(silent.port, silent.host)("cloud.snapshot.list", {})).toEqual({ snapshots: [] });
  expect(silent.hosted).toEqual([]);

  let at = 0;
  const p = page([meta(lists)]);
  const call = cloudV2CatalogCall(p.port, p.host, () => at);
  await call("cloud.snapshot.list", {});
  at = 10_000;
  await call("cloud.snapshot.list", {});
  expect(p.reads()).toBe(1);
  at = 40_000;
  await call("cloud.snapshot.list", {});
  expect(p.reads()).toBe(2);

  const failed = page([meta({ snapshots: [], error: "unauthorized" })]);
  const again = cloudV2CatalogCall(failed.port, failed.host, () => 0);
  expect(await again("cloud.snapshot.list", {})).toEqual({ snapshots: [] });
  await again("cloud.snapshot.list", {});
  expect(failed.reads()).toBe(2);
});

test("the catalog is read from the answer's _meta, and from nothing else", () => {
  expect(cloudV2CatalogOf({ _meta: meta(lists) })).toEqual(lists);
  expect(cloudV2CatalogOf({ _meta: meta("x") })).toBeUndefined();
  expect(cloudV2CatalogOf({ _meta: meta({ environments: [] }) })).toBeUndefined();
  expect(cloudV2CatalogOf({ catalog: lists })).toBeUndefined();
  expect(cloudV2CatalogOf(undefined)).toBeUndefined();
});

test("a read the host refused holds the next opens back instead of asking at each", async () => {
  let tries = 0;
  let clock = 1_000;
  const p = page([], {
    told: async () => {
      tries += 1;
      throw Object.assign(new Error("refused"), { code: "transport.path_invalid" });
    },
  });
  const call = cloudV2CatalogCall(p.port, p.host, () => clock);
  expect(await call("cloud.snapshot.list", {})).toEqual({ snapshots: [] });
  await call("cloud.snapshot.list", {});
  expect(tries).toBe(1);
  clock += 60_001;
  await call("cloud.snapshot.list", {});
  expect(tries).toBe(2);
  // Any other failure (no client yet) is not held: the next open asks again.
  let other = 0;
  const q = page([], {
    told: async () => {
      other += 1;
      throw new Error("no client");
    },
  });
  const plain = cloudV2CatalogCall(q.port, q.host, () => 1_000);
  await plain("cloud.snapshot.list", {});
  await plain("cloud.snapshot.list", {});
  expect(other).toBe(2);
});
