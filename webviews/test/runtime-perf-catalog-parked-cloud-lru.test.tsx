import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { keepCloudLanding } from "../src/agent-session/acpmux/autoWhereModel";
import { noteChatTheme, watchChatSnapshot } from "../src/agent-session/acpmux/chatSnapshot/live";
import {
  keepPromptTops,
  knownPromptTop,
  resetPromptTops,
} from "../src/agent-session/acpmux/conversation/transcriptHeights";
import { setFrameWatch } from "../src/agent-session/acpmux/flickerLog";
import { createNativeMenuKeys, nativeRowToolBindings } from "../src/agent-session/acpmux/header/nativeRowTools";
import { sessionCatalogKey } from "../src/agent-session/acpmux/modelCatalogHost";
import { markDocumentBecameChat } from "../src/agent-session/acpmux/newtab/bootHandoff";
import { DiffFontZoom } from "../src/diff-viewer/fontZoom";
import { keepMigrationLater } from "../src/pages/cloud/account";
import { clearCachedMachines, writeCachedMachines } from "../src/pages/cloud/machineCache";
import { writeDismissed } from "../src/pages/cloud/retention";
import { getLru, touchLru, weakJsonKey, writeStorageIfChanged } from "../src/ui/runtimeCache";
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
  resetPromptTops();
  if (origLocalStorage) Object.defineProperty(globalThis, "localStorage", origLocalStorage);
  else delete (globalThis as Record<string, unknown>).localStorage;
});

describe("runtimeCache primitives", () => {
  test("getLru and touchLru promote hits to most-recently-used order", () => {
    const map = new Map<string, number>([
      ["a", 1],
      ["b", 2],
      ["c", 3],
    ]);
    expect(getLru(map, "missing")).toBeUndefined();
    expect([...map.keys()]).toEqual(["a", "b", "c"]);
    expect(getLru(map, "a")).toBe(1);
    expect([...map.keys()]).toEqual(["b", "c", "a"]);
    expect(touchLru(map, "b", 20)).toBe(20);
    expect([...map.keys()]).toEqual(["c", "a", "b"]);
  });

  test("weakJsonKey memoizes JSON.stringify by object identity", () => {
    let serialized = 0;
    const payload = {
      toJSON() {
        serialized += 1;
        return { ok: true };
      },
    };
    const first = weakJsonKey(payload);
    const second = weakJsonKey(payload);
    expect(first).toBe('{"ok":true}');
    expect(second).toBe(first);
    expect(serialized).toBe(1);
  });

  test("writeStorageIfChanged skips identical writes and absent removes, and recovers after clear()", () => {
    const mock = makeCountingStorage();
    writeStorageIfChanged(mock.store, "k", null);
    expect(mock.removes).toBe(0);
    writeStorageIfChanged(mock.store, "k", "v1");
    writeStorageIfChanged(mock.store, "k", "v1");
    expect(mock.sets).toBe(1);
    mock.store.clear();
    writeStorageIfChanged(mock.store, "k", "v1");
    expect(mock.sets).toBe(2);
    writeStorageIfChanged(mock.store, "k", null);
    writeStorageIfChanged(mock.store, "k", null);
    expect(mock.removes).toBe(1);
  });
});

describe("sessionCatalogKey and nativeRowTools WeakMap-cached keys", () => {
  test("sessionCatalogKey distinguishes delimiter-bearing names and hits WeakMap cache for shared configOptions", () => {
    let serialized = 0;
    const opts = [
      {
        id: "mode",
        currentValue: "auto",
        toJSON() {
          serialized += 1;
          return { id: "mode", currentValue: "auto" };
        },
      },
    ];
    expect(sessionCatalogKey({ harness: "a,b", model: "c", configOptions: opts })).not.toBe(
      sessionCatalogKey({ harness: "a", model: "b,c", configOptions: opts }),
    );
    expect(sessionCatalogKey({ harness: undefined, model: "c" })).not.toBe(
      sessionCatalogKey({ harness: "", model: "c" }),
    );
    expect(sessionCatalogKey({ harness: "claude", model: "opus", configOptions: opts })).toBe(
      sessionCatalogKey({ harness: "claude", model: "opus", configOptions: opts }),
    );
    expect(serialized).toBe(1);
  });

  test("nativeRowToolBindings memoizes checkList serialization across renders for unchanged arrays", () => {
    let serialized = 0;
    const checkList = [
      {
        name: "ci",
        state: "passed" as const,
        toJSON() {
          serialized += 1;
          return { name: "ci", state: "passed" };
        },
      },
    ];
    const pr = {
      value: {
        number: 42,
        title: "Perf PR",
        url: "https://example.com/pr/42",
        state: "open" as const,
        checks: { passed: 1, total: 1, state: "passing" as const },
        checkList,
      },
      ops: {
        identity: "pr-42",
        messages: [],
      },
    };
    const menuKeys = createNativeMenuKeys();
    const first = nativeRowToolBindings([], undefined, { pullRequest: pr as never }, undefined, menuKeys);
    const second = nativeRowToolBindings([], undefined, { pullRequest: pr as never }, undefined, menuKeys);
    expect(first[0]?.tool.menu).toEqual(second[0]?.tool.menu);
    expect(serialized).toBe(1);
  });
});

describe("transcriptHeights LRU promotion and remove-skip", () => {
  test("knownPromptTop promotes accessed chat so it survives MAX_CHATS eviction", () => {
    const mock = makeCountingStorage();
    Object.defineProperty(globalThis, "localStorage", { value: mock.store, configurable: true, writable: true });
    resetPromptTops();
    expect(mock.removes).toBe(0);

    for (let i = 0; i < 8; i += 1) {
      keepPromptTops(`chat-${i}`, 600, [{ id: `row-${i}`, top: 100 + i }]);
    }
    // Reading chat-0 promotes it to MRU before chat-8 triggers eviction of the oldest (chat-1).
    expect(knownPromptTop("chat-0", 600, "row-0")).toBe(100);
    keepPromptTops("chat-8", 600, [{ id: "row-8", top: 108 }]);

    expect(knownPromptTop("chat-0", 600, "row-0")).toBe(100);
    expect(knownPromptTop("chat-1", 600, "row-1")).toBeUndefined();

    resetPromptTops();
    resetPromptTops();
    expect(mock.removes).toBe(1);
  });
});

describe("live storage write/remove-skip across diff-viewer, cloud, and acpmux", () => {
  test("DiffFontZoom skips redundant removeItem and setItem writes", () => {
    const mock = makeCountingStorage();
    const root = { style: { setProperty() {} } };
    const zoom = new DiffFontZoom(root, mock.store, () => 1);
    zoom.run("zoomReset");
    expect(mock.removes).toBe(0);
    zoom.run("zoomIn");
    expect(mock.sets).toBe(1);
    zoom.run("zoomReset");
    expect(mock.removes).toBe(1);
    zoom.run("zoomReset");
    expect(mock.removes).toBe(1);
  });

  test("cloud account, machineCache, and retention skip unchanged writes and recover after clear()", () => {
    const mock = makeCountingStorage();
    keepMigrationLater("acct-1", mock.store);
    keepMigrationLater("acct-1", mock.store);
    expect(mock.sets).toBe(1);
    mock.store.clear();
    keepMigrationLater("acct-1", mock.store);
    expect(mock.sets).toBe(2);

    const sample = {
      team: "t1",
      user: "u1",
      machines: [{ id: "m1", name: "dev", state: "running" }] as never[],
      revision: 1,
    };
    writeCachedMachines(mock.store, sample);
    writeCachedMachines(mock.store, sample);
    expect(mock.sets).toBe(3);
    clearCachedMachines(mock.store);
    clearCachedMachines(mock.store);
    expect(mock.removes).toBe(1);

    const dismissed = new Set(["m1"]);
    writeDismissed(dismissed, mock.store);
    writeDismissed(dismissed, mock.store);
    expect(mock.sets).toBe(4);
  });

  test("bootHandoff, autoWhereModel, and flickerLog skip identical writes and absent removes", () => {
    const mock = makeCountingStorage();
    Object.defineProperty(globalThis, "localStorage", { value: mock.store, configurable: true, writable: true });
    keepCloudLanding({ went: "cloud", code: "ok" }, "k1", 1_000);
    keepCloudLanding({ went: "cloud", code: "ok" }, "k1", 1_000);
    expect(mock.sets).toBe(1);

    const fakeWin = { sessionStorage: mock.store, localStorage: mock.store } as unknown as Window;
    markDocumentBecameChat(fakeWin);
    markDocumentBecameChat(fakeWin);
    expect(mock.sets).toBe(2);

    setFrameWatch(false, fakeWin);
    expect(mock.removes).toBe(0);
    setFrameWatch(true, fakeWin);
    setFrameWatch(true, fakeWin);
    expect(mock.sets).toBe(3);
    setFrameWatch(false, fakeWin);
    setFrameWatch(false, fakeWin);
    expect(mock.removes).toBe(1);
  });
});

describe("parked-tab visibility awareness", () => {
  test("watchChatSnapshot flushes snapshot when data-cmux-page-hidden is set on parked tab", async () => {
    noteChatTheme("light");
    const dom = new JSDOM('<!doctype html><html><body><div id="root"><p>Reply 1</p></div></body></html>', {
      url: "http://localhost/",
    });
    const writes: Record<string, unknown>[] = [];
    let onWrite!: () => void;
    const written = new Promise<void>((resolve) => {
      onWrite = resolve;
    });
    const stop = watchChatSnapshot(
      "chat-parked",
      async (params) => {
        writes.push(params);
        onWrite();
        return { kept: true };
      },
      dom.window.document,
    );
    try {
      dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
      await written;
      expect(writes.length).toBe(1);
    } finally {
      stop();
      dom.window.close();
    }
  });
});
