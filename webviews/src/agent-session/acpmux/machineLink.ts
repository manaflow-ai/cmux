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
  /// The person disconnected this machine (an SSH host whose Disconnect stands): `detail` names it and its Connect.
  personDisconnected?: true;
};

let current: MachineLink | null = null;
const listeners = new Set<() => void>();

export function setMachineLink(value: unknown): void {
  const next = readMachineLink(value);
  if (
    next?.machine === current?.machine &&
    next?.link === current?.link &&
    next?.words === current?.words &&
    next?.status === current?.status &&
    next?.detail === current?.detail &&
    next?.retryAt === current?.retryAt &&
    next?.personDisconnected === current?.personDisconnected
  )
    return;
  current = next;
  for (const listener of listeners) listener();
}

export function readMachineLink(value: unknown): MachineLink | null {
  if (!value || typeof value !== "object") return null;
  const raw = value as Record<string, unknown>;
  if (typeof raw.machine !== "string" || typeof raw.link !== "string" || typeof raw.words !== "string") return null;
  const status = typeof raw.status === "string" && raw.status ? raw.status : undefined;
  const detail = typeof raw.detail === "string" && raw.detail ? raw.detail : undefined;
  const retryAt = typeof raw.retryAt === "number" && Number.isFinite(raw.retryAt) ? raw.retryAt : undefined;
  return {
    machine: raw.machine,
    link: raw.link,
    words: raw.words,
    ...(status ? { status } : {}),
    ...(detail ? { detail } : {}),
    ...(retryAt !== undefined ? { retryAt } : {}),
    ...(raw.personDisconnected === true ? { personDisconnected: true as const } : {}),
  };
}

export function machineLink(): MachineLink | null {
  return current;
}

function subscribe(listener: () => void) {
  listeners.add(listener);
  return () => void listeners.delete(listener);
}

/// The app's link word for this pane's machine, live: the pane rests on a paused Cloud machine (cloudSleep.ts).
export function useMachineLink(): MachineLink | null {
  return useSyncExternalStore(subscribe, machineLink, machineLink);
}
