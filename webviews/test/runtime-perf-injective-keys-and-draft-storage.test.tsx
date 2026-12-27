import { afterEach, describe, expect, test } from "bun:test";
import { cachePersistedDraft } from "../src/agent-session/acpmux/composerDraft";
import { rememberNewChatPlace } from "../src/agent-session/acpmux/lastNewChatPlace";
import { workflowAgentKey } from "../src/agent-session/acpmux/summary/foldWorkflows";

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

describe("injective length-prefixed workflowAgentKey", () => {
  test("never collides across delimiter characters in nodeId", () => {
    expect(workflowAgentKey("a|1", 2)).not.toBe(workflowAgentKey("a", 1));
    expect(workflowAgentKey("a:1", 2)).not.toBe(workflowAgentKey("a", 12));
    expect(workflowAgentKey("node-1", 0)).toBe(workflowAgentKey("node-1", 0));
  });
});

describe("live localStorage write-skip for composerDraft and lastNewChatPlace", () => {
  test("cachePersistedDraft skips redundant setItem/removeItem writes and recovers after clear()", () => {
    const mock = makeCountingStorage();
    Object.defineProperty(globalThis, "localStorage", { value: mock.store, configurable: true, writable: true });

    // Empty draft with nothing stored does not call removeItem.
    cachePersistedDraft("chat-1", "   ");
    expect(mock.sets).toBe(0);
    expect(mock.removes).toBe(0);

    cachePersistedDraft("chat-1", "hello world");
    expect(mock.sets).toBe(1);
    cachePersistedDraft("chat-1", "hello world");
    expect(mock.sets).toBe(1);

    // External clear + re-cache restores the draft cleanly.
    mock.store.clear();
    cachePersistedDraft("chat-1", "hello world");
    expect(mock.sets).toBe(2);

    // Clearing non-empty draft removes once; second clear skips removeItem.
    cachePersistedDraft("chat-1", "");
    expect(mock.removes).toBe(1);
    cachePersistedDraft("chat-1", "");
    expect(mock.removes).toBe(1);
  });

  test("rememberNewChatPlace skips identical writes and recovers after clear()", () => {
    const mock = makeCountingStorage();
    rememberNewChatPlace({ kind: "cloud" }, mock.store);
    expect(mock.sets).toBe(1);
    rememberNewChatPlace({ kind: "cloud" }, mock.store);
    expect(mock.sets).toBe(1);

    mock.store.clear();
    rememberNewChatPlace({ kind: "cloud" }, mock.store);
    expect(mock.sets).toBe(2);
  });
});
