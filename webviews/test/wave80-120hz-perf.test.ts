import { describe, expect, test } from "bun:test";
import { readAddedRepos, rememberAddedRepo } from "../src/agent-session/acpmux/addedRepos";
import {
  MAX_REMEMBERED_PROJECTS,
  mergeCloudOptions,
  savedProjectCloudOptions,
  saveProjectCloudOptions,
} from "../src/agent-session/acpmux/cloudOptions/chatCloudOptions";
import { composerCopy, forgetCopy, rememberCopy } from "../src/agent-session/acpmux/composer/composerCopy";

function createMemoryStorage() {
  const data = new Map<string, string>();
  let sets = 0;
  let removes = 0;
  return {
    get sets() {
      return sets;
    },
    get removes() {
      return removes;
    },
    storage: {
      get length() {
        return data.size;
      },
      clear() {
        data.clear();
      },
      key(index: number) {
        return [...data.keys()][index] ?? null;
      },
      getItem(key: string) {
        return data.get(key) ?? null;
      },
      setItem(key: string, value: string) {
        sets += 1;
        data.set(key, value);
      },
      removeItem(key: string) {
        removes += 1;
        data.delete(key);
      },
    } as Storage,
  };
}

describe("Wave 80 — chatCloudOptions zero-JSON null fast path & bounded LRU", () => {
  test("savedProjectCloudOptions skips JSON.parse when storage is empty and rejects prototype keys", () => {
    const originalStorage = globalThis.localStorage;
    const mem = createMemoryStorage();
    Object.defineProperty(globalThis, "localStorage", { value: mem.storage, configurable: true, writable: true });
    const origParse = JSON.parse;
    let parseCalls = 0;
    JSON.parse = ((...args: Parameters<typeof JSON.parse>) => {
      parseCalls += 1;
      return origParse(...args);
    }) as typeof JSON.parse;
    try {
      expect(savedProjectCloudOptions("/repo/a")).toEqual({});
      expect(savedProjectCloudOptions("toString")).toEqual({});
      expect(parseCalls).toBe(0);
    } finally {
      JSON.parse = origParse;
      Object.defineProperty(globalThis, "localStorage", { value: originalStorage, configurable: true, writable: true });
    }
  });

  test("saveProjectCloudOptions bounds entries to MAX_REMEMBERED_PROJECTS and mergeCloudOptions strips undefined", () => {
    const originalStorage = globalThis.localStorage;
    const mem = createMemoryStorage();
    Object.defineProperty(globalThis, "localStorage", { value: mem.storage, configurable: true, writable: true });
    try {
      for (let i = 0; i < MAX_REMEMBERED_PROJECTS + 5; i += 1) {
        saveProjectCloudOptions(`/repo/p-${i}`, { team: `team-${i}` });
      }
      expect(savedProjectCloudOptions("/repo/p-0")).toEqual({});
      expect(savedProjectCloudOptions(`/repo/p-${MAX_REMEMBERED_PROJECTS + 4}`)).toEqual({
        team: `team-${MAX_REMEMBERED_PROJECTS + 4}`,
      });
      expect(mergeCloudOptions({ team: "t1", size: "large" }, { size: undefined, snapshot: "snap-1" })).toEqual({
        team: "t1",
        snapshot: "snap-1",
      });
    } finally {
      Object.defineProperty(globalThis, "localStorage", { value: originalStorage, configurable: true, writable: true });
    }
  });
});

describe("Wave 80 — addedRepos single-pass bounded rememberAddedRepo", () => {
  test("deduplicates case-insensitively and preserves newest-first order", () => {
    const originalStorage = globalThis.localStorage;
    const mem = createMemoryStorage();
    Object.defineProperty(globalThis, "localStorage", { value: mem.storage, configurable: true, writable: true });
    try {
      rememberAddedRepo({ fullName: "Org/RepoA", private: false }, 100);
      rememberAddedRepo({ fullName: "Org/RepoB", private: true }, 200);
      rememberAddedRepo({ fullName: "org/repoa", private: true }, 300);
      const list = readAddedRepos();
      expect(list.map((r) => r.fullName)).toEqual(["org/repoa", "Org/RepoB"]);
      expect(list[0]!.private).toBe(true);
    } finally {
      Object.defineProperty(globalThis, "localStorage", { value: originalStorage, configurable: true, writable: true });
    }
  });
});

describe("Wave 80 — composerCopy guarded writes & clean forget", () => {
  test("rememberCopy persists cleanly and forgetCopy skips removeItem when empty", () => {
    const mem = createMemoryStorage();
    expect(composerCopy([{ text: "plain" }], true, [])).toBeUndefined();
    forgetCopy(mem.storage);
    expect(mem.removes).toBe(0);
    const rev = rememberCopy({ text: "hello", parts: [{ text: "hello" }], items: [] }, undefined, mem.storage, "c1");
    expect(typeof rev).toBe("string");
    expect(mem.sets).toBe(1);
    expect(mem.storage.getItem("cmux.composer.copy.v1")).not.toBeNull();
    forgetCopy(mem.storage);
    expect(mem.removes).toBe(1);
    expect(mem.storage.getItem("cmux.composer.copy.v1")).toBeNull();
    forgetCopy(mem.storage);
    expect(mem.removes).toBe(1);
  });
});
