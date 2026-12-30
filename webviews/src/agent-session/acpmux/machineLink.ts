import { useSyncExternalStore } from "react";

/// `status` is the app's machine status under the link word (`SidebarMachine.Status`: `failed`,
/// `disconnected`, `resuming`, …) and `detail` why its link ended, when the app says them (cmux#74023).
/// `retryAt` (epoch ms) is when the app connects an ended link again on its own.
export type MachineLink = {
  machine: string;
  link: string;
  words: string;
  status?: string;
  detail?: string;
  retryAt?: number;
};

let current: MachineLink | null = null;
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
  if (listenersSnapshot === null) {
    listenersSnapshot = Array.from(listeners);
  }
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
}

export function setMachineLink(value: unknown): void {
  const next = readMachineLink(value);
  if (
    next?.machine === current?.machine &&
    next?.link === current?.link &&
    next?.words === current?.words &&
    next?.status === current?.status &&
    next?.detail === current?.detail &&
    next?.retryAt === current?.retryAt
  )
    return;
  current = next;
  notifyListeners();
}

export function readMachineLink(value: unknown): MachineLink | null {
  if (!value || typeof value !== "object") return null;
  const raw = value as Record<string, unknown>;
  if (typeof raw.machine !== "string" || typeof raw.link !== "string" || typeof raw.words !== "string") return null;
  const parsed: MachineLink = {
    machine: raw.machine,
    link: raw.link,
    words: raw.words,
  };
  if (typeof raw.status === "string" && raw.status) parsed.status = raw.status;
  if (typeof raw.detail === "string" && raw.detail) parsed.detail = raw.detail;
  if (typeof raw.retryAt === "number" && Number.isFinite(raw.retryAt)) parsed.retryAt = raw.retryAt;
  return parsed;
}

export function machineLink(): MachineLink | null {
  return current;
}

function subscribe(listener: () => void) {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

/// The app's link word for this pane's machine, live: the pane rests on a paused Cloud machine (cloudSleep.ts).
export function useMachineLink(): MachineLink | null {
  return useSyncExternalStore(subscribe, machineLink, machineLink);
}
