// The snapshot the composer draws from keeps its identity while nothing the composer shows changed
// (coordinator brief after Leo, 2026-11-07: "the composer and the session info thing ... doing these
// kind of flicker re-renders when you are streaming in text"). Every snapshot acpmux sends is a new
// object with a new `rows` array, and a tool call is one: the pane drew the composer again for each,
// though it shows no tool call. The composer reads its rows only for the person's own prompts (the
// arrow keys' history), a held prompt waiting for its chat, whether the chat has any rows or any past
// its start, and why a failed turn paused the queue; `composerRows` keeps exactly those rows, and
// `useComposerView` hands back the last view while it holds the same values.
//
// A running turn and the chats around it change more than rows (Leo, 2026-11-09: "im still sometimes
// seeing a flicker on the composer/composer hat when scrolling and things are running in background
// aka time is ticking + i assume you're either thinking or runnign tool calls"). The turn's token
// counts and its subagents' progress change on each tool step, and another chat that runs changes its
// status, its dot and its times in `sessions` on each of its own events; the composer reads none of
// them, and each drew it again (four times a second with another chat working, in
// test/agent-pane-scroll-tick-composer-hat-still.test.ts). The view leaves the turn's live fields out
// (`TURN_LIVE`) and, in a chat that has started, holds its `sessions` while only another chat's live
// fields moved (`sameSessions`).
import { useState } from "react";
import { PrefixFilter } from "../conversation/prefixFlatMap";
import { linkUp, type AcpmuxRow, type AcpmuxSnapshot } from "../model";
import { sameValue } from "../session-info/sameValue";
import type { AcpmuxSessionEntry } from "../sessionList";

/// What a running turn changes on each tool step that nothing in the composer reads (Composer.tsx,
/// ComposerPickers.tsx, ComposerContext.tsx and the chips: none of them names these): its token counts,
/// the turn's start, the count of ended turns, and its subagents' transcripts and progress, which the
/// transcript, the hat and Session Info draw from the pane's own snapshot.
const TURN_LIVE = [
  "turnTokens",
  "turnTokenSplit",
  "turnStartedAtMs",
  "turnModelHeardAtMs",
  "turnsEnded",
  "subagentViews",
  "subagentProgress",
  "subagentStructureVersion",
  // And what the pane reads of the link and the transcript that the composer never does: since when a
  // request has waited on acpmux ("Waiting for the agent service", HostError.tsx), whether a kept tail
  // drew the open, and the asks and permission groups (the composer reads `asks` alone).
  "daemonWaitingSince",
  "drewKeptTail",
  "groupedAsks",
  "permissionGroups",
  // Whether the client has read the chat list yet, and a fork's handoff state: the pane's, never read
  // by the composer, and each flips on a reconnect.
  "listedSessions",
  "handoff",
] as const satisfies readonly (keyof AcpmuxSnapshot)[];

/// What another chat changes as it runs (its status, its dot, its times, its unread mark, its latest
/// words and pull request): the chat list's and the sidebar's, never a started chat's composer, which
/// reads another chat only for the @ menu (its title, folder and whether it is listed; mentionItems.ts)
/// and its own entry in full. The @ menu with nothing typed after the @ lists the most recent chats by
/// `updatedAt`: that order follows the composer's next draw (any change it shows), not each event of
/// another chat.
const OTHER_CHAT_LIVE: ReadonlySet<string> = new Set<keyof AcpmuxSessionEntry>([
  "status",
  "indicator",
  "updatedAt",
  "activityAt",
  "pendingPermissions",
  "unread",
  "preview",
  "lastMessage",
  "pullRequest",
  "pullRequestUrls",
]);

// PrefixFilter retains its items and indexes when an update changes only rows it drops.
// Keep the final projection as well, so a streamed reply does not copy or compare the prompt
// history on every snapshot. The leading rows are independent inputs to the projection.
const projectedComposerRows = new WeakMap<
  readonly AcpmuxRow[],
  {
    from: readonly number[];
    first: AcpmuxRow;
    started: number;
    firstStarted: AcpmuxRow | undefined;
    rows: AcpmuxRow[];
  }
>();

/// The rows the composer reads (Composer.tsx, ComposerPickers.tsx): the first row and the first past the
/// chat's start (so "no rows" and "started" read the same), every prompt the person sent, every queued
/// row, and every failed turn's summary (queuePause.ts). In order, as `rows` has them.
export function composerRows(rows: readonly AcpmuxRow[]): AcpmuxRow[] {
  if (!rows.length) return [];
  // The first row past the chat's start: a few rows in at most.
  let started = 0;
  while (started < rows.length && rows[started]!.kind === "sessionStart") started += 1;
  const first = rows[0]!;
  const firstStarted = rows[started];
  // The prompts, queued rows and failed summaries come from a pass that reads only the rows a
  // snapshot changed (prefixFlatMap.ts): a chat of 7,000 turns no longer reads every row per event.
  const { items, from } = composerReads.read(rows);
  const previous = projectedComposerRows.get(items);
  if (
    previous &&
    previous.from === from &&
    previous.first === first &&
    previous.started === started &&
    previous.firstStarted === firstStarted
  )
    return previous.rows;
  const kept = [first];
  let head = started > 0 && started < rows.length;
  for (let at = 0; at < items.length; at++) {
    const index = from[at]!;
    if (head && index >= started) {
      kept.push(rows[started]!);
      head = false;
    }
    if (index !== 0 && index !== started) kept.push(items[at]!);
  }
  if (head) kept.push(rows[started]!);
  projectedComposerRows.set(items, { from, first, started, firstStarted, rows: kept });
  return kept;
}

/// A row the composer reads wherever it is (composerRows): a prompt, a queued row, a failed turn's summary.
const composerReads = new PrefixFilter<AcpmuxRow>(
  (row) => row.kind === "user" || row.queued !== undefined || (row.kind === "turnSummary" && row.status === "failed"),
);

/// The same member: by identity first, else by value (session-info/sameValue.ts). Identity holds while
/// a turn runs (the client keeps every row and list it did not change), so the value is read only when
/// a member is new. A reconnect is one: the client reads the chat again and builds every row, the
/// summary, the commands and the peers anew with the same contents, and each drew the composer again
/// (Leo, 2026-11-22: "idk if the waiting for agent service nonsense has anything to do with it").
function sameMember(a: unknown, b: unknown): boolean {
  if (Object.is(a, b)) return true;
  if (Array.isArray(a) && Array.isArray(b) && a.length === b.length) {
    let identical = true;
    for (let i = 0; i < a.length; i += 1) {
      if (a[i] !== b[i]) {
        identical = false;
        break;
      }
    }
    if (identical) return true;
  }
  return sameValue(a, b);
}

/// The same chat list for a started chat's composer: entry by entry the same object, or, for a chat
/// other than `shown`, the same chat with only its live fields (`OTHER_CHAT_LIVE`) changed.
export function sameSessions(
  a: readonly AcpmuxSessionEntry[],
  b: readonly AcpmuxSessionEntry[],
  shown: string | undefined,
): boolean {
  if (a === b) return true;
  if (a.length !== b.length) return false;
  for (let index = 0; index < a.length; index++) {
    const before = a[index]!;
    const after = b[index]!;
    if (before === after) continue;
    if (before.sessionId !== after.sessionId) return false;
    // The shown chat's own entry, read again with the same contents (a reconnect), is the same.
    if (before.sessionId === shown) {
      if (!sameValue(before, after)) return false;
      continue;
    }
    for (const key in before) {
      if (!Object.hasOwn(before, key) || OTHER_CHAT_LIVE.has(key)) continue;
      if (!sameValue(before[key as keyof AcpmuxSessionEntry], after[key as keyof AcpmuxSessionEntry])) return false;
    }
    for (const key in after) {
      if (!Object.hasOwn(after, key) || Object.hasOwn(before, key) || OTHER_CHAT_LIVE.has(key)) continue;
      if (!sameValue(undefined, after[key as keyof AcpmuxSessionEntry])) return false;
    }
  }
  return true;
}

/// Whether two views hold the same members (sameMember), key by key. A started chat's (one with rows)
/// `sessions` compare by `sameSessions`; a new chat's in full, since its folder strip and suggested
/// prompt (ComposerContext.tsx, promptSuggestion.ts) read the other chats' recency and pull requests.
export function sameComposerView(a: AcpmuxSnapshot, b: AcpmuxSnapshot): boolean {
  const started = a.rows.length > 0 && b.rows.length > 0;
  let aCount = 0;
  for (const key in a) {
    if (!Object.hasOwn(a, key)) continue;
    aCount += 1;
    if (!Object.hasOwn(b, key)) return false;
    if (key === "sessions" && started) {
      if (!sameSessions(a.sessions, b.sessions, a.sessionId)) return false;
      continue;
    }
    if (!sameMember(a[key as keyof AcpmuxSnapshot], b[key as keyof AcpmuxSnapshot])) return false;
  }
  let bCount = 0;
  for (const key in b) {
    if (Object.hasOwn(b, key)) bCount += 1;
  }
  return aCount === bCount;
}

/// The composer's view of `snapshot`: its rows cut to `composerRows`, its `connection` (which names
/// why the client emitted, a streamed event's kind among them; model.ts `linkUp`) to whether the link
/// is up, which is all the composer could read of it, and the turn's live fields (`TURN_LIVE`) left
/// out. The last view while it holds the same members (sameComposerView), so a snapshot that changed
/// only what the composer does not show leaves it be.
///
/// The composer reads the link only to offer Resume (resumeControl.ts); `readsLink` false (no Resume
/// offered) keeps the view's link up whatever the client says, so a drop and its reconnect ("Waiting
/// for the agent service") leave the view as it was. Down, the client names each step of a reconnect
/// ("disconnected", "connecting…", "connecting (attempt 3)…"): each step is the one "disconnected".
export function composerView(snapshot: AcpmuxSnapshot, readsLink = true): AcpmuxSnapshot {
  const view: AcpmuxSnapshot = {
    ...snapshot,
    rows: composerRows(snapshot.rows),
    connection: !readsLink || linkUp(snapshot.connection) ? "connected" : "disconnected",
  };
  for (const key of TURN_LIVE) delete view[key];
  return view;
}

function createComposerViewCache() {
  let last: { from: AcpmuxSnapshot; readsLink: boolean; view: AcpmuxSnapshot } | undefined;
  return {
    read(snapshot: AcpmuxSnapshot, readsLink: boolean): AcpmuxSnapshot {
      if (last?.from === snapshot && last.readsLink === readsLink) return last.view;
      const next = composerView(snapshot, readsLink);
      const view = last && sameComposerView(last.view, next) ? last.view : next;
      last = { from: snapshot, readsLink, view };
      return view;
    },
  };
}

/// `composerView(snapshot, readsLink)`, the last one returned while it holds the same members.
export function useComposerView(snapshot: AcpmuxSnapshot, readsLink = true): AcpmuxSnapshot {
  const [cache] = useState(createComposerViewCache);
  return cache.read(snapshot, readsLink);
}
