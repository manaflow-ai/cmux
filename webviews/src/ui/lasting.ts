// A state that is still recovering shows nothing; only one that lasts is said. On a launch or a
// daemon restart a page's link is down or connecting for a few seconds and then comes up, so a
// page that drew "disconnected", "Connecting…" or a failed attempt for it showed noise on every
// normal launch (Leo, 2026-10-29: "Stop showing nonsense on load"). The page keeps its own
// retries and state; this only says when the person is told.
import { useEffect, useRef, useState } from "react";
import { useExperimentSwitch } from "../experiments/switches";
import { isPageHidden, onPageVisibilityChange } from "./visibleInterval";

/// How long a link may stay down or connecting before a page says so: the agent pane's host
/// deadline (#27541, hostRetry.ts `HOST_ERROR_DEADLINE_MS`: a daemon answered 10 s after an
/// update's handoff). Past it the page shows its state as before.
export const LASTING_MS = 25_000;

let defaultGrace = LASTING_MS;

/// The grace of every `useLasting` that names none. Only the gallery's stage frames change it (to
/// 0), so a fixture that is disconnected shows that state at once instead of a blank stage.
export function setLastingGrace(ms: number): void {
  defaultGrace = ms;
}

/// Whether `active` has held for `graceMs` without a break: false until then and again as soon as
/// it ends, so a link that drops and comes back within the grace never shows. One timer while
/// `active`, cleared when it ends or the component unmounts; a grace of 0 or less is `active`.
export function useLasting(active: boolean, graceMs: number = defaultGrace): boolean {
  const [lasting, setLasting] = useState(false);
  if ((!active || graceMs <= 0) && lasting) setLasting(false);
  useEffect(() => {
    if (!active || graceMs <= 0) return;
    const start = Date.now();
    const dueAt = start + graceMs;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let done = false;
    let unsubscribe = () => {};
    const clear = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const fire = () => {
      if (done) return;
      done = true;
      clear();
      unsubscribe();
      setLasting(true);
    };
    const arm = (now: number) => {
      if (done || timer !== undefined) return;
      const left = dueAt - now;
      if (left <= 0) {
        fire();
        return;
      }
      // timeout: grace period before surfacing lasting state; hibernates while hidden.
      timer = setTimeout(() => {
        timer = undefined;
        fire();
      }, left);
    };
    if (!isPageHidden()) arm(start);
    if (!done) {
      unsubscribe = onPageVisibilityChange((hidden) => {
        if (done) return;
        if (hidden) clear();
        else arm(Date.now());
      });
    }
    return () => {
      done = true;
      clear();
      unsubscribe();
    };
  }, [active, graceMs]);
  return active && (lasting || graceMs <= 0);
}

/// How long a page's plain "Loading…" waits before it shows: most reads answer well within it,
/// and a line that flashes on for a moment is noise (Leo, 2026-11-05: "We don't need to have so
/// much ceremony").
export const LOADING_SHOWN_MS = 1_000;

/// `useLasting` for a page's loading line: true once `active` has held for `LOADING_SHOWN_MS`. The
/// gallery's zero grace (`setLastingGrace(0)`) shows it at once, as it does every lasting state.
export function useLoadingShown(active: boolean): boolean {
  return useLasting(active, defaultGrace <= 0 ? 0 : LOADING_SHOWN_MS);
}

/// How long a connection state the person can do nothing about (reconnecting, retrying, restoring, offline,
/// disconnected) stays out of sight: the copy of schemas/notice-timing/notice-timing.json `connectionQuietMs`, checked
/// against it by scripts/cmux-next/check-connection-notices.py, which also fails a new connection state drawn with no
/// action and no bound. A state the person can act on (one button that fixes it) may show at once.
export const CONNECTION_QUIET_MS = 10_000;

/// `useLasting` for a connection state: true once `down` has held for `CONNECTION_QUIET_MS`. The gallery's zero
/// grace (`setLastingGrace(0)`) shows it at once, as it does every lasting state.
export function useConnectionQuiet(down: boolean): boolean {
  return useLasting(down, defaultGrace <= 0 ? 0 : CONNECTION_QUIET_MS);
}

/// Settings > Advanced > Experiments > Quiet Connections (`experiments.quietConnect`, off by default; Leo,
/// 2026-11-24: "don't unilaterally MERGE ui stuff yet ... having people be able to easily toggle" it). On, the
/// surfaces below (a subagent's or sub-session's retry, a connector's connect, the guest
/// and Chief pages' Connecting/Reconnecting) wait out `CONNECTION_QUIET_MS`; off, they say so at once, as before.
export const QUIET_CONNECT_SWITCH = "quietConnect";

/// The grace those surfaces wait: the shared bound with Quiet Connections on, none with it off.
function useQuietConnectGrace(): number {
  const on = useExperimentSwitch(QUIET_CONNECT_SWITCH);
  return on && defaultGrace > 0 ? CONNECTION_QUIET_MS : 0;
}

/// `useConnectionQuiet` behind Quiet Connections: off, `down` itself (the state shows at once).
export function useQuietConnect(down: boolean): boolean {
  const on = useExperimentSwitch(QUIET_CONNECT_SWITCH);
  const lasting = useConnectionQuiet(down);
  return on ? lasting : down;
}

/// `useConnectionQuietKeys`'s answer: whether the row `key`, `down` now, has been down for the bound.
export type ConnectionQuietKeys = (key: string, down: boolean) => boolean;

/// When each keyed row's connection state was first drawn as down, shared by every surface that draws the row, so
/// a row the tray, the summary and the end line all draw waits once and they never disagree.
const downSince = new Map<string, number>();

/// Whether a keyed row's connection state has lasted: `lasting(key, down)`, `useConnectionQuiet` for a list whose
/// rows go down and come back each on their own (a subagent's retry, a connector's connect). One timer per
/// component, set to the soonest row still waiting; a row that comes back forgets when it went down. `now` is the
/// clock (tests inject one). The gallery's zero grace (`setLastingGrace(0)`) shows every row at once.
export function useConnectionQuietKeys(now: () => number = Date.now): ConnectionQuietKeys {
  const grace = useQuietConnectGrace();
  const [, redraw] = useState(0);
  const soonest = useRef(Number.POSITIVE_INFINITY);
  soonest.current = Number.POSITIVE_INFINITY;
  useEffect(() => {
    const target = soonest.current;
    if (target === Number.POSITIVE_INFINITY) return;
    const start = now();
    let timer: ReturnType<typeof setTimeout> | undefined;
    let done = false;
    let unsubscribe = () => {};
    const clear = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const fire = () => {
      if (done) return;
      done = true;
      clear();
      unsubscribe();
      redraw((n) => n + 1);
    };
    const arm = (at: number, initial: boolean) => {
      if (done || timer !== undefined) return;
      const left = target - at;
      if (!initial && left <= 0) {
        fire();
        return;
      }
      // timeout: soonest keyed connection-quiet grace wake; hibernates while hidden.
      timer = setTimeout(
        () => {
          timer = undefined;
          fire();
        },
        Math.max(0, left),
      );
    };
    if (!isPageHidden()) arm(start, true);
    if (!done) {
      unsubscribe = onPageVisibilityChange((hidden) => {
        if (done) return;
        if (hidden) clear();
        else arm(now(), false);
      });
    }
    return () => {
      done = true;
      clear();
      unsubscribe();
    };
  });
  return (key, down) => {
    if (!down) {
      downSince.delete(key);
      return false;
    }
    if (grace <= 0) return true;
    const at = now();
    const since = downSince.get(key) ?? at;
    downSince.set(key, since);
    if (at - since >= grace) return true;
    soonest.current = Math.min(soonest.current, since + grace);
    return false;
  };
}

/// `useConnectionQuiet` for a state whose start the data knows (`since`, on the `now` clock): true once `down` has
/// held for `CONNECTION_QUIET_MS` since then, so a state that began before the view drew shows as soon as it has
/// lasted, not 10 s after the view. Without `since` the bound counts from when this view first saw it down. A bound
/// the data names (`boundMs`: acpmux's `showAfterMs` on a model retry) is waited whatever Quiet Connections says.
export function useConnectionQuietFrom(
  down: boolean,
  since: number | undefined,
  now: () => number = Date.now,
  boundMs?: number,
): boolean {
  const switchGrace = useQuietConnectGrace();
  const grace = boundMs === undefined ? switchGrace : defaultGrace <= 0 ? 0 : boundMs;
  const [, redraw] = useState(0);
  const seen = useRef<number | undefined>(undefined);
  if (!down) seen.current = undefined;
  else if (seen.current === undefined) seen.current = now();
  const from = since ?? seen.current;
  const due = down && from !== undefined ? from + grace : undefined;
  const lasted = due === undefined || due <= now();
  useEffect(() => {
    if (lasted || due === undefined) return;
    const start = now();
    let timer: ReturnType<typeof setTimeout> | undefined;
    let done = false;
    let unsubscribe = () => {};
    const clear = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const fire = () => {
      if (done) return;
      const current = now();
      if (current < due) {
        clear();
        if (!isPageHidden()) arm(current, false);
        return;
      }
      done = true;
      clear();
      unsubscribe();
      redraw((n) => n + 1);
    };
    const arm = (at: number, initial: boolean) => {
      if (done || timer !== undefined) return;
      const left = due - at;
      if (!initial && left <= 0) {
        fire();
        return;
      }
      // timeout: connection-quiet deadline wake; hibernates while hidden.
      timer = setTimeout(
        () => {
          timer = undefined;
          fire();
        },
        Math.max(0, left),
      );
    };
    if (!isPageHidden()) arm(start, true);
    if (!done) {
      unsubscribe = onPageVisibilityChange((hidden) => {
        if (done) return;
        if (hidden) clear();
        else arm(now(), false);
      });
    }
    return () => {
      done = true;
      clear();
      unsubscribe();
    };
  }, [due, lasted, now]);
  return down && lasted;
}
