// The unread model of a chat (Chief's and every agent's), one arm of `unread-bar` at a time
// (unreadBar.experiment.ts). Lawrence, 2026-12-05: "we should have concept of 'new' bar for our
// chief; make prototypes and show me; think of how to manage scroll here as well". An arm decides:
//
// - the bar's look and words (SinceDivider.tsx draws it);
// - how it goes once read: `dwell` fades it once a reader at the pane, in a focused window, has had
//   it on screen for SINCE_DWELL_MS; `leave` keeps it until the chat is left (the next return is a
//   new mark, so the old bar is gone then);
// - where the chat opens: at the bar (the floating banner off), or at the latest message with the
//   banner to jump up (App.tsx `sinceLands`);
// - whether a return to a chat left on screen draws the bar (`drawsInPlace`). Chief's chat sits on
//   screen all day (Home, the dock), so every return to it is in place: with `drawsInPlace` off, as
//   shipped, the replies that came while the person was away never got a bar. The daemon's seen
//   cursor already says they were not seen (acpmux hub/seen.rs: showing is not seeing);
// - whether Jump to latest counts the messages that arrived below while the reader is up in the
//   history ("3 new messages", `arrivalsAfter`).
//
// What is the same in every arm, and was already true: the bar is a row placed after the last seq the
// person saw (direct.ts `placeSince`), so messages that arrive later never move it; the view never
// moves while the reader is scrolled up (the anchored list writes every offset, list/listEngine.ts);
// read state is the daemon's per-person cursor, moved only by rows that were on screen to an
// attending reader (direct.ts `markSeenRows`), so the Mac and the iPhone read one cursor.
//
// The arm comes from, in order: the gallery's override (`globalThis.cmuxExperiments`), the app's
// Debug choice (`agentPane.debug.unreadBar`, Cmd-Shift-P "Unread Bar: ...", on the `composer` event),
// then the experiment's other sources and its default. In the app the Debug choice always arrives,
// so it is the one switch there; the others serve the gallery and a page with no host.
import { useSyncExternalStore } from "react";
import { experimentArm, isArm } from "../../../experiments/experiment";
import { intl } from "../../../ui/intl";
import type { AcpmuxRow } from "../model";
import { SINCE_NEWS_REACH, isNews } from "./sinceNews";
import { sinceLook } from "./sinceLook.experiment";
import { type UnreadBarArm, unreadBarLook } from "./unreadBar.experiment";
import type { UnreadBannerMode, UnreadView } from "./unreadState";

/// How the bar draws (unread.css): `quiet` an accent rule with "New" at its end, `labeled` gray
/// rules with "New" and the time in the middle, `line` an accent rule with words in the middle,
/// `worked` folded into the next Worked for line (shipped), `pill` a small "New" pill alone.
export type BarLook = "quiet" | "labeled" | "line" | "worked" | "pill";

/// What the bar says: the count ("157 new messages"), "New", "New" and the first new message's
/// time, or the count and since when ("3 new messages since 8:02 PM").
export type BarWords = "count" | "new" | "new-time" | "count-since";

export type UnreadBarConfig = {
  arm: UnreadBarArm;
  look: BarLook;
  words: BarWords;
  fade: "dwell" | "leave";
  /// The floating banner this arm brings when the person's own setting (`agentPane.display.unreadBanner`)
  /// is off, the default; a banner the person turned on or collapsed stays theirs. The banner also
  /// decides where the chat opens: none opens at the bar. Undefined: the person's setting alone.
  banner?: Exclude<UnreadBannerMode, "off">;
  drawsInPlace: boolean;
  arrivals: boolean;
};

const ARMS: Record<Exclude<UnreadBarArm, "current">, UnreadBarConfig> = {
  quiet: {
    arm: "quiet",
    look: "quiet",
    words: "new",
    fade: "dwell",
    drawsInPlace: true,
    arrivals: true,
  },
  labeled: {
    arm: "labeled",
    look: "labeled",
    words: "new-time",
    fade: "leave",
    drawsInPlace: true,
    arrivals: true,
  },
  count: {
    arm: "count",
    look: "line",
    words: "count-since",
    fade: "dwell",
    banner: "expanded",
    drawsInPlace: true,
    arrivals: true,
  },
  pill: {
    arm: "pill",
    look: "pill",
    words: "new",
    fade: "dwell",
    drawsInPlace: true,
    arrivals: true,
  },
};

// The shipped arm keeps the shipped look, which is still its own experiment (sinceLook.experiment.ts):
// one object per look, so a caller can compare configs by identity.
const current = new Map<BarLook, UnreadBarConfig>();

/// The rules of `arm`.
export function unreadBarConfig(arm: UnreadBarArm): UnreadBarConfig {
  if (arm !== "current") return ARMS[arm];
  const look = experimentArm(sinceLook);
  let config = current.get(look);
  if (!config) {
    config = { arm, look, words: "count", fade: "dwell", drawsInPlace: false, arrivals: false };
    current.set(look, config);
  }
  return config;
}

let hostArm: UnreadBarArm | undefined;
const listeners = new Set<() => void>();

/// The app's Debug choice (`applyUnreadBar`, pageHost `unreadBar`): an arm id, anything else clears it.
export function setHostUnreadBar(value: unknown): void {
  const next = isArm(unreadBarLook, value) ? value : undefined;
  if (next === hostArm) return;
  hostArm = next;
  for (const listener of listeners) listener();
}

const subscribe = (listener: () => void): (() => void) => {
  listeners.add(listener);
  return () => void listeners.delete(listener);
};

/// The arm in use: the gallery's override, else the app's Debug choice, else the experiment's own.
export function unreadBarArm(): UnreadBarArm {
  const forced = globalThis.cmuxExperiments?.[unreadBarLook.id];
  if (isArm(unreadBarLook, forced)) return forced;
  return hostArm ?? experimentArm(unreadBarLook);
}

/// The rules in use; re-renders when the app's choice changes.
export function useUnreadBar(): UnreadBarConfig {
  return unreadBarConfig(useSyncExternalStore(subscribe, unreadBarArm, unreadBarArm));
}

/// The banner in effect: the person's setting, except that an arm with its own banner turns the
/// default "off" into it. So the banner's chevron and the line's Show banner keep working.
export const effectiveBanner = (config: UnreadBarConfig, setting: UnreadBannerMode): UnreadBannerMode =>
  setting === "off" && config.banner !== undefined ? config.banner : setting;

/// Whether a return with something new to read opens the chat at the bar (else at the latest
/// message, the banner to jump from).
export const opensAtBar = (config: UnreadBarConfig, setting: UnreadBannerMode): boolean =>
  effectiveBanner(config, setting) === "off";

/// Whether a bar on screen at its first answer is read at once without drawing: a return in place
/// (`inPlace`) on an arm that does not draw one.
export const readsAtOnce = (config: UnreadBarConfig, inPlace: boolean): boolean => inPlace && !config.drawsInPlace;

/// Whether the bar for `mark` draws now. `dwell`: until it is read (dwelt on, Mark read, or seen and
/// then the latest reached). `leave`: until Mark read; leaving the chat ends the mark. Never over
/// nothing new (`quiet`).
export function barShows(config: UnreadBarConfig, mark: string, view: UnreadView | undefined): boolean {
  const mine = view?.mark === mark ? view : undefined;
  if (!mine) return true;
  if (mine.quiet === true) return false;
  return config.fade === "leave" ? !mine.hidden : !mine.read;
}

let clock: Intl.DateTimeFormat | undefined;
/// 3:42 PM, in the person's locale.
export const clockLabel = (at: number): string =>
  (clock ??= intl.DateTimeFormat(undefined, { hour: "numeric", minute: "2-digit" })).format(new Date(at));

/// A row's `at` that is a real time (ms since 1970); a fixture's small `at` is no time to show.
export const realTime = (at: number | undefined): number | undefined =>
  at !== undefined && at > 1e12 ? at : undefined;

/// How many messages to read arrived after the row `markId` (the newest news row when the reader left
/// the bottom, `arrivalsMark`), counted from the end back: news only (sinceNews.ts `isNews`: replies,
/// others' messages, questions; never the person's own prompts or status lines). Reads at most `reach`
/// rows, so the count is bounded however long the chat grows; a mark further back than that counts
/// what the reach holds. Zero when the mark is the last news row or there is none, and when the mark
/// left the rows (a live row replaced, a turn folded): a guess there would be a wrong count.
export function arrivalsAfter(
  rows: readonly AcpmuxRow[],
  markId: string | undefined,
  reach = SINCE_NEWS_REACH,
): number {
  if (markId === undefined) return 0;
  let count = 0;
  const stop = Math.max(0, rows.length - reach);
  for (let index = rows.length - 1; index >= stop; index -= 1) {
    const row = rows[index]!;
    if (row.id === markId) return count;
    if (isNews(row)) count += 1;
  }
  return stop > 0 ? count : 0;
}

/// Where arrivals count from when the reader leaves the bottom: the newest news row within `reach`
/// (a reply or a message stays a row once it came; a live thinking row or a working line does not).
/// Undefined while there is none yet: the caller marks again once there is.
export function arrivalsMark(rows: readonly AcpmuxRow[], reach = SINCE_NEWS_REACH): string | undefined {
  const stop = Math.max(0, rows.length - reach);
  for (let index = rows.length - 1; index >= stop; index -= 1) if (isNews(rows[index]!)) return rows[index]!.id;
  return undefined;
}

/// The time of the first news row under the line at `sinceIndex` (the first message the person did not
/// see), as a real time; undefined for none or a fixture's small time. Reads at most `reach` rows.
export function firstNewsAt(
  rows: readonly AcpmuxRow[],
  sinceIndex: number,
  reach = SINCE_NEWS_REACH,
): number | undefined {
  if (sinceIndex < 0) return undefined;
  const stop = Math.min(rows.length, sinceIndex + 1 + reach);
  for (let index = sinceIndex + 1; index < stop; index += 1)
    if (isNews(rows[index]!)) return realTime(rows[index]!.at);
  return undefined;
}
