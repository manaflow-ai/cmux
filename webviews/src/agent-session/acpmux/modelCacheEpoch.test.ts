import { afterAll, beforeAll, expect, test } from "bun:test";
import {
  loadResolvedAlias,
  loadResolvedDefaults,
  rememberResolvedAlias,
  rememberResolvedDefault,
} from "./defaultChoice";
import { HarnessProfiles } from "./harnessProfiles";
import {
  currentModelCacheEpoch,
  isOlderCatalogTimestamp,
  readEpochCache,
  setBundledCatalogEpoch,
  writeEpochCache,
} from "./modelCacheEpoch";

function memoryStorage(): Storage {
  const map = new Map<string, string>();
  return {
    get length() {
      return map.size;
    },
    clear: () => map.clear(),
    getItem: (key: string) => map.get(key) ?? null,
    key: (index: number) => [...map.keys()][index] ?? null,
    removeItem: (key: string) => void map.delete(key),
    setItem: (key: string, value: string) => void map.set(key, value),
  };
}

const scope = globalThis as Record<string, unknown>;
const hadStorage = "localStorage" in scope;
const prevStorage = scope.localStorage;
const initialEpoch = currentModelCacheEpoch();

beforeAll(() => {
  scope.localStorage = memoryStorage();
});

afterAll(() => {
  if (hadStorage) scope.localStorage = prevStorage;
  else delete scope.localStorage;
  const suffix = initialEpoch.includes(":") ? initialEpoch.slice(initialEpoch.indexOf(":") + 1) : "";
  if (suffix) setBundledCatalogEpoch(suffix);
});

test("readEpochCache drops unversioned legacy entries and stale epochs", () => {
  const storage = memoryStorage();
  storage.setItem("test.key", JSON.stringify({ legacy: true }));
  expect(readEpochCache(storage, "test.key", "v1:2026-12-08T00:00:00Z")).toBeUndefined();
  expect(storage.getItem("test.key")).toBeNull();

  writeEpochCache(storage, "test.key", { ok: 1 }, "v1:2026-12-07T00:00:00Z");
  expect(readEpochCache(storage, "test.key", "v1:2026-12-08T00:00:00Z")).toBeUndefined();
  expect(storage.getItem("test.key")).toBeNull();

  writeEpochCache(storage, "test.key", { ok: 2 }, "v1:2026-12-08T00:00:00Z");
  expect(readEpochCache<{ ok: number }>(storage, "test.key", "v1:2026-12-08T00:00:00Z")).toEqual({ ok: 2 });
});

test("isOlderCatalogTimestamp compares ISO timestamps and ignores non-ISO labels", () => {
  expect(isOlderCatalogTimestamp("2026-11-16T00:00:00Z", "2026-12-07T00:00:00Z")).toBe(true);
  expect(isOlderCatalogTimestamp("2026-12-08T00:00:00Z", "2026-12-07T00:00:00Z")).toBe(false);
  expect(isOlderCatalogTimestamp("2026-12-07T00:00:00Z", "2026-12-07T00:00:00Z")).toBe(false);
  expect(isOlderCatalogTimestamp("kept", "2026-12-07T00:00:00Z")).toBe(false);
});

test("HarnessProfiles drops legacy unversioned or prior-epoch profiles on upgrade", () => {
  const storage = memoryStorage();
  // Legacy unversioned array from an older build carrying stale modes.
  storage.setItem(
    "cmux.acpmux.harnessProfiles.v1",
    JSON.stringify([{ harness: "gemini", modes: { availableModes: [{ id: "yolo", name: "YOLO" }] } }]),
  );
  const first = new HarnessProfiles(() => storage);
  expect(first.get("gemini")).toBeUndefined();

  // Observing under the current epoch persists and reloads within the same epoch.
  setBundledCatalogEpoch("2026-12-08T00:00:00Z");
  first.observe({
    sessionId: "s1",
    turnCount: 0,
    harness: "antigravity",
    model: "gemini-4-neon",
  });
  const reloaded = new HarnessProfiles(() => storage);
  expect(reloaded.get("antigravity")?.model).toBe("gemini-4-neon");

  // Advancing the bundled catalog epoch sweeps the prior build's cached profiles.
  setBundledCatalogEpoch("2026-12-09T00:00:00Z");
  const upgraded = new HarnessProfiles(() => storage);
  expect(upgraded.get("antigravity")).toBeUndefined();
});

test("resolvedDefaults and resolvedAliases sweep across bundled catalog epochs", () => {
  const storage = scope.localStorage as Storage;
  storage.setItem("cmux.acpmux.resolvedDefaults", JSON.stringify({ gemini: "gemini-4-neon" }));
  storage.setItem("cmux.acpmux.resolvedAliases", JSON.stringify({ "gemini\u0000auto": "gemini-4-neon" }));
  expect(loadResolvedDefaults()).toEqual({});
  expect(loadResolvedAlias("gemini", "auto")).toBeUndefined();

  setBundledCatalogEpoch("2026-12-08T00:00:00Z");
  rememberResolvedDefault("antigravity", "gemini-4-neon");
  rememberResolvedAlias("claude", "opus", "claude-opus-5-5");
  expect(loadResolvedDefaults()).toEqual({ antigravity: "gemini-4-neon" });
  expect(loadResolvedAlias("claude", "opus")).toBe("claude-opus-5-5");

  setBundledCatalogEpoch("2026-12-10T00:00:00Z");
  expect(loadResolvedDefaults()).toEqual({});
  expect(loadResolvedAlias("claude", "opus")).toBeUndefined();
});
