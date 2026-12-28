import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { keepCloudIncluded } from "../src/agent-session/acpmux/cloudIncludedKept";
import { keptThumb, keepThumb } from "../src/agent-session/acpmux/composer/imagePool";
import { watchFirstLoad } from "../src/agent-session/acpmux/firstLoadWatch";
import { skip } from "../src/agent-session/acpmux/harnessHealthNoticeModel";
import { SubsessionStore } from "../src/agent-session/acpmux/subagents/subsessions";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";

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
  if (origLocalStorage) Object.defineProperty(globalThis, "localStorage", origLocalStorage);
  else delete (globalThis as Record<string, unknown>).localStorage;
});

describe("firstLoadWatch parked-tab teardown", () => {
  test("finishes immediately when data-cmux-page-hidden is added on a visible document", async () => {
    const dom = new JSDOM("<!doctype html><html><body></body></html>", {
      url: "http://localhost/",
      pretendToBeVisual: true,
    });
    const doc = dom.window.document;
    const records: unknown[] = [];
    let rafCalls = 0;
    const cancelled: number[] = [];
    dom.window.requestAnimationFrame = () => {
      rafCalls += 1;
      return rafCalls;
    };
    dom.window.cancelAnimationFrame = (id: number) => {
      cancelled.push(id);
    };

    watchFirstLoad(dom.window as unknown as Window, (fields) => records.push(fields));
    expect(rafCalls).toBe(1);
    expect(cancelled).toEqual([]);

    doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
    await Promise.resolve();
    expect(cancelled).toEqual([1]);
  });
});

describe("imagePool keptThumb LRU hit-promotion", () => {
  test("reading a thumb refreshes its recency so it survives 64 newer inserts", () => {
    const thumb = { url: "blob:hot", width: 100, height: 80 };
    keepThumb("hot-thumb", thumb);
    for (let i = 0; i < 63; i += 1) {
      keepThumb(`fill-${i}`, { url: `blob:${i}`, width: 10, height: 10 });
    }
    // Promote hot-thumb to MRU
    expect(keptThumb("hot-thumb")).toBe(thumb);
    // Insert one more entry (capacity 64): fill-0 should be evicted, not hot-thumb
    keepThumb("fill-overflow", { url: "blob:overflow", width: 10, height: 10 });
    expect(keptThumb("hot-thumb")).toBe(thumb);
    expect(keptThumb("fill-0")).toBeUndefined();
  });
});

describe("SubsessionStore scalar namedKey", () => {
  test("ignores reordered identical session lists and notifies on delimiter-bearing name changes", () => {
    const store = new SubsessionStore();
    let notifications = 0;
    const stop = store.subscribeNames(() => {
      notifications += 1;
    });
    const a = { sessionId: "s1", name: "a,b", displayName: "c", harness: "claude", cwd: "/repo" };
    const b = { sessionId: "s2", name: "x", displayName: "y", harness: "codex", cwd: "/repo" };

    store.set([a, b, a]);
    const afterFirst = notifications;
    expect(afterFirst).toBeGreaterThan(0);

    // Reordering with identical fields must not notify again
    store.set([b, a, a]);
    expect(notifications).toBe(afterFirst);

    // Different comma split across name/displayName must notify
    store.set([{ ...a, name: "a", displayName: "b,c" }, b, { ...a, name: "a", displayName: "b,c" }]);
    expect(notifications).toBe(afterFirst + 1);
    stop();
  });
});

describe("live localStorage write/remove-skip", () => {
  test("keepCloudIncluded skips redundant removes when empty and skips unchanged payload writes", () => {
    const mock = makeCountingStorage();
    Object.defineProperty(globalThis, "localStorage", { value: mock.store, configurable: true, writable: true });

    keepCloudIncluded(null);
    expect(mock.removes).toBe(0);

    keepCloudIncluded({ tier: "pro" });
    const setsAfterFirst = mock.sets;
    expect(setsAfterFirst).toBe(2);

    keepCloudIncluded(null);
    expect(mock.removes).toBe(2);
    keepCloudIncluded(null);
    expect(mock.removes).toBe(2);
  });

  test("harnessHealthNoticeModel skip avoids redundant writes and recovers after clear()", () => {
    const mock = makeCountingStorage();
    Object.defineProperty(globalThis, "localStorage", { value: mock.store, configurable: true, writable: true });

    skip("claude", "2.1.0");
    expect(mock.sets).toBe(1);
    skip("claude", "2.1.0");
    expect(mock.sets).toBe(1);

    mock.store.clear();
    skip("claude", "2.1.0");
    expect(mock.sets).toBe(2);
  });
});
