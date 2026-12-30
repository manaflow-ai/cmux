// A menu's rows as they settle while it is open. A menu opens with its final rows (the state its
// rows depend on is read before it shows), so on open nothing moves. When the data truly changes while the menu is open (a machine
// connects, an account answer lands), a row that arrives grows in and fades in, and one that goes
// keeps its place, disabled, while it shrinks and fades out: height and opacity in one transition,
// never a pop (Leo, 2026-11-07: "if we do ever encounter those situations, we want to have, like,
// some sort of nice, comfortable transition"). A change of what the menu shows (another list, a
// search typed) is no data change: its rows replace the old ones at once, as filtering always did.
import { prefersReducedMotion } from "../../ui/mediaQuery";
import { useEffect, useState } from "react";
import { isAgentMotionOff } from "../shared/motion";
import { MOTION_MS } from "../../motion/scale.generated";
import { motionToken } from "../../ui/motion/motionTokens";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

/// How long a leaving row stays in the list: the menu row motion's length (`--agent-motion-move`,
/// cmux-motion standard), read from the page when it can be.
const LEAVE_FALLBACK_MS = MOTION_MS.standard;

/// `swap`: the row stays and only its words change (Cloud to Sign in for Cloud); they fade in.
export type RowMotion = "enter" | "leave" | "swap";

type Presence = {
  key: string;
  open: boolean;
  context: string;
  rows: string[];
  labels: ReadonlyMap<string, string>;
  entering: ReadonlySet<string>;
  leaving: ReadonlySet<string>;
  swapped: ReadonlySet<string>;
};

const SEPARATOR = "\u0001";
const EMPTY_SET: ReadonlySet<string> = new Set();
const EMPTY_LABEL = () => "";
const NOOP = () => {};

function reducedMotion(): boolean {
  if (isAgentMotionOff()) return true;
  // The app's motion gate (WebTheme `data-cmux-motion`): off or reduced moves no rows.
  const gate = typeof document === "undefined" ? undefined : document.documentElement.dataset.cmuxMotion;
  if (gate === "off" || gate === "reduced") return true;
  return prefersReducedMotion();
}

function leaveMs(): number {
  try {
    const value = motionToken(document.documentElement, "--agent-motion-move", document);
    const number = Number.parseFloat(value);
    if (!Number.isFinite(number) || number < 0) return LEAVE_FALLBACK_MS;
    return value.endsWith("ms") ? number : value.endsWith("s") ? number * 1000 : number;
  } catch {
    return LEAVE_FALLBACK_MS;
  }
}

function mergeLeavingRowsFallback(previous: readonly string[], next: readonly string[], kept: Set<string>): string[] {
  const merged = next.slice();
  for (let index = 0; index < previous.length; index += 1) {
    const value = previous[index]!;
    if (kept.has(value)) continue;
    let at = 0;
    for (let before = index - 1; before >= 0; before -= 1) {
      const found = merged.indexOf(previous[before]!);
      if (found >= 0) {
        at = found + 1;
        break;
      }
    }
    merged.splice(at, 0, value);
  }
  return merged;
}

/// `next` with every row of `previous` it lost put back where it stood: after the nearest row that
/// preceded it and is still listed, else first.
export function mergeLeavingRows(previous: readonly string[], next: readonly string[]): string[] {
  if (previous.length === 0) return next.slice();
  if (next.length === 0) return previous.slice();
  const kept = new Set(next);
  if (kept.size !== next.length) return mergeLeavingRowsFallback(previous, next, kept);
  const seenPrev = new Set<string>();
  let leading: string[] | undefined;
  let after: Map<string, string[]> | undefined;
  let anchor: string | undefined;
  for (let i = 0; i < previous.length; i += 1) {
    const value = previous[i]!;
    if (seenPrev.has(value)) return mergeLeavingRowsFallback(previous, next, kept);
    seenPrev.add(value);
    if (kept.has(value)) {
      anchor = value;
      continue;
    }
    if (anchor === undefined) {
      if (!leading) leading = [];
      leading.push(value);
    } else {
      if (!after) after = new Map();
      let bucket = after.get(anchor);
      if (!bucket) {
        bucket = [];
        after.set(anchor, bucket);
      }
      bucket.push(value);
    }
  }
  if (!leading && !after) return next.slice();
  const merged: string[] = [];
  if (leading) for (const value of leading) merged.push(value);
  for (const value of next) {
    merged.push(value);
    const bucket = after?.get(value);
    if (bucket) for (const lost of bucket) merged.push(lost);
  }
  return merged;
}

/// The rows to draw for `rows` while the menu is `open`, and each row's motion. `context` names
/// what the menu shows (its list and search): when it changes, rows replace at once. `label` is a
/// row's words, so a row whose words change in place fades them in.
function buildPresenceKey(rows: readonly string[], label: (value: string) => string): string {
  let key = "";
  for (let i = 0; i < rows.length; i += 1) {
    const value = rows[i]!;
    if (i > 0) key += SEPARATOR;
    key += `${value}\u0002${label(value)}`;
  }
  return key;
}

function buildPresenceLabels(rows: readonly string[], label: (value: string) => string): Map<string, string> {
  const labels = new Map<string, string>();
  for (let i = 0; i < rows.length; i += 1) {
    const value = rows[i]!;
    labels.set(value, label(value));
  }
  return labels;
}

function sameSteadyRows(
  rows: readonly string[],
  prevRows: readonly string[],
  prevLabels: ReadonlyMap<string, string>,
  label: (value: string) => string,
): boolean {
  if (rows.length !== prevRows.length) return false;
  for (let i = 0; i < rows.length; i += 1) {
    const value = rows[i]!;
    if (value !== prevRows[i] || label(value) !== prevLabels.get(value)) return false;
  }
  return true;
}

function filterLeavingRows(rows: readonly string[], leaving: ReadonlySet<string>): string[] {
  const kept: string[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    const value = rows[i]!;
    if (!leaving.has(value)) kept.push(value);
  }
  return kept;
}

export function useRowPresence(
  rows: readonly string[],
  open: boolean,
  context: string,
  label: (value: string) => string = EMPTY_LABEL,
): { rows: readonly string[]; motion(value: string): RowMotion | undefined } {
  const [state, setState] = useState<Presence>(() => {
    const labels = new Map<string, string>();
    let initialKey = "";
    for (let i = 0; i < rows.length; i += 1) {
      const value = rows[i]!;
      const text = label(value);
      labels.set(value, text);
      if (i > 0) initialKey += SEPARATOR;
      initialKey += `${value}\u0002${text}`;
    }
    return {
      key: initialKey,
      open,
      context,
      rows: rows.slice(),
      labels,
      entering: EMPTY_SET,
      leaving: EMPTY_SET,
      swapped: EMPTY_SET,
    };
  });
  let current = state;
  const unchangedSteady =
    state.open === open &&
    state.context === context &&
    state.leaving.size === 0 &&
    sameSteadyRows(rows, state.rows, state.labels, label);
  const key = unchangedSteady ? state.key : buildPresenceKey(rows, label);
  if (!unchangedSteady && (state.key !== key || state.open !== open || state.context !== context)) {
    const labels = buildPresenceLabels(rows, label);
    // Closed, opening, or another list or search: the rows as they are, with no motion.
    const settled = !open || !state.open || state.context !== context || reducedMotion();
    if (settled) {
      current = {
        key,
        open,
        context,
        rows: rows.slice(),
        labels,
        entering: EMPTY_SET,
        leaving: EMPTY_SET,
        swapped: EMPTY_SET,
      };
    } else {
      const shown = new Set(state.rows);
      const now = new Set(rows);
      let entering: Set<string> | undefined;
      for (const value of state.entering) {
        if (now.has(value)) {
          if (!entering) entering = new Set();
          entering.add(value);
        }
      }
      for (let i = 0; i < rows.length; i += 1) {
        const value = rows[i]!;
        if (!shown.has(value) || state.leaving.has(value)) {
          if (!entering) entering = new Set();
          entering.add(value);
        }
      }
      let leaving: Set<string> | undefined;
      for (let i = 0; i < state.rows.length; i += 1) {
        const value = state.rows[i]!;
        if (!now.has(value)) {
          if (!leaving) leaving = new Set();
          leaving.add(value);
        }
      }
      let swapped: Set<string> | undefined;
      for (const value of state.swapped) {
        if (now.has(value)) {
          if (!swapped) swapped = new Set();
          swapped.add(value);
        }
      }
      for (let i = 0; i < rows.length; i += 1) {
        const value = rows[i]!;
        if (shown.has(value) && !state.leaving.has(value) && state.labels.get(value) !== labels.get(value)) {
          if (!swapped) swapped = new Set();
          swapped.add(value);
        }
      }
      current = {
        key,
        open,
        context,
        rows: mergeLeavingRows(state.rows, rows),
        labels,
        entering: entering ?? EMPTY_SET,
        leaving: leaving ?? EMPTY_SET,
        swapped: swapped ?? EMPTY_SET,
      };
    }
    setState(current);
  }
  // A leaving row goes once its motion ends; an entering or swapped one is plain from then on.
  const moving = current.entering.size > 0 || current.leaving.size > 0 || current.swapped.size > 0;
  useEffect(() => {
    if (!moving) return;
    const startNow = Date.now();
    const dueAt = startNow + leaveMs();
    let timer: ReturnType<typeof setTimeout> | undefined;
    let stopped = false;
    const clearTimer = () => {
      if (timer !== undefined) clearTimeout(timer);
      timer = undefined;
    };
    let unsubscribe: () => void = NOOP;
    const cleanup = () => {
      if (stopped) return;
      stopped = true;
      clearTimer();
      unsubscribe();
    };
    const settle = () => {
      cleanup();
      setState((previous) =>
        previous.key === key
          ? {
              ...previous,
              rows: previous.leaving.size === 0 ? previous.rows : filterLeavingRows(previous.rows, previous.leaving),
              entering: EMPTY_SET,
              leaving: EMPTY_SET,
              swapped: EMPTY_SET,
            }
          : previous,
      );
    };
    const arm = (now: number) => {
      if (stopped || isPageHidden()) return;
      clearTimer();
      const remaining = Math.max(0, dueAt - now);
      // timeout: finish menu row enter/leave/swap presence motion
      timer = setTimeout(() => {
        timer = undefined;
        if (stopped) return;
        const nowAt = Date.now();
        if (dueAt - nowAt > 0) {
          arm(nowAt);
          return;
        }
        settle();
      }, remaining);
    };
    unsubscribe = onPageVisibilityChange((hidden) => {
      if (stopped) return;
      if (hidden) clearTimer();
      else arm(Date.now());
    });
    arm(startNow);
    return cleanup;
  }, [moving, key]);
  return {
    rows: current.rows,
    motion: (value) =>
      current.leaving.has(value)
        ? "leave"
        : current.entering.has(value)
          ? "enter"
          : current.swapped.has(value)
            ? "swap"
            : undefined,
  };
}
