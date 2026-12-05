// The permission mode a new chat starts in, kept in two buckets like the agent and model (cmux#57157;
// Austin, 2026-11-28: "the composer settings for cloud+autocloud must persist from previous
// cloud+autocloud and the same thing for this mac ... two categories two states"). Every path that
// opens a new chat (a new workspace, a new tab, either split, the palette, the CLI) opens a page, often a
// warm spare one that loaded before the pick: each reads the bucket from the store every page shares, and
// an open page hears a pick made on another one.
import { afterEach, beforeAll, expect, test } from "bun:test";

const store = new Map<string, string>();
let refuse = false;
const storageListeners = new Set<(event: { key: string | null }) => void>();
beforeAll(() => {
  const scope = globalThis as Record<string, unknown>;
  scope.localStorage = {
    getItem: (key: string) => store.get(key) ?? null,
    setItem: (key: string, value: string) => {
      if (refuse) throw new Error("QuotaExceededError");
      store.set(key, value);
    },
    removeItem: (key: string) => void store.delete(key),
    clear: () => store.clear(),
  };
  scope.addEventListener = (type: string, listener: (event: { key: string | null }) => void) => {
    if (type === "storage") storageListeners.add(listener);
  };
  scope.removeEventListener = (type: string, listener: (event: { key: string | null }) => void) => {
    if (type === "storage") storageListeners.delete(listener);
  };
});

const modes = () => import("../src/agent-session/acpmux/newChatMode");
const cloud = () => import("../src/agent-session/acpmux/cloudModePick");
const chips = () => import("../src/agent-session/acpmux/pane/modeBucket");

/// Another page writing the store: the browser tells this page with a `storage` event.
function otherPageWrites(key: string, value: string) {
  store.set(key, value);
  for (const listener of storageListeners) listener({ key });
}

afterEach(async () => {
  refuse = false;
  (await cloud()).clearCloudModePick();
  (await modes()).resetNewChatModesForTests();
  store.clear();
});

test("This Mac and Cloud keep their own last mode, per agent", async () => {
  const { newChatModeFor, rememberNewChatMode } = await modes();
  rememberNewChatMode("local", "claude", "bypassPermissions");
  rememberNewChatMode("cloud", "claude", "auto");
  rememberNewChatMode("local", "codex", "read-only");
  expect(newChatModeFor("local", "claude")).toBe("bypassPermissions");
  expect(newChatModeFor("cloud", "claude")).toBe("auto");
  expect(newChatModeFor("local", "codex")).toBe("read-only");
  expect(newChatModeFor("cloud", "codex")).toBeUndefined();
  // A later pick in one bucket leaves the other's alone.
  rememberNewChatMode("local", "claude", "default");
  expect(newChatModeFor("local", "claude")).toBe("default");
  expect(newChatModeFor("cloud", "claude")).toBe("auto");
});

test("a Cloud mode pick on one page is the next page's Cloud start mode (new workspace, tab, split)", async () => {
  const { cloudStartModePick, clearCloudModePick, holdCloudModePick } = await cloud();
  holdCloudModePick("claude", "bypassPermissions");
  expect(cloudStartModePick("claude")).toEqual({ mode: "bypassPermissions" });
  // The next page holds nothing of its own (a spare page another tab adopts drops this page's pick).
  clearCloudModePick();
  expect(cloudStartModePick("claude")).toEqual({ mode: "bypassPermissions" });
  // Another agent was never picked into a mode: the machine decides.
  expect(cloudStartModePick("codex")).toEqual({});
});

test("a page's own Cloud pick wins over the bucket until it drops it", async () => {
  const { cloudModePickFor, holdCloudModePick } = await cloud();
  const { rememberNewChatMode } = await modes();
  holdCloudModePick("claude", "auto");
  rememberNewChatMode("cloud", "claude", "plan");
  expect(cloudModePickFor({ harness: "claude", mode: "auto" }, "claude")).toBe("auto");
  expect(cloudModePickFor(undefined, "claude")).toBe("plan");
});

test("an already-open page ignores another tab's write until spare adoption refreshes it", async () => {
  const { newChatModeFor, refreshNewChatModesForAdoption, subscribeNewChatModes } = await modes();
  let heard = 0;
  const stop = subscribeNewChatModes(() => (heard += 1));
  otherPageWrites("cmux.agentPane.newChatMode.v1", JSON.stringify({ local: { claude: "bypassPermissions" } }));
  expect(heard).toBe(0);
  // A fresh read (a newly opened page) sees the other tab's pick immediately.
  expect(newChatModeFor("local", "claude")).toBe("bypassPermissions");
  // Adopting a parked spare refreshes its subscribers from storage.
  refreshNewChatModesForAdoption();
  expect(heard).toBe(1);
  // Another key is still ignored.
  otherPageWrites("cmux.acpmux.lastPick", "{}");
  expect(heard).toBe(1);
  stop();
  expect(storageListeners.size).toBe(0);
});

test("a refused store still keeps the pick on this page", async () => {
  const { newChatModeFor, rememberNewChatMode } = await modes();
  refuse = true;
  rememberNewChatMode("local", "claude", "bypassPermissions");
  expect(newChatModeFor("local", "claude")).toBe("bypassPermissions");
});

test("an unreadable value is as if nothing was picked", async () => {
  const { newChatModeFor } = await modes();
  store.set("cmux.agentPane.newChatMode.v1", "{not json");
  expect(newChatModeFor("local", "claude")).toBeUndefined();
  store.set("cmux.agentPane.newChatMode.v1", JSON.stringify({ local: { claude: 7 }, cloud: [] }));
  expect(newChatModeFor("local", "claude")).toBeUndefined();
});

test("a mode the agent refused stops being asked for", async () => {
  const { forgetNewChatMode, newChatModeFor, rememberNewChatMode } = await modes();
  rememberNewChatMode("local", "claude", "bypassPermissions");
  forgetNewChatMode("local", "claude", "auto");
  expect(newChatModeFor("local", "claude")).toBe("bypassPermissions");
  forgetNewChatMode("local", "claude", "bypassPermissions");
  expect(newChatModeFor("local", "claude")).toBeUndefined();
});

test("Auto and Cloud chats pick into Cloud's bucket, this Mac's chats into This Mac's, another machine's into none", async () => {
  const { modeBucket } = await chips();
  const base = { sessions: [], catalog: [] } as never as Parameters<typeof modeBucket>[0];
  expect(modeBucket({ ...base, startsOnCloud: true })).toBe("cloud");
  expect(modeBucket({ ...base, cloudPicker: true })).toBe("cloud");
  expect(modeBucket({ ...base, summary: { hostKind: "cloud" } } as never)).toBe("cloud");
  expect(modeBucket(base)).toBe("local");
  expect(modeBucket({ ...base, summary: { peer: "studio" } } as never)).toBeUndefined();
  expect(modeBucket({ ...base, origin: "remote" } as never)).toBeUndefined();
});
