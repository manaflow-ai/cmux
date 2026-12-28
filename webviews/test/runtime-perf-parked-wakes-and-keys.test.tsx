import { afterAll, expect, test } from "bun:test";
import { installDom } from "../src/pages/settings/testDom";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";
import {
  addSessionListHost,
  listenForSessionList,
  removeSessionListHost,
  resetSessionListReceiver,
} from "../src/agent-session/acpmux/session-list/receiver";
import type { SessionListHost } from "../src/agent-session/acpmux/session-list/host";
import { watchCloudChatShow } from "../src/agent-session/acpmux/cloudStartOpened";
import { watchCloudV2Setup } from "../src/agent-session/acpmux/cloudV2SetupWatch";
import { emptySnapshot, saveSnapshot } from "../src/agent-session/acpmux/snapshotCache";

const restore = installDom();
afterAll(() => {
  resetSessionListReceiver();
  return restore();
});

const flushMicrotasks = async () => {
  for (let i = 0; i < 8; i += 1) await Promise.resolve();
};

test("session-list receiver notifies hosts on data-cmux-page-hidden toggles while visibilityState stays visible", async () => {
  resetSessionListReceiver();
  const seen: boolean[] = [];
  const host = {
    store: { apply: () => [], commit: () => {} },
    visible: (shown: boolean) => {
      seen.push(shown);
    },
  } as unknown as SessionListHost;

  addSessionListHost(host, async () => {});
  listenForSessionList();

  document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
  await flushMicrotasks();
  expect(seen).toEqual([false]);

  document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
  await flushMicrotasks();
  expect(seen).toEqual([false, true]);

  removeSessionListHost(host);
  resetSessionListReceiver();
});

test("watchCloudChatShow disarms timeout when parked (data-cmux-page-hidden) and re-arms on unpark", async () => {
  let scheduled: (() => void) | undefined;
  let cancels = 0;
  let fired: string[] = [];
  const schedule = (run: () => void) => {
    scheduled = run;
    return () => {
      cancels += 1;
      if (scheduled === run) scheduled = undefined;
    };
  };

  document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
  const stop = watchCloudChatShow(
    {
      key: "start-1",
      task: "machine",
      state: "starting",
      opened: true,
      advancedAt: 1000,
    },
    (key) => fired.push(key),
    60_000,
    schedule,
    1000,
  );
  // Parked on mount -> no timeout armed.
  expect(scheduled).toBeUndefined();

  // Unparking arms the timeout immediately.
  document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
  await flushMicrotasks();
  expect(scheduled).toBeDefined();

  // Re-parking disarms the pending timeout.
  document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
  await flushMicrotasks();
  expect(cancels).toBeGreaterThanOrEqual(1);
  expect(scheduled).toBeUndefined();

  // Unparking again re-arms and fires when the timer elapses while visible.
  document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
  await flushMicrotasks();
  scheduled?.();
  expect(fired).toEqual(["start-1"]);

  stop();
});

test("watchCloudV2Setup skips window focus checks while parked and checks on unpark", async () => {
  let reads = 0;
  const stop = watchCloudV2Setup("claude", {
    read: async () => {
      reads += 1;
      return { families: { claude: false } };
    },
    connected: () => {},
    every: () => () => {},
  });
  await flushMicrotasks();
  expect(reads).toBe(1);

  document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
  await flushMicrotasks();
  window.dispatchEvent(new window.Event("focus"));
  await flushMicrotasks();
  expect(reads).toBe(1);

  document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
  await flushMicrotasks();
  expect(reads).toBe(2);

  stop();
});

test("saveSnapshot flushes immediately to sessionStorage when data-cmux-page-hidden is set", async () => {
  const prevDescriptor = Object.getOwnPropertyDescriptor(globalThis, "sessionStorage");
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
  Object.defineProperty(globalThis, "sessionStorage", { value: storage, configurable: true, writable: true });

  try {
    document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    saveSnapshot(emptySnapshot(), "park-test");
    expect(backing.size).toBe(0);

    document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
    await flushMicrotasks();
    expect(backing.size).toBeGreaterThan(0);
  } finally {
    document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    if (prevDescriptor) Object.defineProperty(globalThis, "sessionStorage", prevDescriptor);
    else Reflect.deleteProperty(globalThis, "sessionStorage");
  }
});
