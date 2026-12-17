// The state a reference chip's icon shows (pull request or issue), read from the host's cache.
//
// Chips on a page register their links in one batched `link.inspect` (the host prefetches within its
// own GitHub quota and freshness) and then ask the host's cache for each answer, via the same
// `refreshChanges` Session Info uses: at most 64 links per call, each link once a minute. No chip
// calls GitHub or asks per render. While the host says it is still reading, a link is asked again
// at most twice (1.5 s, 4 s), calls to the app and not to GitHub; after that it stays neutral.
//
// A chip follows its item while it is on the page (Leo 2026-12-16: "the icon itself reflecting the
// mergedness/openness/closedness of stuf"): one page clock for every chip shown registers the
// links that are still open or draft again each minute, so a pull request that merges while its
// chip is on screen turns purple within about a minute. A merged, closed or not-planned item is
// settled and never asked again; the clock stops when the last chip goes or the page is hidden.
import { useEffect, useSyncExternalStore } from "react";
import { githubItemRef } from "./pullRequestCardModel";
import { askPullRequest, pullRequestAnswer, subscribePullRequests } from "./pullRequestStore";
import { issueGlyph, prGlyph } from "./pullRequestCardModel";
import { REGISTER_EVERY_MS, refreshChanges } from "../session-info/changesStatus";
import { useTranscriptReadOnly } from "../conversation/readOnly";
import { visibleInterval } from "../../../ui/pageClock";

export type RefChipState = {
  kind: "pull" | "issue";
  /** open, draft, merged, closed, not_planned; undefined while unknown. */
  state?: string;
  title?: string;
};

const RETRY_MS = [1_500, 4_000];
const queued = new Set<string>();
const tries = new Map<string, number>();
/// Every link a shown chip names, with how many chips name it.
const shown = new Map<string, number>();
let stopClock: (() => void) | undefined;
let scheduled = false;

function flush() {
  scheduled = false;
  const urls = [...queued];
  queued.clear();
  if (urls.length) refreshChanges(urls);
}

function enqueue(url: string) {
  queued.add(url);
  if (scheduled) return;
  scheduled = true;
  queueMicrotask(flush);
}

function retry(url: string) {
  const used = tries.get(url) ?? 0;
  if (used >= RETRY_MS.length) return;
  tries.set(url, used + 1);
  setTimeout(() => askPullRequest(url), RETRY_MS[used]);
}

/// Whether an item in `state` can still change: anything not merged, closed or not planned.
export function refStateLive(state: string | undefined): boolean {
  return state !== "merged" && state !== "closed" && state !== "not_planned";
}

/// The shown links whose item can still change: the ones the next minute registers again.
export function refChipsDue(): string[] {
  return [...shown.keys()].filter((url) => refStateLive(pullRequestAnswer(url)?.pullRequest?.state));
}

function tick() {
  const due = refChipsDue();
  // A fresh minute gets fresh retries, so a read the host is still running is picked up.
  for (const url of due) tries.delete(url);
  if (due.length) refreshChanges(due);
}

/// Follows `url` while a chip shows it; the returned function stops following it.
export function followRefChip(url: string): () => void {
  shown.set(url, (shown.get(url) ?? 0) + 1);
  stopClock ??= visibleInterval("ref-chip-state", tick, REGISTER_EVERY_MS, { subscribers: () => shown.size });
  return () => {
    const left = (shown.get(url) ?? 1) - 1;
    if (left > 0) shown.set(url, left);
    else shown.delete(url);
    if (shown.size === 0) {
      stopClock?.();
      stopClock = undefined;
    }
  };
}

export function useRefChipState(href: string, enabled: boolean): RefChipState | undefined {
  const item = githubItemRef(href);
  const url = enabled && !useTranscriptReadOnly() ? item?.url : undefined;
  const answer = useSyncExternalStore(
    (listener) => (url ? subscribePullRequests(listener, url) : () => {}),
    () => (url ? pullRequestAnswer(url) : undefined),
    () => undefined,
  );
  useEffect(() => {
    if (!url) return;
    enqueue(url);
    return followRefChip(url);
  }, [url]);
  useEffect(() => {
    if (url && (answer === undefined || answer.reading)) retry(url);
  }, [url, answer]);
  if (!item) return undefined;
  const read = answer?.pullRequest;
  return { kind: item.kind, state: read?.state, title: read?.title };
}

/// The glyph name in the icon pack for a reference: the hover card's own (PullRequestCard.tsx).
export function refGlyph(kind: "pull" | "issue", state: string | undefined) {
  return kind === "issue" ? issueGlyph(state) : prGlyph(state);
}
