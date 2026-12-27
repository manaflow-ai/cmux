import { afterEach, describe, expect, test } from "bun:test";
import { boundedNativeText } from "../src/agent-session/acpmux/header/nativeRowTools";
import { includedZdrHint } from "../src/agent-session/acpmux/includedZdrHintModel";
import { keptItems, type QueueItem } from "../src/agent-session/acpmux/queue/queueModel";
import { virtualRowStyle } from "../src/ui/VirtualList";

function makeCountingStorage(): { store: Storage; sets: number; removes: number } {
  const map = new Map<string, string>();
  const box = { sets: 0, removes: 0 };
  const store: Storage = {
    get length() {
      return map.size;
    },
    clear() {
      map.clear();
    },
    getItem(key: string) {
      return map.get(key) ?? null;
    },
    key(index: number) {
      return Array.from(map.keys())[index] ?? null;
    },
    removeItem(key: string) {
      box.removes += 1;
      map.delete(key);
    },
    setItem(key: string, value: string) {
      box.sets += 1;
      map.set(key, String(value));
    },
  };
  return {
    store,
    get sets() {
      return box.sets;
    },
    get removes() {
      return box.removes;
    },
  };
}

const origLocalStorage = Object.getOwnPropertyDescriptor(globalThis, "localStorage");

afterEach(() => {
  includedZdrHint.reset();
  if (origLocalStorage) Object.defineProperty(globalThis, "localStorage", origLocalStorage);
  else delete (globalThis as Record<string, unknown>).localStorage;
});

describe("queueModel keptItems zero-JSON structural equality", () => {
  const item = (overrides: Partial<QueueItem> = {}): QueueItem => ({
    id: "q-1",
    kind: "approval",
    sessionId: "s-1",
    host: "local",
    title: "Chat",
    harness: "claude",
    vendor: "anthropic",
    workspaceId: "w-1",
    ask: "Run test?",
    detail: "bun test",
    at: 1_000,
    score: 10,
    impact: 5,
    impactReasons: ["r1", "r2"],
    permissionId: "p-1",
    turnId: "t-1",
    options: [
      { optionId: "allow", name: "Allow" },
      { optionId: "deny", name: "Deny" },
    ],
    ...overrides,
  });

  test("reuses previous item object when only score/impact differ, and replaces when nested fields change", () => {
    const prev = [item({ score: 10, impact: 5 })];
    const sameReads = keptItems(prev, [item({ score: 99, impact: 1 })]);
    expect(sameReads[0]).toBe(prev[0]);

    // Changing nested options label produces the new object.
    const changedOption = keptItems(prev, [
      item({
        options: [
          { optionId: "allow", name: "Allow once" },
          { optionId: "deny", name: "Deny" },
        ],
      }),
    ]);
    expect(changedOption[0]).not.toBe(prev[0]);

    // Changing impactReasons order produces the new object.
    const changedReasons = keptItems(prev, [item({ impactReasons: ["r2", "r1"] })]);
    expect(changedReasons[0]).not.toBe(prev[0]);

    // Treating absent optional key identically to explicit undefined (matching JSON.stringify).
    const withUndefined = keptItems(prev, [item({ prUrl: undefined })]);
    expect(withUndefined[0]).toBe(prev[0]);
  });
});

describe("true LRU hit promotion for virtualRowStyle and boundedNativeText", () => {
  test("virtualRowStyle keeps hot row geometry style cached past capacity", () => {
    const hot = virtualRowStyle(42, 36);
    expect(virtualRowStyle(42, 36)).toBe(hot);
    // Fill 511 other entries; touch hot before pushing past 512 so hot survives LRU eviction.
    for (let i = 1; i <= 511; i += 1) virtualRowStyle(10_000 + i, 36);
    expect(virtualRowStyle(42, 36)).toBe(hot);
    virtualRowStyle(20_000, 36);
    expect(virtualRowStyle(42, 36)).toBe(hot);
  });

  test("boundedNativeText remains exact and promotes cache hits", () => {
    expect(boundedNativeText("hello")).toBe("hello");
    expect(boundedNativeText("   ")).toBe("…");
    expect(boundedNativeText("hello")).toBe("hello");
  });
});

describe("live localStorage write-skip for includedZdrHint", () => {
  test("skips redundant setItem calls and recovers after external clear()", () => {
    const mock = makeCountingStorage();
    Object.defineProperty(globalThis, "localStorage", { value: mock.store, configurable: true, writable: true });

    includedZdrHint.close();
    expect(mock.sets).toBe(1);
    includedZdrHint.close();
    expect(mock.sets).toBe(1);

    mock.store.clear();
    includedZdrHint.close();
    expect(mock.sets).toBe(2);
  });
});
