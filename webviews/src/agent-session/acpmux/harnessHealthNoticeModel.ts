import { createContext, useContext } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

const EMPTY_SKIPPED: Record<string, string> = Object.freeze({});
let cachedSkipped: { raw: string | null; parsed: Record<string, string> } | undefined;

export function skipped(): Record<string, string> {
  try {
    const raw = globalThis.localStorage?.getItem(SKIPPED) ?? null;
    if (cachedSkipped && cachedSkipped.raw === raw) return cachedSkipped.parsed;
    const value: unknown = raw ? JSON.parse(raw) : EMPTY_SKIPPED;
    const parsed =
      value && typeof value === "object" && !Array.isArray(value)
        ? Object.freeze(value as Record<string, string>)
        : EMPTY_SKIPPED;
    cachedSkipped = { raw, parsed };
    return parsed;
  } catch {
    return EMPTY_SKIPPED;
  }
}

/// One row of acpmux's `_acpmux/harness/health` (cx-ny85), as the host hands it to the pane
/// (`harness.health`).
export type HarnessHealth = {
  id: string;
  /// Where acpmux found the program, and the npm package or Homebrew formula behind it: two
  /// profiles with the same are one install (harnessInstalls.ts).
  path?: string | null;
  package?: string | null;
  version?: string | null;
  latest?: string | null;
  outdated?: boolean;
  /// Only from evidence (a profile's check, or a probe's sign-in error); `expired`: a credential the
  /// check or probe said expired.
  auth?: "signedIn" | "signedOut" | "expired" | "unknown";
  /// The command that signs it in.
  login?: string | null;
  /// How to update it; `elevated`: it needs sudo, so the pane never offers it.
  update?: { command: string; elevated: boolean } | null;
  /// acpmux's one detection verdict (harness_health/verdict.rs): what the picker, the Harnesses page,
  /// Settings and onboarding all show. Absent from an acpmux that predates it.
  verdict?: HarnessVerdict;
};

export type HarnessVerdict = "missing" | "installed-signed-out" | "needs-update" | "ready";

/// Whether a harness is on this Mac: acpmux's verdict once it answered, else the catalog's word (Leo
/// 2026-12-08: "Install" showed for Claude and Codex though both were installed).
export const installedHere = (catalogInstalled: boolean | undefined, row: HarnessHealth | undefined): boolean =>
  row?.verdict ? row.verdict !== "missing" : !!catalogInstalled;

/// Whether a health row's sign-in needs the person to log in: signed out, or its credential expired.
export const needsLogin = (auth: HarnessHealth["auth"]): boolean => auth === "signedOut" || auth === "expired";

/// An unknown auth state can be normal for a launcher, but cannot confirm an explicit login.
export const confirmedLogin = (row: HarnessHealth | undefined, id: string): boolean =>
  row?.id === id && row.auth === "signedIn" && row.verdict !== "missing" && row.verdict !== "installed-signed-out";

/// The host checks whether the CLI is still outdated. Require its observed version too:
/// a successful process exit alone cannot establish that the active binary changed.
export function updatedVersion(reply: Record<string, unknown>, previous: string): string | undefined {
  const version = typeof reply.version === "string" ? reply.version.trim() : "";
  return reply.ok === true && version && version !== previous.trim() ? version : undefined;
}

/// The agent CLI versions the person chose to skip, by harness id (this browser profile).
export const SKIPPED = "cmux.acpmux.skippedUpdates";

const skipListeners = new Set<() => void>();

export function subscribeSkipped(listener: () => void): () => void {
  skipListeners.add(listener);
  return () => {
    skipListeners.delete(listener);
  };
}

export function skip(id: string, version: string): boolean {
  let stored = false;
  try {
    if (globalThis.localStorage) {
      const next = Object.freeze({ ...skipped(), [id]: version });
      const raw = JSON.stringify(next);
      if (globalThis.localStorage.getItem(SKIPPED) !== raw) globalThis.localStorage.setItem(SKIPPED, raw);
      cachedSkipped = { raw, parsed: next };
      stored = true;
    }
  } catch {
    // No storage (a private window): skipped for this chat only.
  }
  if (skipListeners.size === 1) {
    skipListeners.values().next().value!();
  } else if (skipListeners.size > 1) {
    for (const listener of skipListeners) listener();
  }
  return stored;
}

/// An agent CLI update on offer (hq#2569 #12): never a banner over the chat, and never a dot on the
/// model chip (Leo 2026-10-21). The chip's tooltip names it and its menu and picker offer Update and
/// Skip This Version (`UpdateOfferContext`).
export type UpdateOffer = {
  harness: string;
  agent: string;
  version: string;
  latest: string;
  update(): void;
  /// Starts it on an update already asked of the host (`reply`, its `harness.update` answer): the
  /// model menus' Update all runs every agent's update on the person's one click. Optional: an
  /// offer without it has Update all call its own `update()`.
  updateWith?(reply: Promise<unknown>): void;
  skip(): void;
};

export const UpdateOfferContext = createContext<UpdateOffer | undefined>(undefined);

export const useUpdateOffer = () => useContext(UpdateOfferContext);

/// A completed installer and daemon discovery can race. Repeat only the read,
/// never the install, and stop when a replacement setup owns the page.
function sleepVisible(ms: number): Promise<void> {
  return new Promise((resolve) => {
    const nowAt = Date.now();
    const dueAt = nowAt + ms;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let done = false;

    const finish = () => {
      if (done) return;
      done = true;
      stopVisibility();
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
      resolve();
    };

    const arm = (delay: number) => {
      if (done || timer !== undefined) return;
      // timeout: retry post-install harness health discovery while page is visible
      timer = setTimeout(() => {
        timer = undefined;
        if (done || isPageHidden()) return;
        const remaining = dueAt - Date.now();
        if (remaining > 0) {
          arm(remaining);
          return;
        }
        finish();
      }, delay);
    };

    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (done) return;
      if (hidden) {
        if (timer !== undefined) {
          clearTimeout(timer);
          timer = undefined;
        }
        return;
      }
      const remaining = dueAt - Date.now();
      if (remaining > 0) arm(remaining);
      else finish();
    });

    if (!isPageHidden()) arm(ms);
  });
}

export async function discoverAfterInstall(
  read: () => Promise<HarnessHealth | undefined>,
  alive: () => boolean,
  interval = 500,
): Promise<HarnessHealth | undefined> {
  let row = await read();
  for (let attempt = 0; attempt < 2 && alive() && (!row || row.verdict === "missing"); attempt++) {
    await sleepVisible(interval);
    if (!alive()) return undefined;
    row = await read();
  }
  return row;
}
