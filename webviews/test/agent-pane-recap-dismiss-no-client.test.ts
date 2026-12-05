// l10n-allow-file: test fixture recap text, not shipped UI.
// A recap's × with no live client: a sleeping Cloud chat is drawn from its saved snapshot and its
// page has no `cmuxAcpmuxActions`, so the × used to do nothing. It now remembers the recap on this
// device itself and tells the transcript, whose oneRecap pass drops the row (App.tsx).
import { afterEach, beforeEach, expect, test } from "bun:test";
import { oneRecap } from "../src/agent-session/acpmux/conversation/oneRecap";
import { dismissedRecapKeys, subscribeRecapDismissed } from "../src/agent-session/acpmux/conversation/recapDismissed";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { dismissRecap } from "../src/agent-session/acpmux/rows/rowActions";

const realStorage = Object.getOwnPropertyDescriptor(globalThis, "localStorage");
const realWindow = Object.getOwnPropertyDescriptor(globalThis, "window");
beforeEach(() => {
  const items = new Map<string, string>();
  Object.defineProperty(globalThis, "localStorage", {
    configurable: true,
    value: {
      getItem: (key: string) => items.get(key) ?? null,
      setItem: (key: string, value: string) => void items.set(key, value),
      removeItem: (key: string) => void items.delete(key),
    },
  });
  // A page whose client is gone (paneSnapshot.ts deletes the actions on a lost client).
  Object.defineProperty(globalThis, "window", { configurable: true, value: {} });
});
afterEach(() => {
  if (realStorage) Object.defineProperty(globalThis, "localStorage", realStorage);
  else delete (globalThis as { localStorage?: unknown }).localStorage;
  if (realWindow) Object.defineProperty(globalThis, "window", realWindow);
  else delete (globalThis as { window?: unknown }).window;
});

const CHAT = "0190a000-0000-7000-8000-0000000000f1";
const rows: AcpmuxRow[] = [
  { id: "msg-1", version: 1, at: 1000, kind: "assistant", text: "3 + 3 = 6" } as AcpmuxRow,
  {
    id: "recap-2",
    version: 1,
    at: 2000,
    kind: "recap",
    recap: { key: `${CHAT}:2`, text: "You asked. Next: pick one." },
  },
];

test("the × with no client remembers the recap, tells the transcript, and oneRecap drops its row", () => {
  let told = 0;
  const stop = subscribeRecapDismissed(() => void told++);
  const before = dismissedRecapKeys();
  expect(oneRecap(rows, () => before).map((row) => row.id)).toEqual(["msg-1", "recap-2"]);

  dismissRecap("recap-2", `${CHAT}:2`);
  stop();

  expect(told).toBe(1);
  const after = dismissedRecapKeys();
  // A new list, the same object until it changes again (a useSyncExternalStore snapshot).
  expect(after).not.toBe(before);
  expect(dismissedRecapKeys()).toBe(after);
  expect(oneRecap(rows, () => after).map((row) => row.id)).toEqual(["msg-1"]);
});

test("with a client the × still reaches it, once remembered", () => {
  const calls: unknown[] = [];
  (globalThis as { window: { cmuxAcpmuxActions?: unknown } }).window.cmuxAcpmuxActions = {
    "chat.recap.dismiss": (params: unknown) => {
      calls.push({ params, remembered: dismissedRecapKeys().includes(`${CHAT}:2`) });
      return Promise.resolve();
    },
  };
  dismissRecap("recap-2", `${CHAT}:2`);
  expect(calls).toEqual([{ params: { rowId: "recap-2", key: `${CHAT}:2` }, remembered: true }]);
});

test("storage that refuses the write still hides the recap on this page", () => {
  Object.defineProperty(globalThis, "localStorage", {
    configurable: true,
    value: {
      getItem: () => null,
      setItem: () => {
        throw new Error("QuotaExceededError");
      },
      removeItem: () => {},
    },
  });
  dismissRecap("recap-2", `${CHAT}:2`);
  const keys = dismissedRecapKeys();
  expect(oneRecap(rows, () => keys).map((row) => row.id)).toEqual(["msg-1"]);
});
