import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

type HarnessHealthListener = () => void;

const listeners = new Set<HarnessHealthListener>();
let listenersSnapshot: HarnessHealthListener[] | null = null;
const channelName = "cmux-harness-health";
const storageKey = "cmux-harness-health-pulse";
const CHANGED_MESSAGE = { type: "changed" } as const;
let crossContextReady = false;
let channel: BroadcastChannel | undefined;
let unsubscribeVisibility: (() => void) | undefined;

function notifyLocalListeners() {
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    listeners.values().next().value!();
    return;
  }
  let snapshot = listenersSnapshot;
  if (snapshot === null) {
    snapshot = Array.from(listeners);
    listenersSnapshot = snapshot;
  }
  for (let i = 0; i < snapshot.length; i += 1) {
    const listener = snapshot[i]!;
    if (listeners.has(listener)) listener();
  }
}

function ensureCrossContextListeners() {
  if (crossContextReady || isPageHidden()) return;
  crossContextReady = true;
  const scope = globalThis as typeof globalThis & {
    BroadcastChannel?: typeof BroadcastChannel;
    addEventListener?: typeof globalThis.addEventListener;
  };
  if (typeof scope.BroadcastChannel === "function") {
    channel = new scope.BroadcastChannel(channelName);
    channel.addEventListener("message", (event) => {
      if ((event.data as { type?: unknown } | undefined)?.type === "changed") notifyLocalListeners();
    });
  }
  scope.addEventListener?.("storage", onStorage);
}

function onStorage(event: StorageEvent) {
  if (event.key === storageKey) notifyLocalListeners();
}

function teardownCrossContextListeners() {
  channel?.close();
  channel = undefined;
  if (crossContextReady) globalThis.removeEventListener?.("storage", onStorage as EventListener);
  crossContextReady = false;
}

function stopVisibilityWatch() {
  unsubscribeVisibility?.();
  unsubscribeVisibility = undefined;
}

/// Takes down the cross-context listeners and every subscriber (tests: the leak detector fails a file
/// that leaves its "storage" listener on globalThis). The next subscribe or notify sets them up again.
export function resetHarnessHealthForTests() {
  listeners.clear();
  listenersSnapshot = null;
  stopVisibilityWatch();
  teardownCrossContextListeners();
}

export function subscribeHarnessHealth(listener: HarnessHealthListener): () => void {
  listeners.add(listener);
  listenersSnapshot = null;
  if (unsubscribeVisibility === undefined) {
    ensureCrossContextListeners();
    unsubscribeVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) teardownCrossContextListeners();
      else if (listeners.size > 0) ensureCrossContextListeners();
    });
  }
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
    if (listeners.size === 0) {
      stopVisibilityWatch();
      teardownCrossContextListeners();
    }
  };
}

/// Announces a successful harness update to every open chat, including chats in another webview.
export function notifyHarnessHealthChanged() {
  notifyLocalListeners();
  if (channel) {
    channel.postMessage(CHANGED_MESSAGE);
  } else {
    const scope = globalThis as typeof globalThis & { BroadcastChannel?: typeof BroadcastChannel };
    if (typeof scope.BroadcastChannel === "function") {
      const transient = new scope.BroadcastChannel(channelName);
      try {
        transient.postMessage(CHANGED_MESSAGE);
      } finally {
        transient.close();
      }
    }
  }
  try {
    globalThis.localStorage?.setItem(storageKey, String(Date.now()));
  } catch {
    // Storage can be unavailable in private or embedded contexts. Same-document listeners still run.
  }
}
