"use client";

import dynamic from "next/dynamic";

type WaitlistDialogModule = typeof import("./waitlist-dialog");

// Strictly bounded O(1) singleton module-promise slot (cleared on failure for retry).
let waitlistDialogPromise: Promise<WaitlistDialogModule> | null = null;

export function preloadWaitlistDialog(): Promise<WaitlistDialogModule> {
  if (!waitlistDialogPromise) {
    waitlistDialogPromise = import("./waitlist-dialog").catch((error: unknown) => {
      waitlistDialogPromise = null;
      throw error;
    });
  }
  return waitlistDialogPromise;
}

export function hasPreloadedWaitlistDialog(): boolean {
  return waitlistDialogPromise !== null;
}

export const LazyWaitlistDialog = dynamic(
  () => preloadWaitlistDialog().then((mod) => mod.WaitlistDialog),
  { ssr: false },
);
