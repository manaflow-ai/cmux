import { expect, test } from "bun:test";
import type { CloudEnvironment } from "../../pages/cloud/environmentModel";
import { cloudSnapshotsFromReply } from "./cloudOptions/cloudOptionsModel";
import { cloudV2CatalogCall, cloudV2CatalogOf, type CloudV2Catalog, type CloudV2CatalogPort } from "./cloudV2Catalog";

const environment = (id: string, name = id): CloudEnvironment => ({
  id,
  scope: "personal",
  name,
  is_default: false,
  setup_script: "bun install",
  env_vars: [{ name: "API_URL", value: "" }],
  secrets: [],
  network: { mode: "full", package_managers: true, domains: [] },
  created_at: "2026-12-01T00:00:00.000Z",
  updated_at: "2026-12-02T00:00:00.000Z",
  updated_by: "u_1",
});

const lists: CloudV2Catalog = {
  environments: [environment("env_1", "paint")],
  snapshots: [
    { id: "snap_old", name: "old", created_at: "2026-11-01T00:00:00.000Z" },
    { id: "snap_new", name: "new", created_at: "2026-12-01T00:00:00.000Z" },
  ],
};
const meta = (catalog: CloudV2Catalog) => ({ "cmux.cloud": { catalog } });

/// A page whose bridge tells `told` to a hidden chat and answers each ask from `answers`.
function page(told: unknown[], answers: Record<string, CloudV2Catalog> = {}, over: Partial<CloudV2CatalogPort> = {}) {
  const asks: string[] = [];
  const hosted: string[] = [];
  let reads = 0;
  const port: CloudV2CatalogPort = {
    on: () => true,
    told: async (heard) => {
      reads += 1;
      for (const said of told) if (heard(said)) return;
    },
    ask: async (value) => {
      asks.push(value);
      const verb = value.split(":")[0]!;
      const answer = answers[verb];
      if (!answer) throw Object.assign(new Error("refused"), { code: "transport.gesture_required" });
      return { _meta: meta(answer) };
    },
    ...over,
  };
  const host = async (method: string) => {
    hosted.push(method);
    return method === "cloud.snapshot.list" ? { snapshots: [{ id: "v1" }] } : [];
  };
  return { port, asks, hosted, reads: () => reads, host };
}

test("off, every call is the app's own", async () => {
  const p = page([meta(lists)], {}, { on: () => false });
  const call = cloudV2CatalogCall(p.port, p.host);
  expect(await call("cloud.snapshot.list", {})).toEqual({ snapshots: [{ id: "v1" }] });
  await call("cloud.environment.list", {});
  expect(p.hosted).toEqual(["cloud.snapshot.list", "cloud.environment.list"]);
  expect(p.reads()).toBe(0);
});

test("the lists are told once and serve the snapshot menu and the environment list, with no press spent", async () => {
  // The bridge says other things of the hidden chat first (the repository picker): skipped.
  const p = page([{ "cmux.cloud": { githubPicker: { accounts: [], repos: [] } } }, undefined, meta(lists)]);
  const call = cloudV2CatalogCall(p.port, p.host, () => 1000);
  const snapshots = cloudSnapshotsFromReply(await call("cloud.snapshot.list", {}));
  expect(snapshots.map((row) => row.id)).toEqual(["snap_new", "snap_old"]);
  expect(await call("cloud.environment.list", {})).toEqual(lists.environments);
  expect(await call("cloud.environment.get", { id: "env_1" })).toEqual(lists.environments![0]);
  expect(p.reads()).toBe(1);
  expect(p.asks).toEqual([]);
  expect(p.hosted).toEqual([]);
});

test("a bridge that tells nothing leaves the app's own answer; a stale read is read again", async () => {
  const silent = page([undefined]);
  expect(await cloudV2CatalogCall(silent.port, silent.host)("cloud.snapshot.list", {})).toEqual({
    snapshots: [{ id: "v1" }],
  });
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
});

test("Save and New are asked with the press, and what they answer replaces the list's row", async () => {
  const saved = environment("env_1", "blue");
  const made = environment("env_2", "site");
  const p = page([meta(lists)], { update: { environment: saved }, create: { environment: made } }, { repo: () => "acme/site" });
  const call = cloudV2CatalogCall(p.port, p.host);
  await call("cloud.environment.list", {});
  expect(await call("cloud.environment.update", { id: "env_1", patch: { name: "blue" } })).toEqual(saved);
  expect(p.asks[0]).toBe(`update:${JSON.stringify({ id: "env_1", patch: { name: "blue" } })}`);
  expect(await call("cloud.environment.create", { environment: { name: "site", setup_script: null } })).toEqual(made);
  expect(p.asks[1]).toBe(`create:${JSON.stringify({ name: "site", repo: "acme/site" })}`);
  const listed = (await call("cloud.environment.list", {})) as CloudEnvironment[];
  expect(listed.map((item) => item.name).sort()).toEqual(["blue", "site"]);
  // No suggested script on Cloud v2: an empty one, which the editor offers as none.
  expect(await call("cloud.environment.derive", { repo: "acme/site" })).toEqual({ setup: { script: "" } });
});

test("a refused write is the bridge's refusal, never a save that looks done", async () => {
  const p = page([meta(lists)]);
  const call = cloudV2CatalogCall(p.port, p.host);
  await expect(call("cloud.environment.update", { id: "env_1", patch: {} })).rejects.toMatchObject({
    code: "transport.gesture_required",
  });
  // An answer with no environment in it is no save either.
  const empty = page([meta(lists)], { update: {} });
  await expect(cloudV2CatalogCall(empty.port, empty.host)("cloud.environment.update", { id: "env_1" })).rejects.toThrow();
});

test("the catalog is read from the answer's _meta, and from nothing else", () => {
  expect(cloudV2CatalogOf({ _meta: meta(lists) })).toEqual(lists);
  expect(cloudV2CatalogOf({ _meta: { "cmux.cloud": { catalog: "x" } } })).toBeUndefined();
  expect(cloudV2CatalogOf({ catalog: lists })).toBeUndefined();
  expect(cloudV2CatalogOf(undefined)).toBeUndefined();
});
