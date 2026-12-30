// What the host already has about a pull request a card shows (`pr.inspect`, Leo 2026-10-20).
//
// The host keeps the cache and reads gh in the background (AgentReplyPullRequests): a card asks
// the host, which answers at once from what it has, so hovering a link never waits on GitHub —
// a link the host's minute of freshness has run out on gets a background refresh, which is one
// read a minute for that link however often it is hovered, never one per hover.
// Leo's complaint was the opposite: the old card called GitHub per hover and showed "GitHub rate
// limit · resets 9:11 PM" where the pull request should be. Here the answer carries `fetchedAt`
// and the card prints its age ("updated 3 min ago"); a read that fails leaves the last good
// answer in place on the host's side and here.
//
// While the host says a read is running, the page asks it again every ``WAIT_MS`` — a local call
// to the app, never to GitHub — so a card opened before the first read lands fills in by itself.
import { startVisibleInterval } from "../../../ui/visibleInterval";
import { useCallback, useEffect, useSyncExternalStore } from "react";
import type { LinkedPullRequest, PullRequestFile } from "./pullRequestTypes";
import { callChipHost } from "./host";
import { useTranscriptReadOnly } from "../conversation/readOnly";

export type { LinkedPullRequest, PullRequestFile };

/** What the host has for one link: the pull request, and when gh last answered about it. */
export type PullRequestAnswer = {
  readonly pullRequest: LinkedPullRequest | null;
  /** Seconds since 1970; undefined when the host has never had an answer. */
  readonly fetchedAt?: number;
  /** When the read that gave it began, seconds since 1970: what it says was true then. */
  readonly readFrom?: number;
  /** The host is reading it now, so the page asks again shortly. */
  readonly reading: boolean;
  /** Only the host's cache was asked (a chip's ask): a card that opens asks for a read next, so
   * "nothing" here is not yet the host's last word. */
  readonly cacheOnly?: boolean;
};

/** How long the page waits before asking the host again while it reads: a local call, so a read
 *  that lands just after the card opened fills it within a beat, not a second and a half later. */
const WAIT_MS = 400;
const MAX_KEPT = 200;

const answers = new Map<string, PullRequestAnswer>();
const asking = new Set<string>();
/// Links a card asked to read while a cache-only ask (a chip's) was running: read once it settles.
const readAfter = new Set<string>();
const NOOP = () => {};
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;
type LinkSubscribers = { set: Set<() => void>; snapshot: (() => void)[] | null };
const linkListeners = new Map<string, LinkSubscribers>();
/// Bumped by every answer the store takes, so a reader of many links can keep its snapshot until one changes.
let version = 0;

function notifyUrl(url: string) {
  const entry = linkListeners.get(url);
  if (!entry || entry.set.size === 0) return;
  if (entry.set.size === 1) {
    entry.set.values().next().value!();
    return;
  }
  if (entry.snapshot === null) entry.snapshot = Array.from(entry.set);
  const snapshot = entry.snapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
}

function notifyGlobal() {
  if (listeners.size === 0) return;
  if (listeners.size === 1) {
    listeners.values().next().value!();
    return;
  }
  if (listenersSnapshot === null) listenersSnapshot = Array.from(listeners);
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
}

function changedPair(url: string, evicted: string | undefined) {
  version += 1;
  notifyGlobal();
  notifyUrl(url);
  if (evicted !== undefined) notifyUrl(evicted);
}

function changed(urls: readonly string[]) {
  version += 1;
  notifyGlobal();
  for (let i = 0; i < urls.length; i += 1) notifyUrl(urls[i]!);
}

/**
 * Whether two answers say the same thing. `fetchedAt` is when gh last answered about the link, so
 * an unchanged one means unchanged data: the answer object can stay the one React already has,
 * and a poll that learns nothing re-renders no cards.
 */
function same(previous: PullRequestAnswer | undefined, next: PullRequestAnswer): boolean {
  if (!previous) return false;
  if (previous.reading !== next.reading || previous.fetchedAt !== next.fetchedAt) return false;
  if (previous.cacheOnly !== next.cacheOnly) return false;
  // The author's picture loads after the read it belongs to, under the same `fetchedAt`.
  if (previous.pullRequest?.authorAvatar !== next.pullRequest?.authorAvatar) return false;
  return previous.fetchedAt != null || previous.pullRequest === next.pullRequest;
}

/**
 * Asks the host for `url`'s answer from its cache alone (`cached`): a call to the App that never
 * starts a GitHub read, for a reader that registers its links in batches (`link.inspect`). One ask
 * at a time per link.
 */
export function askPullRequest(url: string): void {
  ask(url, true);
}

/**
 * Asks the host for `url` as a card that opens does, on hover intent: the pointer arrived on its
 * link and the card's dwell has only started (Leo 2026-11-08: "we're almost, like, streaming in the
 * first hover preview"). The host answers from its cache and reads GitHub only when its answer is
 * stale, so the read the card needs runs during the dwell and the card opens with it in hand.
 */
export function prefetchPullRequest(url: string): void {
  ask(url);
}

/** How many answers the store has taken; changes exactly when one does. */
export const pullRequestsVersion = (): number => version;

/** What the store has for `url` now; undefined before the host answers. */
export const pullRequestAnswer = (url: string): PullRequestAnswer | undefined => answers.get(url);

function ask(url: string, cached = false) {
  if (asking.has(url)) {
    if (!cached) readAfter.add(url);
    return;
  }
  // A read that starts now covers any read a card was waiting to make.
  if (!cached) readAfter.delete(url);
  asking.add(url);
  let settled = false;
  let evicted: string | undefined;
  void callChipHost("pr.inspect", cached ? { url, cached: true } : { url })
    .then((reply) => {
      const value = (reply ?? {}) as {
        pullRequest?: LinkedPullRequest | null;
        fetchedAt?: unknown;
        readFrom?: unknown;
        reading?: unknown;
      };
      const previous = answers.get(url);
      const pullRequest = value.pullRequest ?? null;
      const fetchedAt = typeof value.fetchedAt === "number" ? value.fetchedAt : previous?.fetchedAt;
      const readFrom = typeof value.fetchedAt === "number" ? value.readFrom : previous?.readFrom;
      const next: {
        pullRequest: LinkedPullRequest | null;
        fetchedAt?: number;
        readFrom?: number;
        reading: boolean;
        cacheOnly?: boolean;
      } = {
        // The host never sends a worse answer than it had; keep ours when it sends none at all.
        pullRequest:
          pullRequest && typeof pullRequest.number === "number" ? pullRequest : (previous?.pullRequest ?? null),
        fetchedAt,
        reading: value.reading === true,
      };
      // When that answer's read began goes with the answer: a reply with no new one keeps ours.
      if (typeof readFrom === "number") next.readFrom = readFrom;
      // Cache-only until a full ask answers: a later cache poll never reopens a settled answer.
      if (cached && (previous?.cacheOnly ?? previous === undefined)) next.cacheOnly = true;
      const answer: PullRequestAnswer = next;
      if (same(previous, answer)) return;
      if (previous !== undefined) answers.delete(url);
      else if (answers.size >= MAX_KEPT) {
        evicted = answers.keys().next().value!;
        answers.delete(evicted);
      }
      answers.set(url, answer);
      settled = true;
    })
    .finally(() => {
      asking.delete(url);
      if (settled) changedPair(url, evicted);
      if (readAfter.delete(url)) ask(url);
    });
}

/** Follows one link, or every answer when no URL is given (Session Info's Changes). */
export function subscribePullRequests(listener: () => void, url?: string): () => void {
  if (url === undefined) {
    listeners.add(listener);
    listenersSnapshot = null;
    return () => {
      if (listeners.delete(listener)) listenersSnapshot = null;
    };
  }
  let entry = linkListeners.get(url);
  if (!entry) {
    entry = { set: new Set<() => void>(), snapshot: null };
    linkListeners.set(url, entry);
  }
  entry.set.add(listener);
  entry.snapshot = null;
  return () => {
    if (entry.set.delete(listener)) entry.snapshot = null;
    if (entry.set.size === 0 && linkListeners.get(url) === entry) linkListeners.delete(url);
  };
}

/**
 * What the host has for the pull request at `url`; asks while `open` (a shown card), and again
 * while the host says it is reading. Undefined before the first answer.
 */
export function usePullRequestAnswer(given: string | undefined, open: boolean): PullRequestAnswer | undefined {
  // Read only (a guest), the owner's host is never asked about a pull request.
  const url = useTranscriptReadOnly() ? undefined : given;
  // The snapshot is the answer itself, not a version counter: a counter leaves the map read
  // outside React's view, and the React Compiler then memoizes a stale answer forever (the card
  // stayed empty in the gallery build). An unchanged link keeps the same object, so this
  // re-renders only when its own answer changes.
  const read = () => (url ? answers.get(url) : undefined);
  const subscribe = useCallback((listener: () => void) => (url ? subscribePullRequests(listener, url) : NOOP), [url]);
  const answer = useSyncExternalStore(subscribe, read, read);
  // No answer yet, or the host is still reading: ask it again until it settles.
  const waiting = answer === undefined || answer.reading;
  // One ask when the card opens…
  useEffect(() => {
    if (url && open) ask(url);
  }, [open, url]);
  // …then again every WAIT_MS only while the host is still reading. Both are calls to the app,
  // which answers from its cache; neither is a call to GitHub.
  useEffect(() => {
    if (!url || !open || !waiting) return;
    return startVisibleInterval(() => ask(url), WAIT_MS);
  }, [open, url, waiting]);
  return answer;
}

/** Tests start from nothing. */
const EMPTY_URLS: readonly string[] = [];

export function resetPullRequestStore(): void {
  const urls = answers.size > 0 ? Array.from(answers.keys()) : EMPTY_URLS;
  answers.clear();
  asking.clear();
  readAfter.clear();
  changed(urls);
}
