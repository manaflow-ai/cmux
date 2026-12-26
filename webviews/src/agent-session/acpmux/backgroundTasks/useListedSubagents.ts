// The chat's subagents as acpmux lists them (listedSubagents.ts), read while the Background tasks
// panel is open: once on open and when a turn starts or ends, and again every few seconds while the
// chat works or a listed subagent runs, since a subagent that starts or ends far from the page's rows
// changes nothing the page sees. A chat at rest is not asked again: nothing there can change, and on a
// Cloud machine each read is a packet that wakes the machine its person or its idle pause put to
// sleep, every 4 s for as long as the panel stayed open. One read is a few
// kilobytes whatever the chat's size (acpmux bounds the ended ones), so a closed panel reads none
// and an open one costs the same for a chat of ten subagents or four thousand.
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useEffect, useState } from "react";
import type { ListedSubagent, SubagentListing } from "./listedSubagents";

/// How often an open panel reads the list again while something runs.
export const LISTED_REFRESH_MS = 4000;

export type ListedSubagents = {
  /// Running then ended; undefined until the first read answers, or when acpmux does not list.
  list?: readonly ListedSubagent[];
  /// The first read for this chat has not answered yet: the panel says it loads, not that nothing
  /// runs.
  loading: boolean;
};

const NONE: ListedSubagents = { loading: false };

export function useListedSubagents(
  read: (() => Promise<SubagentListing | undefined>) | undefined,
  open: boolean,
  sessionId: string | undefined,
  working: boolean,
): ListedSubagents {
  const [state, setState] = useState<{ sessionId?: string; listed: ListedSubagents }>({ listed: NONE });
  useEffect(() => {
    if (!open || !read || !sessionId) return;
    let live = true;
    let inFlight = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let last: SubagentListing | undefined;
    let shown: ListedSubagents | undefined;
    setState((was) => (was.sessionId === sessionId ? was : { sessionId, listed: { loading: true } }));
    const clearPending = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const settle = (listing: SubagentListing | undefined) => {
      if (!live) return;
      // An unchanged list keeps its array, so the panel's groups are not derived again.
      if (shown === undefined || !sameSubagentListing(listing, last)) {
        last = listing;
        shown = { list: listing ? [...listing.running, ...listing.ended] : undefined, loading: false };
        setState({ sessionId, listed: shown });
      }
    };
    // A failed read keeps the last list; the first one stops saying it loads.
    const failed = () => {
      if (live)
        setState((was) => (was.listed.loading ? { sessionId, listed: { ...was.listed, loading: false } } : was));
    };
    const once = () => {
      if (!live || inFlight || isPageHidden()) return;
      clearPending();
      inFlight = true;
      read()
        .then(settle, failed)
        .finally(() => {
          inFlight = false;
          // A failed first read is asked again: nothing says yet that the chat rests.
          const rests = !working && last !== undefined && last.running.length === 0;
          if (live && !rests && !isPageHidden()) timer = setTimeout(once, LISTED_REFRESH_MS);
        });
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!live) return;
      if (hidden) {
        clearPending();
      } else if (!inFlight && timer === undefined) {
        once();
      }
    });
    if (!isPageHidden()) once();
    return () => {
      live = false;
      stopVisibility();
      clearPending();
    };
  }, [read, open, sessionId, working]);
  return open && state.sessionId === sessionId ? state.listed : NONE;
}

function sameListedSubagents(a: readonly ListedSubagent[], b: readonly ListedSubagent[]): boolean {
  if (a === b) return true;
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    const l = a[i];
    const r = b[i];
    if (l === r) continue;
    if (
      l.id !== r.id ||
      l.parent !== r.parent ||
      l.title !== r.title ||
      l.state !== r.state ||
      l.background !== r.background ||
      l.kind !== r.kind ||
      l.toolCallId !== r.toolCallId ||
      l.startedAt !== r.startedAt ||
      l.endedAt !== r.endedAt
    ) {
      return false;
    }
  }
  return true;
}

function sameSubagentListing(a: SubagentListing | undefined, b: SubagentListing | undefined): boolean {
  if (a === b) return true;
  if (!a || !b) return false;
  return (
    a.endedOmitted === b.endedOmitted &&
    a.seen === b.seen &&
    sameListedSubagents(a.running, b.running) &&
    sameListedSubagents(a.ended, b.ended)
  );
}
