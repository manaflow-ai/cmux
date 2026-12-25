type HarnessHealthListener = () => void;

const listeners = new Set<HarnessHealthListener>();
const channelName = "cmux-harness-health";
const storageKey = "cmux-harness-health-pulse";
let crossContextReady = false;
let channel: BroadcastChannel | undefined;

function notifyLocalListeners() {
  for (const listener of [...listeners]) listener();
}

function ensureCrossContextListeners() {
  if (crossContextReady) return;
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

/// Takes down the cross-context listeners and every subscriber (tests: the leak detector fails a file
/// that leaves its "storage" listener on globalThis). The next subscribe or notify sets them up again.
export function resetHarnessHealthForTests() {
  listeners.clear();
  channel?.close();
  channel = undefined;
  if (crossContextReady) globalThis.removeEventListener?.("storage", onStorage as EventListener);
  crossContextReady = false;
}

export function subscribeHarnessHealth(listener: HarnessHealthListener): () => void {
  ensureCrossContextListeners();
  listeners.add(listener);
  return () => listeners.delete(listener);
}

/// Announces a successful harness update to every open chat, including chats in another webview.
export function notifyHarnessHealthChanged() {
  ensureCrossContextListeners();
  notifyLocalListeners();
  channel?.postMessage({ type: "changed" });
  try {
    globalThis.localStorage?.setItem(storageKey, String(Date.now()));
  } catch {
    // Storage can be unavailable in private or embedded contexts. Same-document listeners still run.
  }
}
