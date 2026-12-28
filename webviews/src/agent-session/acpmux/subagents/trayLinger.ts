// What ended stays in the composer hat for a while, then goes (Leo, 2026-11-07: "when you call
// background commands, tasks, sub-agents, whatever, like, they don't persist as, like, done ... it's
// probably better to let them expire after a while. But the key point: after a while. Okay, they,
// like, disappear instantly. So, like, if you have it expanded, then it just, like, it disappears,
// which is, like, bad."). A background command, subagent or chat the agent started stays as a finished
// line, with result and time, for `TRAY_LINGER_MS` of time the hat could be seen, then leaves
// (SubagentTray.tsx plays the leave). Never right after a look (Leo, 2026-11-08: "i also feel like the
// hat auto removing/auto hiding stuff that's super done is maybe a bit jarring? we can maybe increase
// the ttl just a tad/not remove it for a bit if the user recently looked at it").
//
// - Only what this view watched end lingers: an item seen running, or one whose known end is within
//   the grace. Opening a chat never lists old history as just finished.
// - While the hat is held (open, or pointer/focus on it), nothing expires: grace counts only unheld
//   time, so after folding each line keeps its remaining grace instead of a sudden purge.
// - A look buys a cooldown: when a hold ends, every line still there stays at least
//   `TRAY_LOOK_COOLDOWN_MS` more.
// - Grace counts only time the hat could be seen (`seen`: on screen, page shown, window focused;
//   SubagentTray.tsx `onSeen`).
// - Lines due close together leave together (`TRAY_LEAVE_TOGETHER_MS`): the hat changes once, and the
//   last ones take it with them in one fold.
// - An end this view watched counts its grace from when it arrived, not from its stamp, so a late
//   completion (reconnect, slow registry read) never expires at once. The stamp still orders and times lines.
// - The clock is the session's (`offsetMs`, the snapshot's `clockOffsetMs`), which stamps the ends, so
//   a peer with a skewed clock keeps its grace.
// - At most one timer: `useTrayLinger` arms it for the next expiry, none while held, out of sight or
//   empty, and clears it on unmount or input change.
//
// The state is pure (injected clock); App.tsx feeds it the tray's running keys and ended candidates
// (runningTray.ts `finishedTrayItems`, plus ended background commands).
import { useCallback, useEffect, useMemo, useState } from "react";
import { trayItemKey, type TrayItem } from "./runningTray";

/// How long a finished subagent, session or turn stays in the hat, counting only seen, unheld time:
/// three minutes (two before Leo's 2026-11-08 ask).
export const TRAY_LINGER_MS = 180_000;
/// How long a finished background command stays in the hat, counting only seen, unheld time: 20 s
/// (Leo, 2026-12-17: "if a bg task is done should it dissipate faster than it does now? on the
/// composer hat.").
export const TRAY_COMMAND_LINGER_MS = 20_000;
/// After a look ends (pointer or focus leaves, or the hat folds), nothing goes for at least this long.
export const TRAY_LOOK_COOLDOWN_MS = 30_000;
/// After a look ends on a finished background command, it stays at least this long.
export const TRAY_COMMAND_LOOK_COOLDOWN_MS = 10_000;
/// Lines due within this long of the first one due leave with it, in one change.
export const TRAY_LEAVE_TOGETHER_MS = 20_000;
/// Finished background commands due within this window leave together, without sweeping a command
/// that just ended.
export const TRAY_COMMAND_LEAVE_TOGETHER_MS = 5_000;

const isCommandKey = (key: string) => key.startsWith("command:");

export type LingerCandidate = { readonly key: string; readonly endedAt?: number };

export type Linger = {
  /// Keys this view saw running: when one ends, it lingers whatever its recorded end says.
  readonly seenLive: Set<string>;
  /// What lingers now: due time on the linger's own clock (`activeAt`), and its end for order and time.
  readonly lingering: Map<string, { due: number; end: number }>;
  /// Ended keys whose grace ran out, or that ended before this view watched: not shown again while ended.
  readonly expired: Set<string>;
  /// The end recorded for each ended key that lingered, kept after its grace runs out: a subagent under
  /// a lingering parent or child still shows, with its time where it ended.
  readonly ends: Map<string, number>;
  /// Time the clock was paused (held or out of sight), up to `pausedSince`.
  pausedTotal: number;
  /// When the current pause began; undefined while the clock runs.
  pausedSince: number | undefined;
  /// Whether the last pass was held, so a hold's end (a look) is seen once.
  holding: boolean;
};

export const createLinger = (): Linger => ({
  seenLive: new Set(),
  lingering: new Map(),
  expired: new Set(),
  ends: new Map(),
  pausedTotal: 0,
  pausedSince: undefined,
  holding: false,
});

const activeAt = (state: Linger, now: number) =>
  now - state.pausedTotal - (state.pausedSince === undefined ? 0 : Math.max(0, now - state.pausedSince));

export type LingerStep = {
  /// What stays, by key, with its end (for order and time).
  kept: ReadonlyMap<string, number>;
  /// The end recorded for every ended key that lingered, staying or not (`Linger.ends`).
  ends: ReadonlyMap<string, number>;
  /// When the next one expires (clock ms), or undefined when nothing can: held, out of sight or empty.
  /// The one timer's stop condition.
  next: number | undefined;
};

/// One pass at `now`: records what runs, starts grace for what just ended, drops what ran out.
/// Idempotent for the same input and `now`.
export function stepLinger(
  state: Linger,
  input: {
    live: readonly string[];
    ended: readonly LingerCandidate[];
    hold: boolean;
    now: number;
    seen?: boolean;
    grace?: number;
    cooldown?: number;
    together?: number;
  },
): LingerStep {
  const { live, ended, hold, now } = input;
  const graceFor = (key: string) => input.grace ?? (isCommandKey(key) ? TRAY_COMMAND_LINGER_MS : TRAY_LINGER_MS);
  const cooldownFor = (key: string) =>
    input.cooldown ?? (isCommandKey(key) ? TRAY_COMMAND_LOOK_COOLDOWN_MS : TRAY_LOOK_COOLDOWN_MS);
  const togetherFor = (key: string) =>
    input.together ?? (isCommandKey(key) ? TRAY_COMMAND_LEAVE_TOGETHER_MS : TRAY_LEAVE_TOGETHER_MS);
  const paused = hold || input.seen === false;
  if (paused && state.pausedSince === undefined) state.pausedSince = now;
  else if (!paused && state.pausedSince !== undefined) {
    state.pausedTotal += Math.max(0, now - state.pausedSince);
    state.pausedSince = undefined;
  }
  // A hold ended this pass: a look; every line still there outlasts it by the cooldown.
  const looked = state.holding && !hold;
  state.holding = hold;
  const active = activeAt(state, now);
  const liveKeys = new Set(live);
  for (const key of liveKeys) {
    // It runs (again): a later end starts a fresh grace.
    state.seenLive.add(key);
    state.expired.delete(key);
    state.lingering.delete(key);
    state.ends.delete(key);
  }
  const endedKeys = new Set<string>();
  const shown: { key: string; record: { due: number; end: number } }[] = [];
  for (const { key, endedAt } of ended) {
    if (liveKeys.has(key) || endedKeys.has(key)) continue;
    endedKeys.add(key);
    if (state.expired.has(key)) continue;
    let record = state.lingering.get(key);
    if (!record) {
      const itemGrace = graceFor(key);
      const watched = state.seenLive.has(key) || (endedAt !== undefined && now - endedAt < itemGrace);
      if (!watched) {
        state.expired.add(key);
        continue;
      }
      // An end stamped after now (another clock) counts from now. One seen running counts from its
      // arrival: earlier time was not visible to the person.
      const end = Math.min(endedAt ?? now, now);
      record = { due: active + itemGrace - (state.seenLive.has(key) ? 0 : now - end), end };
      state.lingering.set(key, record);
      state.ends.set(key, end);
    }
    if (looked) record.due = Math.max(record.due, active + cooldownFor(key));
    shown.push({ key, record });
  }
  // When one is due, every line due within its `together` window leaves with it.
  const dueNow = shown.some(({ record }) => record.due <= active);
  const kept = new Map<string, number>();
  let next: number | undefined;
  for (const { key, record } of shown) {
    if (record.due <= active || (dueNow && record.due - active <= togetherFor(key))) {
      state.lingering.delete(key);
      state.expired.add(key);
      continue;
    }
    kept.set(key, record.end);
    if (!paused) next = Math.min(next ?? Number.POSITIVE_INFINITY, now + record.due - active);
  }
  // Only still-listed keys stay recorded, so other chats' or cleared lists' never pile up.
  for (const key of state.lingering.keys()) if (!endedKeys.has(key)) state.lingering.delete(key);
  for (const key of state.expired) if (!endedKeys.has(key)) state.expired.delete(key);
  for (const key of state.ends.keys()) if (!endedKeys.has(key)) state.ends.delete(key);
  for (const key of state.seenLive) if (!liveKeys.has(key) && !endedKeys.has(key)) state.seenLive.delete(key);
  return { kept, ends: new Map(state.ends), next };
}

const sameKept = (a: ReadonlyMap<string, number>, b: ReadonlyMap<string, number>) => {
  if (a.size !== b.size) return false;
  for (const [key, at] of a) if (b.get(key) !== at) return false;
  return true;
};

const NO_KEPT: ReadonlyMap<string, number> = new Map();

/// What the hat shows of what ended: `kept` (by key, at its end) and every recorded end (`ends`), for
/// group members that stay after their own grace ran out.
export type Lingering = { readonly kept: ReadonlyMap<string, number>; readonly ends: ReadonlyMap<string, number> };
const NO_LINGERING: Lingering = { kept: NO_KEPT, ends: NO_KEPT };

export type LingerOptions = {
  /// The grace in ms; TRAY_LINGER_MS by default (a gallery stage shortens it).
  grace?: number;
  /// The look's cooldown in ms; TRAY_LOOK_COOLDOWN_MS by default.
  cooldown?: number;
  /// The leave-together window in ms; TRAY_LEAVE_TOGETHER_MS by default.
  together?: number;
  seen?: boolean;
  /// This computer's clock minus the session's; 0 for a local chat.
  offsetMs?: number;
  /// This computer's clock (tests inject one).
  clock?: () => number;
};

/// The linger for one chat's hat: what stays, by key; a new map only when that changes. At most one
/// timeout, for the next expiry; none while held, out of sight or empty; cleared on unmount, chat
/// switch and input change. `offsetMs` (the snapshot's `clockOffsetMs`) lets it read the session's time.
function createTrayLingerStepper() {
  let own: { chat: string | undefined; linger: Linger; shown: Lingering } | undefined;
  return (
    chat: string | undefined,
    live: readonly string[],
    ended: readonly LingerCandidate[],
    hold: boolean,
    seen: boolean,
    now: number,
    grace: number,
    cooldown: number,
    together: number,
    _tick: number,
  ) => {
    if (!own || own.chat !== chat) {
      own = { chat, linger: createLinger(), shown: NO_LINGERING };
    }
    const result = stepLinger(own.linger, { live, ended, hold, seen, now, grace, cooldown, together });
    if (!sameKept(result.kept, own.shown.kept) || !sameKept(result.ends, own.shown.ends))
      own.shown = { kept: result.kept, ends: result.ends };
    return { shown: own.shown, next: result.next };
  };
}

export function useTrayLinger(
  chat: string | undefined,
  live: readonly string[],
  ended: readonly LingerCandidate[],
  hold: boolean,
  { grace, cooldown, together, seen = true, offsetMs = 0, clock: localClock = Date.now }: LingerOptions = {},
): Lingering {
  const clock = useCallback(() => localClock() - offsetMs, [localClock, offsetMs]);
  const [runStep] = useState(createTrayLingerStepper);
  const [tick, setTick] = useState(0);
  const step = useMemo(
    () => runStep(chat, live, ended, hold, seen, clock(), grace, cooldown, together, tick),
    [runStep, chat, live, ended, hold, seen, grace, cooldown, together, clock, tick],
  );
  useEffect(() => {
    if (step.next === undefined) return undefined;
    const timer = setTimeout(() => setTick((current) => current + 1), Math.max(0, step.next - clock()));
    return () => clearTimeout(timer);
  }, [step, clock]);
  return step.shown;
}

/// When an item ended, if known.
export const trayItemEnd = (item: TrayItem): number | undefined =>
  item.kind === "agent"
    ? item.agent.endedAt
    : item.kind === "command"
      ? item.command.endedAt
      : item.kind === "turn"
        ? item.turn.endedAt
        : undefined;

/// The ended items that stay, latest end first. A subagent and its nested ones move as one group,
/// kept while any is, at its latest end. A command or subagent whose end only this view saw takes
/// that time as its end, so its line shows how long it ran and stays put when the hat refolds
/// (Elapsed.tsx mounts anew).
export function lingeringTrayItems(
  ended: readonly TrayItem[],
  kept: ReadonlyMap<string, number>,
  ends: ReadonlyMap<string, number> = kept,
): TrayItem[] {
  if (kept.size === 0) return [];
  const groups: { at: number; index: number; items: TrayItem[] }[] = [];
  let current: { at: number; index: number; items: TrayItem[] } | undefined;
  for (const item of ended) {
    if (!(item.kind === "agent" && item.depth > 0 && current)) {
      current = { at: Number.NEGATIVE_INFINITY, index: groups.length, items: [] };
      groups.push(current);
    }
    const key = trayItemKey(item);
    const at = kept.get(key);
    if (at !== undefined) current.at = Math.max(current.at, at);
    // Its own grace may have run out while the group stays: the end it was seen at still holds.
    const end = at ?? ends.get(key);
    current.items.push(
      end === undefined
        ? item
        : item.kind === "command" && item.command.endedAt === undefined
          ? { ...item, command: { ...item.command, endedAt: end } }
          : item.kind === "agent" && item.agent.endedAt === undefined
            ? { ...item, agent: { ...item.agent, endedAt: end } }
            : item,
    );
  }
  return groups
    .filter((group) => group.at !== Number.NEGATIVE_INFINITY)
    .sort((a, b) => b.at - a.at || a.index - b.index)
    .flatMap((group) => group.items);
}
