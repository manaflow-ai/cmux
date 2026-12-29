// After a Log In opens a harness's login in a terminal, checks that harness again until it reads
// signed in, then tells the pane at once so the picker drops Signed out and lists its models. The
// pane used to wait for its own focus to come back, and a login run in a split beside the composer
// never takes it away (GitHub Copilot (OpenCode), 2026-12-14). harnessSetup.ts follows a pick's own
// login the same way.
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { confirmedLogin, type HarnessHealth, needsLogin } from "./harnessHealthNoticeModel";

export type LoginWatchDeps = {
  /// A fresh health check of `harness`, which also re-reads the model lists; undefined when it
  /// was not answered.
  check(harness: string): Promise<HarnessHealth | undefined>;
  /// Whether `harness` lists models now: GitHub Copilot (OpenCode)'s health reads auth unknown
  /// signed in or not, and only its models arriving show its login took.
  listed?(harness: string): boolean;
  /// The harness reads signed in: re-read auth and the model lists now.
  signedIn(harness: string): void;
  pollMs?: number;
  waitMs?: number;
};

const POLL_MS = 3000;
/// As long as a pick's own login is waited on (harnessSetup.ts).
const WAIT_MS = 3 * 60 * 1000;

/// One watch per harness: a second Log In replaces the first.
const watches = new Map<string, () => void>();

/// Follows `harness`'s login; returns a stop. Bounded by `waitMs`; an unanswered check is no sign-in.
export function watchLogin(harness: string, deps: LoginWatchDeps): () => void {
  watches.get(harness)?.();
  let live = true;
  let paused = false;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let stopVisibility: (() => void) | undefined;
  const clearTimer = () => {
    if (timer !== undefined) {
      clearTimeout(timer);
      timer = undefined;
    }
  };
  const stop = () => {
    live = false;
    paused = false;
    clearTimer();
    stopVisibility?.();
    stopVisibility = undefined;
    if (watches.get(harness) === stop) watches.delete(harness);
  };
  watches.set(harness, stop);
  const ends = Date.now() + (deps.waitMs ?? WAIT_MS);
  const armPoll = () => {
    if (!live) return;
    if (isPageHidden()) {
      clearTimer();
      paused = true;
      return;
    }
    paused = false;
    clearTimer();
    timer = setTimeout(() => {
      timer = undefined;
      void look();
    }, deps.pollMs ?? POLL_MS);
  };
  const look = async () => {
    if (!live) return;
    const row = await deps.check(harness).catch(() => undefined);
    if (!live) return;
    // A list kept from before the login is no sign-in while the check still reads signed out.
    if (confirmedLogin(row, harness) || (!needsLogin(row?.auth) && !!deps.listed?.(harness))) {
      stop();
      deps.signedIn(harness);
      return;
    }
    if (Date.now() >= ends) {
      stop();
      return;
    }
    armPoll();
  };
  stopVisibility = onPageVisibilityChange((hidden) => {
    if (!live) return;
    if (hidden) {
      if (timer !== undefined) {
        clearTimer();
        paused = true;
      }
      return;
    }
    if (!paused) return;
    paused = false;
    if (Date.now() >= ends) {
      stop();
      return;
    }
    void look();
  });
  armPoll();
  return stop;
}
