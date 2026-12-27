import { afterEach, describe, expect, test } from "bun:test";
import { commandMessage } from "../src/agent-session/acpmux/conversation/agentMessages";
import { newReferenceScopeCache, turnOpener } from "../src/agent-session/acpmux/conversation/bareReferences";
import { keepPromptTops, resetPromptTops } from "../src/agent-session/acpmux/conversation/transcriptHeights";
import { HarnessProfiles } from "../src/agent-session/acpmux/harnessProfiles";
import {
  learnPromptCount,
  resetPromptCountSeedsForTests,
} from "../src/agent-session/acpmux/threadMinimap/railCountSeed";
import { NativePopupEventFence } from "../src/ui/nativePopupEvents";
import { toastKey } from "../src/ui/NoticeStack";
import type { NativePopupModel } from "../src/ui/popupProtocol";

function makeCountingStorage(): { store: Storage; sets: number } {
  const map = new Map<string, string>();
  const box = { sets: 0 };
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
  };
}

const origLocalStorage = Object.getOwnPropertyDescriptor(globalThis, "localStorage");

afterEach(() => {
  resetPromptTops();
  resetPromptCountSeedsForTests();
  if (origLocalStorage) Object.defineProperty(globalThis, "localStorage", origLocalStorage);
  else delete (globalThis as Record<string, unknown>).localStorage;
});

describe("injective zero-JSON keys", () => {
  test("toastKey is injective across delimiter characters and ignores non-string/empty specs", () => {
    expect(toastKey({ kind: "toast" })).toBeUndefined();
    expect(toastKey({ kind: "toast", title: <span>jsx</span> })).toBeUndefined();

    const a = toastKey({ kind: "toast", title: "a|b", message: "c" });
    const b = toastKey({ kind: "toast", title: "a", message: "b|c" });
    expect(a).toBeDefined();
    expect(b).toBeDefined();
    expect(a).not.toBe(b);
    expect(toastKey({ kind: "toast", title: "a|b", message: "c" })).toBe(a);
  });

  test("NativePopupEventFence distinguishes ancestry, options, slider stops, and delimiter strings", () => {
    const fence = new NativePopupEventFence();
    const base: NativePopupModel = {
      schemaVersion: 1,
      id: "popup",
      revision: 1,
      anchor: { left: 0, top: 0, right: 10, bottom: 10 },
      side: "bottom",
      align: "start",
      width: 240,
      rows: [
        {
          id: "a|b",
          kind: "choice",
          label: "Mode",
          value: "x:1",
          options: [
            { id: "x:1", label: "One" },
            { id: "y,2", label: "Two" },
          ],
          actions: [{ id: "acc-1", label: "Pin", keepOpen: true }],
        },
        {
          id: "group",
          kind: "submenu",
          label: "Group",
          children: [
            {
              id: "child",
              kind: "slider",
              label: "Level",
              minimum: 0,
              maximum: 10,
              step: 1,
              slider: {
                stops: [
                  { value: "1", label: "Low" },
                  { value: "5", label: "High" },
                ],
              },
            },
          ],
        },
      ],
    };
    fence.update(base);
    expect(fence.accepts({ type: "change", popupId: "popup", revision: 1, id: "a|b", value: "y,2" })).toBe(true);
    expect(fence.accepts({ type: "pick", popupId: "popup", revision: 1, id: "acc-1" })).toBe(true);

    // Unchanged model keeps revision 1 fence valid.
    fence.update({ ...base, revision: 2 });
    expect(fence.accepts({ type: "change", popupId: "popup", revision: 1, id: "a|b", value: "y,2" })).toBe(true);

    // Changing option disabled state retires revision 1 events.
    fence.update({
      ...base,
      revision: 3,
      rows: [
        {
          ...base.rows![0]!,
          options: [
            { id: "x:1", label: "One" },
            { id: "y,2", label: "Two", disabled: true },
          ],
        },
        base.rows![1]!,
      ],
    });
    expect(fence.accepts({ type: "change", popupId: "popup", revision: 1, id: "a|b", value: "y,2" })).toBe(false);
    expect(fence.accepts({ type: "change", popupId: "popup", revision: 3, id: "a|b", value: "x:1" })).toBe(true);

    // Comma-containing slider stop values must encode injectively and retire prior revisions.
    fence.update({
      ...base,
      revision: 4,
      rows: [
        base.rows![0]!,
        {
          ...base.rows![1]!,
          children: [
            {
              ...base.rows![1]!.children![0]!,
              slider: {
                stops: [
                  { value: "a,b", label: "First" },
                  { value: "c", label: "Second" },
                ],
              },
            },
          ],
        },
      ],
    });
    expect(fence.accepts({ type: "change", popupId: "popup", revision: 4, id: "child", value: "a,b" })).toBe(true);
    fence.update({
      ...base,
      revision: 5,
      rows: [
        base.rows![0]!,
        {
          ...base.rows![1]!,
          children: [
            {
              ...base.rows![1]!.children![0]!,
              slider: {
                stops: [
                  { value: "a", label: "First" },
                  { value: "b,c", label: "Second" },
                ],
              },
            },
          ],
        },
      ],
    });
    expect(fence.accepts({ type: "change", popupId: "popup", revision: 4, id: "child", value: "a,b" })).toBe(false);
    expect(fence.accepts({ type: "change", popupId: "popup", revision: 5, id: "child", value: "b,c" })).toBe(true);
  });
});

describe("O(1) LRU caches and fold lookup", () => {
  test("commandMessage stays accurate past 2000 unique commands", () => {
    for (let i = 0; i < 2050; i += 1) {
      expect(commandMessage(`echo step-${i}`)).toBeUndefined();
    }
    const parsed = commandMessage('tell-coordinator "ready"');
    expect(parsed?.text).toBe("ready");
  });

  test("turnOpener strips :fold suffix without regex and resolves nearest turn", () => {
    const cache = newReferenceScopeCache();
    cache.rowTurn.set("row-1", "turn-1");
    expect(turnOpener(cache, [{ id: "row-1:fold" }], 0)).toBe("turn-1");
    expect(turnOpener(cache, [{ id: "row-1" }, { id: "footer-1" }], 1)).toBe("turn-1");
  });
});

describe("live localStorage write-skip honors external clear()", () => {
  test("HarnessProfiles skips unchanged writes and re-writes after external storage.clear()", () => {
    const mock = makeCountingStorage();
    const profiles = new HarnessProfiles(() => mock.store);
    profiles.observe({ sessionId: "s1", harness: "claude", model: "claude-opus" });
    expect(mock.sets).toBe(1);

    // Same observation does not write again.
    profiles.observe({ sessionId: "s1", harness: "claude", model: "claude-opus" });
    expect(mock.sets).toBe(1);

    // External clear + re-observe restores the stored entry cleanly.
    mock.store.clear();
    profiles.observe({ sessionId: "s1", harness: "claude", model: "claude-opus" });
    expect(mock.sets).toBe(2);
    expect(mock.store.getItem("cmux.acpmux.harnessProfiles.v1")).not.toBeNull();
  });

  test("transcriptHeights and railCountSeed skip unchanged writes when storage already matches", () => {
    const mock = makeCountingStorage();
    Object.defineProperty(globalThis, "localStorage", { value: mock.store, configurable: true, writable: true });

    keepPromptTops("chat-1", 800, [{ id: "p1", top: 120 }]);
    expect(mock.sets).toBe(1);
    keepPromptTops("chat-1", 800, [{ id: "p1", top: 120 }]);
    expect(mock.sets).toBe(1);

    learnPromptCount("chat-1", 10, 8);
    expect(mock.sets).toBe(2);
    learnPromptCount("chat-1", 10, 8);
    expect(mock.sets).toBe(2);
  });
});
