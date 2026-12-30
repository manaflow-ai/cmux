import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

type HarnessHealthListener = () => void;

const listeners = new Set<HarnessHealthListener>();
const channelName = "cmux-harness-health";
const storageKey = "cmux-harness-health-pulse";
let crossContextReady = false;
let channel: BroadcastChannel | undefined;
let unsubscribeVisibility: (() => void) | undefined;

function notifyLocalListeners() {
  for (const listener of Array.from(listeners)) listener();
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
  stopVisibilityWatch();
  teardownCrossContextListeners();
}

export function subscribeHarnessHealth(listener: HarnessHealthListener): () => void {
  listeners.add(listener);
  if (unsubscribeVisibility === undefined) {
    ensureCrossContextListeners();
    unsubscribeVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) teardownCrossContextListeners();
      else if (listeners.size > 0) ensureCrossContextListeners();
    });
  }
  return () => {
    listeners.delete(listener);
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
    channel.postMessage({ type: "changed" });
  } else {
    const scope = globalThis as typeof globalThis & { BroadcastChannel?: typeof BroadcastChannel };
    if (typeof scope.BroadcastChannel === "function") {
      const transient = new scope.BroadcastChannel(channelName);
      try {
        transient.postMessage({ type: "changed" });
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
