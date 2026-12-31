"use client";

import { useSyncExternalStore } from "react";

export type DevValues = {
  headerTx: number;
  cursorTop: number;
  cursorBlink: boolean;
  subtitleLh: number;
  downloadAbove: number;
  downloadBelow: number;
  featuresLh: number;
  featuresPt: number;
  featuresPb: number;
  communityGap: number;
  faqPt: number;
  docsPt: number;
};

export const devValueDefaults: DevValues = {
  headerTx: -4,
  cursorTop: 2.5,
  cursorBlink: true,
  subtitleLh: 1.5,
  downloadAbove: 21,
  downloadBelow: 16,
  featuresLh: 1.275,
  featuresPt: 12,
  featuresPb: 15,
  communityGap: 16,
  faqPt: 32,
  docsPt: 8,
};

let snapshot = { ...devValueDefaults };
const listeners = new Set<() => void>();

function getSnapshot() {
  return snapshot;
}

function getServerSnapshot() {
  return devValueDefaults;
}

export function getDevValuesSnapshot(): DevValues {
  return snapshot;
}

export function setDevValuesStore(patch: Partial<DevValues>) {
  snapshot = { ...snapshot, ...patch };
  listeners.forEach((listener) => listener());
}

function subscribe(cb: () => void) {
  listeners.add(cb);
  return () => {
    listeners.delete(cb);
  };
}

export function useDevValues(): DevValues {
  return useSyncExternalStore(subscribe, getSnapshot, getServerSnapshot);
}
