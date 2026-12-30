// What the App has read of each pull request in Session Info's Changes: its title, state (a
// draft included), whether it conflicts, its lines by kind of file, its comments and its failing checks. It all
// comes from the App's one pull request cache (AgentReplyPullRequests, the one the reply links'
// hover cards read): never a GitHub call per row, and no polling of GitHub.
//
// When the list opens or names new pull requests, the page registers them with the host
// (`link.inspect`, sixty-four to a call, the host's bound per request), which reads every stale one
// in one batched GraphQL query and never the same link twice in a minute; then it asks the host
// for each answer (`pr.inspect` with `cached`), a local call that answers from the cache and never
// starts a GitHub read, so no row ever costs a read of its own. While the host says a read is
// running, the page asks it again every WAIT_MS (a call to the App). Each minute the list stays
// open and shown it registers again, so a row the chat no longer touches still follows a merge, a
// push or a new comment: one batched read per minute for the links gone stale. A transcript
// update that names no new pull request does nothing here. Nothing registers or asks while
// Changes is folded, Session Info is closed or the page is hidden; the timers stop when it folds,
// closes or unmounts, and a page shown again waits for the next minute. The header's pull request (the chat folder's, which the App reads live) wins over
// the cache.
import { useEffect, useMemo, useLayoutEffect, useState, useSyncExternalStore } from "react";
import { visibleInterval } from "../../../ui/pageClock";
import { isPageHidden } from "../../../ui/visibleInterval";
import { kindTotals } from "../../../fileKinds";
import { callChipHost } from "../chips/host";
import {
  askPullRequest,
  pullRequestAnswer,
  pullRequestsVersion,
  subscribePullRequests,
  type PullRequestAnswer,
} from "../chips/pullRequestStore";
import type { ChangeKind, SessionInfoPullRequestStatus } from "./changesSectionModel";

/// The most links the host prefetches per `link.inspect` (AgentReplyPullRequests.maximumRegistered,
/// AgentPaneReplyRequest.maximumInspect).
export const REGISTER_BATCH = 64;
/// How long a registration stands: the host's freshness, after which it reads the link again.
export const REGISTER_EVERY_MS = 60_000;
/// How long the page waits before asking the host again while it reads.
const WAIT_MS = 1_500;
const registered = new Map<string, number>();

const hidden = () => typeof document !== "undefined" && isPageHidden();

/// Registers the links not registered in the last minute, REGISTER_BATCH to a call, then asks the host
/// for each one's answer from its cache. Nothing while the page is hidden.
export function refreshChanges(urls: readonly string[], now = Date.now()): void {
  if (hidden()) return;
  // A registration older than a minute is due again anyway, so it need not be kept.
  for (const [url, at] of registered) if (now - at >= REGISTER_EVERY_MS) registered.delete(url);
  const due: string[] = [];
  const dueSet = new Set<string>();
  for (let i = 0; i < urls.length; i += 1) {
    const url = urls[i]!;
    if (!registered.has(url)) {
      due.push(url);
      dueSet.add(url);
    }
  }
  for (let start = 0; start < due.length; start += REGISTER_BATCH) {
    const batch = due.slice(start, start + REGISTER_BATCH);
    for (let i = 0; i < batch.length; i += 1) registered.set(batch[i]!, now);
    void callChipHost("link.inspect", { paths: [], urls: batch }).then(() => {
      for (let i = 0; i < batch.length; i += 1) askPullRequest(batch[i]!);
    });
  }
  // A link registered lately that the page has no answer for yet (another chat registered it).
  for (let i = 0; i < urls.length; i += 1) {
    const url = urls[i]!;
    if (!dueSet.has(url) && !pullRequestAnswer(url)) askPullRequest(url);
  }
}

const BREAKDOWN: Record<string, ChangeKind> = {
  code: "code",
  tests: "tests",
  mocks: "tests",
  evals: "tests",
  docs: "docs",
  generated: "generated",
};

/// One answer as the row reads it; undefined when the host has none.
export function changesStatus(answer: PullRequestAnswer | undefined): SessionInfoPullRequestStatus | undefined {
  const pr = answer?.pullRequest;
  if (!pr) return undefined;
  let failing = 0;
  const checks = pr.checkList;
  for (let i = 0; i < checks.length; i += 1) {
    if (checks[i]!.state === "failed") failing += 1;
  }
  const breakdown: Partial<Record<ChangeKind, { additions: number; deletions: number }>> = {};
  let kindCount = 0;
  const totals = kindTotals(pr.files ?? []);
  for (let i = 0; i < totals.length; i += 1) {
    const total = totals[i]!;
    const kind = BREAKDOWN[total.kind] ?? "code";
    const existing = breakdown[kind];
    if (existing) {
      existing.additions += total.additions;
      existing.deletions += total.deletions;
    } else {
      breakdown[kind] = { additions: total.additions, deletions: total.deletions };
      kindCount += 1;
    }
  }
  const out: SessionInfoPullRequestStatus = { checks: pr.checks.state };
  if (pr.title) out.title = pr.title;
  if (pr.state) out.state = pr.state;
  if (pr.mergeable) out.mergeable = pr.mergeable;
  if (typeof pr.additions === "number" && typeof pr.deletions === "number") {
    out.additions = pr.additions;
    out.deletions = pr.deletions;
  }
  // One kind is the totals again: the hover only helps with two or more.
  if (kindCount > 1) out.breakdown = breakdown;
  if (typeof pr.comments === "number") out.comments = pr.comments;
  if (failing > 0) {
    out.failing = failing;
    // The host's count of those that fail at the base branch's tip too (dimmed on the row).
    if ((pr.checks.failingOnBase ?? 0) > 0) out.failingOnBase = pr.checks.failingOnBase;
  }
  // What the answer says was true when its read began (the host's `readFrom`): a row the chat
  // closed reopens only for a read that began after the close, however long its batch took.
  if (pr.state && typeof answer.readFrom === "number") out.since = answer.readFrom * 1_000;
  return out;
}

export type ChangesStatuses = {
  readonly statuses: Readonly<Record<string, SessionInfoPullRequestStatus>>;
  /// The host is reading one of them now: the page asks again shortly.
  readonly reading: boolean;
  /// One of them has no settled answer yet (none asked for, or the host still reading): a named
  /// pull request may still turn out to be one, so Changes keeps its header.
  readonly unsettled: boolean;
};

const EMPTY: ChangesStatuses = { statuses: {}, reading: false, unsettled: false };
const NO_URLS: readonly string[] = [];

/// The URLs of `pullRequests`, as `held` when they are the same ones in the same order, so a
/// transcript update that names no new pull request keeps the list (and everything keyed on it)
/// and allocates nothing.
export function stableUrls(
  held: readonly string[] | undefined,
  pullRequests: readonly { readonly url: string }[] | undefined,
): readonly string[] {
  const list = pullRequests ?? [];
  if (!list.length) return NO_URLS;
  if (held && held.length === list.length) {
    let same = true;
    for (let i = 0; i < list.length; i += 1) {
      if (list[i]!.url !== held[i]) {
        same = false;
        break;
      }
    }
    if (same) return held;
  }
  const out: string[] = [];
  for (let i = 0; i < list.length; i += 1) out.push(list[i]!.url);
  return out;
}

class UrlsHolder {
  value: readonly string[] = NO_URLS;

  commit(next: readonly string[]): void {
    this.value = next;
  }
}

/// `pullRequests`' URLs, the same array while they name the same pull requests (``stableUrls``).
export function useStableUrls(pullRequests: readonly { readonly url: string }[] | undefined): readonly string[] {
  const [holder] = useState(() => new UrlsHolder());
  const urls = stableUrls(holder.value, pullRequests);
  useLayoutEffect(() => {
    holder.commit(urls);
  }, [holder, urls]);
  return urls;
}
/// The last statuses built, so an unchanged list keeps the object React has, and a render is no
/// pass over the list until the list or one of the store's answers changes.
let cache: {
  key: string;
  version: number;
  answers: readonly (PullRequestAnswer | undefined)[];
  value: ChangesStatuses;
} = { key: "", version: -1, answers: [], value: EMPTY };

function statusesOf(key: string): ChangesStatuses {
  if (!key) return EMPTY;
  const version = pullRequestsVersion();
  if (key === cache.key && version === cache.version) return cache.value;
  const urls = key.split("\n");
  const answers: (PullRequestAnswer | undefined)[] = [];
  let sameAnswers = key === cache.key && urls.length === cache.answers.length;
  for (let i = 0; i < urls.length; i += 1) {
    const answer = pullRequestAnswer(urls[i]!);
    answers.push(answer);
    if (sameAnswers && answer !== cache.answers[i]) sameAnswers = false;
  }
  if (sameAnswers) {
    cache.version = version;
    return cache.value;
  }
  const statuses: Record<string, SessionInfoPullRequestStatus> = {};
  let reading = false;
  let unsettled = false;
  for (let index = 0; index < urls.length; index += 1) {
    const answer = answers[index];
    if (answer === undefined) {
      unsettled = true;
    } else if (answer.reading) {
      reading = true;
      unsettled = true;
    }
    const status = changesStatus(answer);
    if (status) statuses[urls[index]!] = status;
  }
  cache = {
    key,
    version,
    answers,
    value: {
      statuses,
      reading,
      unsettled,
    },
  };
  return cache.value;
}

/// Registers `urls` again every `every` ms while the page is shown, so a row follows its pull
/// request while the chat is quiet. Stops when the returned function runs (the list folded, closed
/// or unmounted); a minute while the page is hidden is skipped, not caught up, and a switch back
/// to the page reads nothing of its own (shared-projections.md): the next minute does.
export function keepChangesFresh(urls: readonly string[], every = REGISTER_EVERY_MS): () => void {
  return visibleInterval("changes-freshness", () => refreshChanges(urls), every);
}

/// What the App's cache has for `urls` while `shown` (Session Info drawn); registered and asked
/// for only while `active` too (Changes unfolded), when the list changes and each minute after.
export function useChangesStatuses(urls: readonly string[], shown: boolean, active: boolean): ChangesStatuses {
  // Joined once per list: `urls` is the same array while the transcript names the same ones.
  const joined = useMemo(() => urls.join("\n"), [urls]);
  const key = shown ? joined : "";
  const live = active ? key : "";
  const read = () => statusesOf(key);
  const value = useSyncExternalStore(subscribePullRequests, read, read);
  const { reading } = value;
  useEffect(() => {
    if (!live) return;
    const list = live.split("\n");
    refreshChanges(list);
    // Each minute while it stays unfolded: the host re-reads the links gone stale, in batches.
    return keepChangesFresh(list);
  }, [live]);
  // While the host reads, ask it again: a call to the App, which answers from its cache.
  useEffect(() => {
    if (!live || !reading) return;
    const list = live.split("\n");
    return visibleInterval(
      "changes-reading",
      () => {
        if (hidden()) return;
        for (let i = 0; i < list.length; i += 1) {
          const url = list[i]!;
          if (pullRequestAnswer(url)?.reading) askPullRequest(url);
        }
      },
      WAIT_MS,
    );
  }, [live, reading]);
  return value;
}

/// The cache's statuses with the header's live read over them, field by field: what the header
/// leaves out (line counts, the breakdown) the cache keeps.
export function withHeader(
  cached: Readonly<Record<string, SessionInfoPullRequestStatus>>,
  header: Readonly<Record<string, SessionInfoPullRequestStatus>>,
): Record<string, SessionInfoPullRequestStatus> {
  let out: Record<string, SessionInfoPullRequestStatus> | undefined;
  for (const url in header) {
    if (!Object.prototype.hasOwnProperty.call(header, url) || url === "__proto__") continue;
    if (!out) out = { ...cached };
    const live = header[url]!;
    const base: SessionInfoPullRequestStatus = { ...cached[url] };
    // The header's checks are the live ones: the cache's failing counts are from an older read
    // (before a push), and the header leaves them out when nothing fails.
    if (live.checks !== undefined) {
      delete base.failing;
      delete base.failingOnBase;
    }
    // Its conflict state is live too, and absent when GitHub has not said: a cached one is older.
    if ("mergeable" in live) delete base.mergeable;
    const target = base as Record<string, unknown>;
    for (const field in live) {
      if (!Object.prototype.hasOwnProperty.call(live, field) || field === "__proto__") continue;
      const value = (live as Record<string, unknown>)[field];
      if (value !== undefined) target[field] = value;
    }
    out[url] = base;
  }
  return out ?? { ...cached };
}

/// Tests start from nothing.
export function resetChangesStatuses(): void {
  registered.clear();
  cache = { key: "", version: -1, answers: [], value: EMPTY };
}
