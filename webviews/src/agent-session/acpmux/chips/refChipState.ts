// The state a reference chip's icon shows (pull request or issue), read from the host's cache.
//
// Chips on a page register their links in one batched `link.inspect` (the host prefetches within its
// own GitHub quota and freshness) and then ask the host's cache for each answer, via the same
// `refreshChanges` Session Info uses: at most 64 links per call, each link once a minute. No chip
// calls GitHub or asks per render. While the host says it is still reading, a link is asked again
// at most twice (1.5 s, 4 s), calls to the app and not to GitHub; after that it stays neutral.
import { useEffect, useSyncExternalStore } from "react";
import { githubItemRef } from "./pullRequestCardModel";
import { pullRequestAnswer, subscribePullRequests } from "./pullRequestStore";
import { askPullRequest } from "./pullRequestStore";
import { refreshChanges } from "../session-info/changesStatus";
import { useTranscriptReadOnly } from "../conversation/readOnly";

export type RefChipState = {
  kind: "pull" | "issue";
  /** open, draft, merged, closed, not_planned; undefined while unknown. */
  state?: string;
  title?: string;
};

const RETRY_MS = [1_500, 4_000];
const queued = new Set<string>();
const tries = new Map<string, number>();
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

export function useRefChipState(href: string, enabled: boolean): RefChipState | undefined {
  const item = githubItemRef(href);
  const url = enabled && !useTranscriptReadOnly() ? item?.url : undefined;
  const answer = useSyncExternalStore(
    (listener) => (url ? subscribePullRequests(listener, url) : () => {}),
    () => (url ? pullRequestAnswer(url) : undefined),
    () => undefined,
  );
  useEffect(() => {
    if (url) enqueue(url);
  }, [url]);
  useEffect(() => {
    if (url && (answer === undefined || answer.reading)) retry(url);
  }, [url, answer]);
  if (!item) return undefined;
  const read = answer?.pullRequest;
  return { kind: item.kind, state: read?.state, title: read?.title };
}

/// The glyph name in the icon pack for a reference.
export function refGlyph(kind: "pull" | "issue", state: string | undefined) {
  if (kind === "issue") {
    return state === "closed" ? "git.issue.closed" : state === "not_planned" ? "git.issue.notplanned" : "git.issue";
  }
  if (state === "merged") return "git.pullrequest.merged" as const;
  if (state === "closed") return "git.pullrequest.closed" as const;
  if (state === "draft") return "git.pullrequest.draft" as const;
  return "git.pullrequest" as const;
}
