import { afterAll, expect, test } from "bun:test";
import { installDom } from "../src/pages/settings/testDom";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";
import {
  createTwoGenCache,
  trimConversationCachesForHidden,
} from "../src/agent-session/acpmux/conversation/hiddenStringCache";
import { cmuxLinkTarget } from "../src/agent-session/acpmux/conversation/cmuxLinks";
import { messagePreview } from "../src/agent-session/acpmux/conversation/incomingMessage";
import { toolResult } from "../src/agent-session/acpmux/conversation/toolResult";
import {
  CHAT_STORE_KEY_FOR_TESTS,
  encodeChatStoreForTests,
  reloadChatStoreForTests,
  sharedSessions,
  subscribeChatStoreForTests,
} from "../src/agent-session/acpmux/newtab/chatStore";

const restore = installDom();
afterAll(() => {
  document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
  return restore();
});

const flushMicrotasks = async () => {
  for (let i = 0; i < 8; i += 1) await Promise.resolve();
};

test("createTwoGenCache handles gen rotation, maxKeyLen, negative null hits, and trimConversationCachesForHidden", () => {
  const cache = createTwoGenCache<string | null>(2, 16);
  cache.set("a", "1");
  cache.set("b", null);
  expect(cache.get("a")).toBe("1");
  expect(cache.get("b")).toBeNull();
  expect(cache.get("missing")).toBeUndefined();

  // Oversized key is not cached.
  cache.set("0123456789abcdefX", "too-long");
  expect(cache.get("0123456789abcdefX")).toBeUndefined();

  // Inserting past genLimit rotates curr -> prev and promotes prev hits cleanly.
  cache.set("c", "3");
  expect(cache.get("a")).toBe("1");
  expect(cache.get("b")).toBeNull();

  // Populate real conversation caches and verify hidden trim releases them.
  expect(cmuxLinkTarget("cmux://workspace/ws_0123456789abcdef0123456789abcdef")).toBeDefined();
  expect(cmuxLinkTarget("https://example.com/not-cmux")).toBeUndefined();
  expect(messagePreview("# Heading\nBody line")).toBe("Heading");
  expect(toolResult("# Title\n\n- item")).toBeDefined();

  const dropped = trimConversationCachesForHidden();
  expect(dropped).toBeGreaterThanOrEqual(4);
  expect(cache.get("a")).toBeUndefined();
  expect(trimConversationCachesForHidden()).toBe(0);
});

test("newtab chatStore defers storage event parsing while parked (data-cmux-page-hidden) and materializes on unpark", async () => {
  const prevDescriptor = Object.getOwnPropertyDescriptor(globalThis, "localStorage");
  const prevWindowDescriptor = Object.getOwnPropertyDescriptor(window, "localStorage");
  const backing = new Map<string, string>();
  const storage: Storage = {
    get length() {
      return backing.size;
    },
    clear() {
      backing.clear();
    },
    getItem(key: string) {
      return backing.get(key) ?? null;
    },
    key(index: number) {
      return [...backing.keys()][index] ?? null;
    },
    removeItem(key: string) {
      backing.delete(key);
    },
    setItem(key: string, value: string) {
      backing.set(key, String(value));
    },
  };
  Object.defineProperty(globalThis, "localStorage", { value: storage, configurable: true, writable: true });
  Object.defineProperty(window, "localStorage", { value: storage, configurable: true, writable: true });

  let notifications = 0;
  let unsubscribe = () => {};
  try {
    document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    reloadChatStoreForTests();
    unsubscribe = subscribeChatStoreForTests(() => {
      notifications += 1;
    });

    // Park the New Tab page while visibilityState stays "visible".
    document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
    await flushMicrotasks();

    const payload = encodeChatStoreForTests([{ sessionId: "s-parked", title: "Parked update", updatedAt: 2000 }], 2000);
    backing.set(CHAT_STORE_KEY_FOR_TESTS, payload);
    const ev = new window.Event("storage") as StorageEvent;
    Object.defineProperty(ev, "key", { value: CHAT_STORE_KEY_FOR_TESTS });
    Object.defineProperty(ev, "newValue", { value: payload });
    window.dispatchEvent(ev);
    await flushMicrotasks();

    // While parked, storage update is held unparsed with zero React notifications.
    expect(notifications).toBe(0);

    // Unparking materializes the held list and notifies subscribers immediately.
    document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    await flushMicrotasks();
    expect(notifications).toBe(1);
    expect(sharedSessions([]).map((s) => s.sessionId)).toEqual(["s-parked"]);
  } finally {
    unsubscribe();
    document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    reloadChatStoreForTests();
    if (prevDescriptor) Object.defineProperty(globalThis, "localStorage", prevDescriptor);
    else Reflect.deleteProperty(globalThis, "localStorage");
    if (prevWindowDescriptor) Object.defineProperty(window, "localStorage", prevWindowDescriptor);
    else Reflect.deleteProperty(window, "localStorage");
  }
});
