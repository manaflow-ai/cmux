// Lightweight, pretext-free row entrance & load-fade classifier for ChatTimeline.
// Reuses cmux's shared LoadFadeWindow, pageReveal entrance gate, and readerScroll hold
// with O(1) per-row lookup and zero timers.
import { LOAD_FADE_CLASS, LoadFadeWindow } from "../../shared/loadFade";
import { entranceAllowed } from "../../shared/pageReveal";
import { rowFrameKey, type AcpmuxRow } from "../model";
import { readerScroll } from "../summary/heldWhileScrolling";

const MAX_LIVE_ENTRANCE_BATCH = 3;
const OPEN_TIMESTAMP_SLACK_MS = 500;

export function isMessagePresentationRow(row: AcpmuxRow): boolean {
  if (row.kind === "assistant") return true;
  if (row.kind === "user") {
    return row.incoming?.kind !== "notice" && row.incoming?.kind !== "hidden";
  }
  return false;
}

function sendPopEnabled(): boolean {
  return typeof document !== "undefined" && document.documentElement.getAttribute("data-send-pop") !== null;
}

export class RowEntranceTracker {
  private sessionId: string | undefined;
  private initialized = false;
  private openAt = 0;
  private firstSeenKey: string | undefined;
  private readonly seenKeys = new Set<string>();
  private readonly classByKey = new Map<string, string>();
  private readonly loadFade = new LoadFadeWindow();

  prepare(sessionId: string | undefined, rows: readonly AcpmuxRow[], loading: boolean): void {
    if (sessionId !== this.sessionId) {
      this.sessionId = sessionId;
      this.initialized = false;
      this.openAt = Date.now();
      this.firstSeenKey = undefined;
      this.seenKeys.clear();
      this.classByKey.clear();
      this.loadFade.clear();
    }

    this.loadFade.phase(loading);

    if (!this.initialized) {
      this.initialized = true;
      this.openAt = Date.now();
      if (rows.length > 0) {
        this.firstSeenKey = rowFrameKey(rows[0]!);
        for (const row of rows) {
          const key = rowFrameKey(row);
          this.seenKeys.add(key);
          this.classByKey.set(key, "");
        }
      }
      return;
    }

    const firstAnchorIdx =
      this.firstSeenKey !== undefined ? rows.findIndex((row) => rowFrameKey(row) === this.firstSeenKey) : -1;
    const newIndices: number[] = [];
    for (let i = 0; i < rows.length; i += 1) {
      const key = rowFrameKey(rows[i]!);
      if (!this.seenKeys.has(key)) newIndices.push(i);
    }
    if (newIndices.length === 0) return;

    const scrolling = readerScroll.read();
    const fadeOpen = this.loadFade.open;
    const allowLive = !scrolling && !fadeOpen && entranceAllowed();
    const bulkUpdate = newIndices.length > MAX_LIVE_ENTRANCE_BATCH;
    const popOn = sendPopEnabled();

    for (const idx of newIndices) {
      const row = rows[idx]!;
      const key = rowFrameKey(row);
      this.seenKeys.add(key);
      const isPrependedAbove = firstAnchorIdx > 0 && idx < firstAnchorIdx;

      if (scrolling) {
        this.classByKey.set(key, "");
        continue;
      }

      if (isPrependedAbove) {
        this.classByKey.set(key, fadeOpen || entranceAllowed() ? "acpmux-row--older" : "");
        continue;
      }

      if (fadeOpen) {
        this.loadFade.arrive(key);
        this.classByKey.set(key, LOAD_FADE_CLASS);
        continue;
      }

      if (!allowLive) {
        this.classByKey.set(key, "");
        continue;
      }

      const freshTimestamp = row.at === undefined || row.at >= this.openAt - OPEN_TIMESTAMP_SLACK_MS;
      if (!freshTimestamp) {
        this.classByKey.set(key, "");
        continue;
      }

      if (bulkUpdate) {
        const isSentPopPrompt = popOn && row.kind === "user" && isMessagePresentationRow(row);
        this.classByKey.set(key, isSentPopPrompt ? "acpmux-row--message-enter" : "");
        continue;
      }

      this.classByKey.set(key, isMessagePresentationRow(row) ? "acpmux-row--message-enter" : "acpmux-row--enter");
    }

    if (this.firstSeenKey === undefined && rows.length > 0) {
      this.firstSeenKey = rowFrameKey(rows[0]!);
    }
  }

  classMap(): ReadonlyMap<string, string> {
    return this.classByKey;
  }

  classFor(row: AcpmuxRow): string {
    return this.classByKey.get(rowFrameKey(row)) ?? "";
  }
}

const entranceTrackers = new WeakMap<object, RowEntranceTracker>();

/** Classifies row entrance classes for one ChatTimeline instance keyed by an immutable token. */
export function classifyRowEntrances(
  token: object,
  sessionId: string | undefined,
  rows: readonly AcpmuxRow[],
  loading: boolean,
): ReadonlyMap<string, string> {
  let tracker = entranceTrackers.get(token);
  if (!tracker) {
    tracker = new RowEntranceTracker();
    entranceTrackers.set(token, tracker);
  }
  tracker.prepare(sessionId, rows, loading);
  return tracker.classMap();
}
