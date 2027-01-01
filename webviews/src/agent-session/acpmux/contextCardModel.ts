import { startVisibleInterval } from "../../ui/visibleInterval";
import { useEffect, useState } from "react";
import type { Breakdown } from "./session-info/contextSectionModel";

const MESSAGE_RE = /message/i;
const TOOL_RE = /tool/i;

/// One stretch of the stacked bar, as a share of the whole window (0-100).
export type ContextSegment = {
  kind: "setup" | "conversation" | "used";
  tokens: number;
  percent: number;
};

/// The bar's stretches: the agent's setup and the conversation when the setup is known (and
/// within what is used), else what is used as one. The rest of the track is free. Together they
/// never pass the whole track, even when a harness reports more used than its window.
export function contextSegments(used: number, size: number, setup?: number): ContextSegment[] {
  if (!(size > 0)) return [];
  const out: ContextSegment[] = [];
  let left = 100;
  const push = (kind: ContextSegment["kind"], tokens: number) => {
    if (!(tokens > 0)) return;
    const percent = Math.min(left, Math.max(0, (tokens / size) * 100));
    left -= percent;
    out.push({ kind, tokens, percent });
  };
  if (setup !== undefined && setup > 0 && setup <= used) {
    push("setup", setup);
    push("conversation", used - setup);
  } else {
    push("used", used);
  }
  return out;
}

/// `group`: one of the card's three headline groups, which the card names in the pane's language;
/// a row without one is the harness's own category, drawn under the name it reported.
type CompactGroup = "messages" | "tools" | "system";
type CompactBreakdownRow = { name: string; group?: CompactGroup; tokens: number; share: number; tone: number };

/**
 * Pick the three useful headline categories for the small composer card. Session Info keeps the
 * complete `/context` report; the card only needs enough signal to answer what is using the window.
 */
export function compactBreakdownRows(breakdown: Breakdown): CompactBreakdownRow[] {
  let msgCount = 0;
  let msgTokens = 0;
  let msgShare = 0;
  let toolCount = 0;
  let toolTokens = 0;
  let toolShare = 0;
  let sysCount = 0;
  let sysTokens = 0;
  let sysShare = 0;
  for (let i = 0; i < breakdown.rows.length; i += 1) {
    const row = breakdown.rows[i]!;
    if (row.kind !== "used") continue;
    const isMsg = MESSAGE_RE.test(row.name);
    const isTool = TOOL_RE.test(row.name);
    const rowShare = row.share ?? 0;
    if (isMsg) {
      msgCount += 1;
      msgTokens += row.tokens;
      msgShare += rowShare;
    }
    if (isTool) {
      toolCount += 1;
      toolTokens += row.tokens;
      toolShare += rowShare;
    }
    if (!isMsg && !isTool) {
      sysCount += 1;
      sysTokens += row.tokens;
      sysShare += rowShare;
    }
  }
  const rows: CompactBreakdownRow[] = [];
  if (msgCount > 0) {
    rows.push({ name: "messages", group: "messages", tokens: msgTokens, share: msgShare, tone: rows.length });
  }
  if (toolCount > 0) {
    rows.push({ name: "tools", group: "tools", tokens: toolTokens, share: toolShare, tone: rows.length });
  }
  if (sysCount > 0) {
    rows.push({ name: "system", group: "system", tokens: sysTokens, share: sysShare, tone: rows.length });
  }
  return rows;
}

/// Under this much left, the cache line says it is about to lapse.
export const CACHE_SOON_MS = 60_000;

/// "3:12", or "52:10" for an hour's cache: the time left, rounded up to the second.
export function cacheTimeLeft(ms: number): string {
  const seconds = Math.max(0, Math.ceil(ms / 1000));
  return `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, "0")}`;
}

/// The time until `expiresAt` (unix ms), ticking each second while it is ahead. The tick stops at
/// the expiry, when `expiresAt` changes, and when the card unmounts. Undefined without an expiry.
export function useCacheTimeLeft(expiresAt: number | undefined, now: () => number = Date.now): number | undefined {
  const [at, setAt] = useState(now);
  const [prevExpiresAt, setPrevExpiresAt] = useState(expiresAt);
  if (prevExpiresAt !== expiresAt) {
    setPrevExpiresAt(expiresAt);
    if (expiresAt !== undefined) setAt(now());
  }
  useEffect(() => {
    if (expiresAt === undefined) return;
    const initial = now();
    setAt(initial);
    if (expiresAt <= initial) return;
    return startVisibleInterval(() => {
      const current = now();
      setAt(current);
      if (current >= expiresAt) return false;
    }, 1000);
  }, [expiresAt, now]);
  return expiresAt === undefined ? undefined : Math.max(0, expiresAt - at);
}
