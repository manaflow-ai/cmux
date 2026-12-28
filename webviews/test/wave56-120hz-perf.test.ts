import { describe, expect, test } from "bun:test";
import {
  dismissedRecapKeys,
  recapDismissed,
  rememberRecapDismissed,
} from "../src/agent-session/acpmux/conversation/recapDismissed";
import { HarnessProfiles } from "../src/agent-session/acpmux/harnessProfiles";
import { resetHeaderStateForTests, setHeaderState } from "../src/agent-session/acpmux/header/headerState";
import { framesPaneKey, loadDock, saveDock, type DockState } from "../src/agent-session/acpmux/liveFrames/dockState";
import {
  rememberChats,
  resetSettledChatsForTests,
  settledChats,
  type SettledChats,
} from "../src/agent-session/acpmux/newtab/settledCache";

function spyJson() {
  const realParse = JSON.parse;
  const realStringify = JSON.stringify;
  let parses = 0;
  let stringifies = 0;
  JSON.parse = ((...args: Parameters<typeof JSON.parse>) => {
    parses += 1;
    return realParse(...args);
  }) as typeof JSON.parse;
  JSON.stringify = ((...args: Parameters<typeof JSON.stringify>) => {
    stringifies += 1;
    return realStringify(...args);
  }) as typeof JSON.stringify;
  return {
    get parses() {
      return parses;
    },
    get stringifies() {
      return stringifies;
    },
    reset() {
      parses = 0;
      stringifies = 0;
    },
    restore() {
      JSON.parse = realParse;
      JSON.stringify = realStringify;
    },
  };
}

function makeMemoryStorage(): Storage & { getCalls: number; setCalls: number } {
  const map = new Map<string, string>();
  const store = {
    getCalls: 0,
    setCalls: 0,
    get length() {
      return map.size;
    },
    key: (index: number) => [...map.keys()][index] ?? null,
    getItem: (key: string) => {
      store.getCalls += 1;
      return map.has(key) ? map.get(key)! : null;
    },
    setItem: (key: string, value: string) => {
      store.setCalls += 1;
      map.set(key, value);
    },
    removeItem: (key: string) => void map.delete(key),
    clear: () => map.clear(),
  };
  return store;
}

function withLocalStorage(run: (store: Storage & { getCalls: number; setCalls: number }) => void) {
  const scope = globalThis as { localStorage?: Storage };
  const prev = scope.localStorage;
  const store = makeMemoryStorage();
  scope.localStorage = store;
  try {
    run(store);
  } finally {
    if (prev === undefined) delete scope.localStorage;
    else scope.localStorage = prev;
  }
}

describe("Wave 56 — Write-through storage memoization and zero-stringify hot paths in acpmux", () => {
  test("recapDismissed: write-through cache avoids post-write JSON.parse and serves O(1) lookups", () => {
    withLocalStorage(() => {
      const json = spyJson();
      try {
        rememberRecapDismissed("chat-1:42");
        json.reset();
        const first = dismissedRecapKeys();
        for (let i = 0; i < 50; i += 1) {
          expect(recapDismissed("chat-1:42")).toBe(true);
          expect(recapDismissed("chat-1:99")).toBe(false);
          expect(dismissedRecapKeys()).toBe(first);
        }
        expect(json.parses).toBe(0);
      } finally {
        json.restore();
      }
    });
  });

  test("HarnessProfiles: unchanged observe() performs 0 JSON.stringify and 0 storage calls", () => {
    const store = makeMemoryStorage();
    const profiles = new HarnessProfiles(() => store);
    const modes = [{ id: "auto", label: "Auto" }];
    const summary = {
      sessionId: "s1",
      harness: "claude",
      model: "claude-opus",
      modes,
    } as unknown as Parameters<HarnessProfiles["observe"]>[0];

    profiles.observe(summary, true);
    expect(store.setCalls).toBe(1);
    store.getCalls = 0;
    store.setCalls = 0;

    const json = spyJson();
    try {
      for (let i = 0; i < 50; i += 1) {
        profiles.observe(summary, false);
      }
      expect(json.stringifies).toBe(0);
      expect(store.setCalls).toBe(0);

      // External storage.clear() restores cleanly with 0 JSON.stringify calls.
      store.clear();
      profiles.observe(summary, false);
      expect(json.stringifies).toBe(0);
      expect(store.setCalls).toBe(1);
    } finally {
      json.restore();
    }
  });

  test("settledCache and dockState: write-through memoization, clone isolation, and memoized framesPaneKey", () => {
    withLocalStorage(() => {
      resetSettledChatsForTests();
      const json = spyJson();
      try {
        const sample = {
          rows: [{ sessionId: "s1", title: "Alpha" }],
          ready: true,
        } as unknown as SettledChats;
        rememberChats(sample, 1);
        sample.rows[0]!.title = "mutated-input";
        json.reset();
        for (let i = 0; i < 50; i += 1) {
          const loaded = settledChats()!;
          expect(loaded.rows[0]!.title).toBe("Alpha");
          loaded.rows[0]!.title = "mutated-read";
          loaded.rows.push(loaded.rows[0]!);
        }
        expect(json.parses).toBe(0);

        const dockStore = makeMemoryStorage();
        const dock: DockState = { x: 10, y: 20, width: 320, height: 240, mode: "open" };
        saveDock("pane-1", dock, dockStore);
        dock.x = 999;
        json.reset();
        for (let i = 0; i < 50; i += 1) {
          const loaded = loadDock("pane-1", dockStore)!;
          expect(loaded).toEqual({ x: 10, y: 20, width: 320, height: 240, mode: "open" });
          loaded.x = -1;
        }
        expect(json.parses).toBe(0);

        expect(framesPaneKey("chat-x", "")).toBe("chat-x");
        expect(framesPaneKey("chat-x", "?pane=p7&foo=1")).toBe("p7");
        expect(framesPaneKey("chat-y", "?pane=p7&foo=1")).toBe("p7");
        expect(framesPaneKey("chat-y", "?foo=1")).toBe("chat-y");
      } finally {
        json.restore();
        resetSettledChatsForTests();
      }
    });
  });

  test("headerState: repeated non-look header pushes skip JSON.stringify and localStorage reads", () => {
    withLocalStorage((store) => {
      resetHeaderStateForTests();
      const json = spyJson();
      try {
        setHeaderState({ version: 1, workspace: { title: "Turn 1", chats: 1 }, inspector: true });
        expect(store.setCalls).toBe(1);
        store.getCalls = 0;
        store.setCalls = 0;
        json.reset();

        for (let i = 2; i <= 50; i += 1) {
          setHeaderState({ version: i, workspace: { title: `Turn ${i}`, chats: i }, inspector: true });
        }
        expect(json.stringifies).toBe(0);
        expect(store.setCalls).toBe(0);

        // External storage.clear() restores with 0 JSON.stringify calls.
        store.clear();
        setHeaderState({ version: 51, workspace: { title: "Turn 51", chats: 51 }, inspector: true });
        expect(json.stringifies).toBe(0);
        expect(store.setCalls).toBe(1);

        // Changing a look field serializes and writes once.
        setHeaderState({ version: 52, workspace: { title: "Turn 52", chats: 52 }, inspector: false });
        expect(json.stringifies).toBe(1);
        expect(store.setCalls).toBe(2);
      } finally {
        json.restore();
        resetHeaderStateForTests();
      }
    });
  });
});
