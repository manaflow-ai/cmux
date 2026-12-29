import { type StringKey, type Translate, translate } from "./i18n";
import { ageWithDate } from "./timeLabels";
import { needsYouItems, type NeedsYouItem, type WatchedAsk } from "./needsYou/model";
import type { AttentionTab } from "./needsYou/attentionTabs";
import { sessionIndex } from "./sessionIndex";
import { activityTime, type AcpmuxSessionEntry, folded, listed, withoutChildren } from "./sessionList";

/// Home-list copy: keys of the pane's string table.
export const HOME_LABELS = {
  readyForReview: "home.readyForReview",
  /// `{time}` is a compact age: "now", "5m", "3h", "6d", "2mo" or "1y".
  ago: "home.ago",
} as const satisfies Record<string, StringKey>;

/// Each list shows at most this many rows, newest first.
export const HOME_ROWS = 3;

/// Whether HomeLists draws anything for these inputs (it draws nothing when both lists are empty).
/// The pane marks it (`data-home-lists`, App.tsx) so the hero keeps its room without a pane-level
/// `:has()` (styles.css).
export function homeListsShown(
  sessions: AcpmuxSessionEntry[],
  currentId?: string,
  asks: readonly WatchedAsk[] = [],
  tabs: readonly AttentionTab[] = [],
): boolean {
  const { waiting, review } = homeLists(sessions, currentId, asks, tabs);
  return waiting.length > 0 || review.length > 0;
}

/// What a new chat's home offers besides the composer (its welcome screen): every ask waiting on
/// the person (the inbox, HomeInbox.tsx: each open request of every other chat, newest first, none
/// capped, so no ask is left to find in its chat), and the open pull requests ready for review. A
/// session can sit in both. The current session, archived ones and side chats never show.
export function homeLists(
  sessions: AcpmuxSessionEntry[],
  currentId?: string,
  asks: readonly WatchedAsk[] = [],
  tabs: readonly AttentionTab[] = [],
): { waiting: NeedsYouItem[]; review: AcpmuxSessionEntry[] } {
  const index = sessionIndex(sessions);
  // A list that names an id twice (a peer's copy) takes the pass over every chat, which tells copies apart.
  if (!index.unique) return wholeHomeLists(sessions, currentId, asks, tabs);
  // Whether a chat shows on the home: listed, not folded under a listed parent, not this chat. Asked
  // of the few rows the lists hold, through the list's shared index (sessionIndex.ts), so one
  // session's change costs those rows, not a pass over every listed chat.
  const parents = {
    has: (id: string) => {
      const parent = index.get(id);
      return parent !== undefined && listed(parent) && !parent.spawnedBy;
    },
  };
  const shows = (session: AcpmuxSessionEntry | undefined) =>
    session !== undefined && session.sessionId !== currentId && listed(session) && !folded(session, parents);
  return {
    waiting: needsYouItems({ sessions, asks, tabs }).filter(
      (item) => item.kind === "tab" || shows(index.get(item.sessionId)),
    ),
    review: newestReviewReady(index.of("openPullRequest").filter(shows)),
  };
}

/// `homeLists` as one pass over every chat.
function wholeHomeLists(
  sessions: AcpmuxSessionEntry[],
  currentId: string | undefined,
  asks: readonly WatchedAsk[],
  tabs: readonly AttentionTab[],
): { waiting: NeedsYouItem[]; review: AcpmuxSessionEntry[] } {
  const listedSessions: AcpmuxSessionEntry[] = [];
  for (let i = 0; i < sessions.length; i += 1) {
    const entry = sessions[i]!;
    if (listed(entry)) listedSessions.push(entry);
  }
  const topLevel = withoutChildren(listedSessions);
  const others: AcpmuxSessionEntry[] = [];
  const shown = new Set<string>();
  for (let i = 0; i < topLevel.length; i += 1) {
    const entry = topLevel[i]!;
    if (entry.sessionId === currentId) continue;
    others.push(entry);
    shown.add(entry.sessionId);
  }
  const allWaiting = needsYouItems({ sessions, asks, tabs });
  const waiting: NeedsYouItem[] = [];
  for (let i = 0; i < allWaiting.length; i += 1) {
    const item = allWaiting[i]!;
    if (item.kind === "tab" || shown.has(item.sessionId)) waiting.push(item);
  }
  return {
    waiting,
    review: newestReviewReady(others),
  };
}

/// The open pull requests ready for review among `shown`, newest first (top `HOME_ROWS`, stable on ties).
function newestReviewReady(shown: readonly AcpmuxSessionEntry[]): AcpmuxSessionEntry[] {
  const top: AcpmuxSessionEntry[] = [];
  const topTimes: number[] = [];
  for (let i = 0; i < shown.length; i += 1) {
    const session = shown[i]!;
    if (session.pullRequest?.state !== "open" || !session.pullRequest.reviewReady) continue;
    const at = activityTime(session) ?? 0;
    let insertAt = top.length;
    while (insertAt > 0 && at > topTimes[insertAt - 1]!) insertAt -= 1;
    if (insertAt < HOME_ROWS) {
      top.splice(insertAt, 0, session);
      topTimes.splice(insertAt, 0, at);
      if (top.length > HOME_ROWS) {
        top.pop();
        topTimes.pop();
      }
    }
  }
  return top;
}

/// First shared wall-clock minute where `age`'s text changes (clock.ts useLabelClock): the next
/// minute in its first hour, hour in its first day, day in its first week; a date never changes.
export function nextAge(at: number, now: number): number {
  const minute = 60_000;
  const hour = 60 * minute;
  const day = 24 * hour;
  const week = 7 * day;
  if (!at || !Number.isFinite(at)) return Infinity;
  const elapsed = Math.max(0, now - at);
  if (elapsed >= week) return Infinity;
  const size = elapsed < hour ? minute : elapsed < day ? hour : day;
  const change = Math.min(at + (Math.floor(elapsed / size) + 1) * size, at + week);
  return Math.max(now + minute, Math.ceil(change / minute) * minute);
}

/// A compact age for a row's right edge, from milliseconds since the epoch.
const AGE_STEPS: ReadonlyArray<readonly [number, StringKey]> = [
  [60 * 24 * 360, "age.years"],
  [60 * 24 * 30, "age.months"],
  [60 * 24, "age.days"],
  [60, "age.hours"],
  [1, "age.minutes"],
];

export function age(updatedAt: number | undefined, now = Date.now(), t: Translate = translate): string | undefined {
  const value = ageWithDate(
    updatedAt,
    now,
    (minutes, translate) => {
      if (minutes < 1) return translate("age.now");
      let size = 1;
      let unit: StringKey = "age.minutes";
      for (let i = 0; i < AGE_STEPS.length; i += 1) {
        const step = AGE_STEPS[i]!;
        if (minutes >= step[0]) {
          size = step[0];
          unit = step[1];
          break;
        }
      }
      const count =
        unit === "age.years" ? Math.max(1, Math.round(minutes / (60 * 24 * 365))) : Math.floor(minutes / size);
      return translate(HOME_LABELS.ago, { time: translate(unit, { n: count }) });
    },
    t,
  );
  return value || undefined;
}
