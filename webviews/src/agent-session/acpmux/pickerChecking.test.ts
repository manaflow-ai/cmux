// Leo 2026-12-12: "eliminate the sometimes a harness showing as unavailable bug". acpmux retries a
// failed model probe (hub/probe_retry.rs) and says `probeChecking` meanwhile; the picker reads that,
// and a stored catalog's failed probe, as checking, never as unavailable.
import { expect, test } from "bun:test";
import { HarnessCatalogCache, unknownUntilFetched, type HarnessCatalog } from "./catalog";
import { mergeModelCatalog } from "./modelCatalog";
import { uniqueHarnesses } from "./modelPickerModel";

const names = { harnesses: [{ id: "opencode", name: "OpenCode", kind: "acp" }] };

test("a probe being retried reads as checking, not unavailable", () => {
  const [entry] = mergeModelCatalog(names, {
    harnesses: [{ harness: "opencode", models: [{ id: "gpt-5", name: "GPT-5" }], probeChecking: true }],
  });
  expect(entry?.unavailable).toBeUndefined();
  expect(entry?.checking).toBe(true);
  expect(entry?.models.map((model) => model.id)).toEqual(["gpt-5"]);
  const [choice] = uniqueHarnesses([{ ...entry!, pickable: true }]);
  expect(choice?.checking).toBe(true);
  expect(choice?.unavailable).toBeUndefined();
});

test("a failure that stands is still unavailable, with its reason", () => {
  const [entry] = mergeModelCatalog(names, {
    harnesses: [{ harness: "opencode", models: [], probeError: "signed out" }],
  });
  expect(entry?.unavailable).toBe("signed out");
  expect(entry?.probeFailed).toBe(true);
  expect(entry?.checking).toBeUndefined();
});

test("a stored catalog's failed probe draws as checking until acpmux answers", () => {
  const stored = [
    { id: "opencode", name: "OpenCode", models: [], unavailable: "timed out", probeFailed: true },
    { id: "grok", name: "Grok", models: [], unavailable: "launcher refused" },
  ];
  const [opencode, grok] = unknownUntilFetched(stored);
  expect(opencode?.unavailable).toBeUndefined();
  expect(opencode?.probeFailed).toBeUndefined();
  expect(opencode?.checking).toBe(true);
  // A launcher refusal is acpmux's config, not a probe: it stays.
  expect(grok?.unavailable).toBe("launcher refused");

  const read = new HarnessCatalogCache(() => storageWith("cmux.acpmux.harnessCatalog.v2", stored)).read();
  expect(read?.catalog[0]?.checking).toBe(true);
  expect(read?.catalog[0]?.unavailable).toBeUndefined();
});

test("a catalog stored by an older build is not read: it cannot tell sign-in from timeout", () => {
  const stored = [
    { id: "opencode", name: "OpenCode", models: [], unavailable: "timed out", probeFailed: true },
    { id: "grok", name: "Grok", models: [], unavailable: "Authentication required", probeFailed: true },
  ];
  // Neither a stale Unavailable nor a sign-in refusal turned Checking: no stored state until acpmux answers.
  expect(new HarnessCatalogCache(() => storageWith("cmux.acpmux.harnessCatalog.v1", stored)).read()).toBeUndefined();
});

function storageWith(key: string, catalog: unknown): Storage {
  const items = new Map<string, string>([[key, JSON.stringify({ catalog, at: 1 })]]);
  return {
    getItem: (k: string) => items.get(k) ?? null,
    setItem: (k: string, value: string) => void items.set(k, value),
  } as unknown as Storage;
}

test("a confirmed chat-start auth error stays unavailable, live and stored", () => {
  const [entry] = mergeModelCatalog(names, {
    harnesses: [
      {
        harness: "opencode",
        models: [],
        probeError: "Authentication required",
        probeErrorConfirmed: true,
      },
    ],
  });
  expect(entry?.unavailable).toBe("Authentication required");
  expect(entry?.refusalConfirmed).toBe(true);
  expect(entry?.checking).toBeUndefined();
  const [stored] = unknownUntilFetched([entry!]);
  expect(stored?.unavailable).toBe("Authentication required");
  expect(stored?.checking).toBeUndefined();
});

test("an older catalog response cannot overwrite newer memory or storage", () => {
  const items = new Map<string, string>();
  const storage = {
    getItem: (key: string) => items.get(key) ?? null,
    setItem: (key: string, value: string) => void items.set(key, value),
  } as unknown as Storage;
  const cache = new HarnessCatalogCache(() => storage);
  const older = cache.beginFetch();
  const newer = cache.beginFetch();
  const current: HarnessCatalog = [{ id: "codex", name: "Codex", models: [{ id: "new", name: "New" }] }];
  expect(cache.merge(current, 2, newer)).toEqual(current);

  const returned = cache.merge(
    [
      { id: "codex", name: "Codex", models: [{ id: "old", name: "Old" }] },
      { id: "folder", name: "Folder", models: [], folder: { folder: "/project", state: "enabled" } },
    ] as never,
    1,
    older,
  );
  expect(returned).toEqual([
    ...current,
    { id: "folder", name: "Folder", models: [], folder: { folder: "/project", state: "enabled" } },
  ]);
  expect(cache.read()?.catalog).toEqual(current);
  expect(JSON.parse(items.get("cmux.acpmux.harnessCatalog.v2")!).catalog).toEqual(current);
});
