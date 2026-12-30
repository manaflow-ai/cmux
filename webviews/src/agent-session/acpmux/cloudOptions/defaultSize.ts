// The default machine size of a new Cloud chat (https://github.com/manaflow-ai/cmux/issues/76080): the size the
// composer's Cloud options tag "Default" on its own row, applied by the app when the chat picks none. It is Settings >
// Machines > Default Machine Size (`cloud.defaultMachineSize`), which `cloudMachine.list` names as `defaultSize`;
// `auto` starts at the warm spare's 2 CPU / 4 GB. An older app says none: Auto's.
import { useSyncExternalStore } from "react";
import { isCloudSize, type CloudSize } from "../cloudPlans";

/// `cloud.defaultMachineSize` `auto`: the warm spare's shape (CloudSizeMatrixTests `start`).
const AUTO_SIZE: CloudSize = "sm";

let hostDefault: CloudSize = AUTO_SIZE;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

function notifyListeners(): void {
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    for (const listener of listeners) {
      listener();
      return;
    }
  }
  if (listenersSnapshot === null) listenersSnapshot = Array.from(listeners);
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
}

/// The app's default size as a `cloudMachine.list` reply names it; undefined when it names none (an older app).
export function cloudDefaultSizeFromReply(reply: unknown): CloudSize | undefined {
  const raw = (reply as { defaultSize?: unknown } | null | undefined)?.defaultSize;
  if (raw === "auto") return AUTO_SIZE;
  return isCloudSize(raw) ? raw : undefined;
}

/// Publishes the app's default from a list reply (cloudMachines.ts); none: Auto's.
export function publishHostDefaultSize(size: CloudSize | undefined): void {
  const next = size ?? AUTO_SIZE;
  if (next === hostDefault) return;
  hostDefault = next;
  notifyListeners();
}

/// The default size a new Cloud chat starts with when it picks none.
export function defaultCloudSize(): CloudSize {
  return hostDefault;
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

/// ``defaultCloudSize`` as a hook: drawn again when Settings' default changes.
export function useDefaultCloudSize(): CloudSize {
  return useSyncExternalStore(subscribe, defaultCloudSize, defaultCloudSize);
}

/// Tests: the app's default Auto's again.
export function resetCloudDefaultSizeForTest(): void {
  publishHostDefaultSize(undefined);
}
