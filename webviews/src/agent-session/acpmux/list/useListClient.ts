// What the anchored list tells the chat's client (direct.ts) of its view, and what it asks of it:
// the rows on screen (the read cursor), the oldest row drawn while following (the client lets go of
// no record under it), the pages of newer history a reader far up let go of, and the way back to the
// latest message when the rows end before it.

import { useCallback, useEffect, useLayoutEffect, useRef, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { noteSendFromLatest } from "../conversation/sendMorph";
import type { AcpmuxRow } from "../model";
import type { PromptHeads } from "../promptHeads";
import type { ListGlide } from "./listEngine";
import type { RowWindow } from "./listPlacement";

/// The rows on screen as the engine reads them (`ListEngine.onScreen`).
export type ListShown = RowWindow & { rows: readonly AcpmuxRow[]; sessionId: string | undefined };

/// The engine as this file reads it.
type ListView = {
  onScreen(): ListShown | undefined;
  readonly following: boolean;
  /// The view rests at the latest row (`ListEngine.atLatest`).
  readonly atLatest?: boolean;
  pin(glide?: ListGlide, path?: string): boolean;
};

/// The rows on screen, told once per range: the same rows of the same commit tell nothing.
export class SeenRows {
  private told: ListShown | undefined;

  /// The rows to tell for `shown`, or undefined when they were told, or nothing is on screen.
  next(shown: ListShown | undefined): readonly AcpmuxRow[] | undefined {
    if (!shown || shown.sessionId === undefined || shown.last <= shown.first) return undefined;
    const told = this.told;
    if (
      told &&
      told.first === shown.first &&
      told.last === shown.last &&
      told.rows === shown.rows &&
      told.sessionId === shown.sessionId
    )
      return undefined;
    this.told = shown;
    return shown.rows.slice(shown.first, shown.last);
  }
}

/// The oldest row drawn while the view follows the latest message, told once per row: null once the
/// view does not follow, or shows nothing.
export class KeepFrom {
  private told: string | null | undefined;

  /// What to tell for `shown`: the row, null for none, or undefined when it was told.
  next(shown: ListShown | undefined, following: boolean): { row: AcpmuxRow | undefined } | undefined {
    const row = following && shown && shown.last > shown.first ? shown.rows[shown.first] : undefined;
    const id = row?.id ?? null;
    if (id === this.told) return undefined;
    this.told = id;
    return { row };
  }
}

/// Rows a chat this short is counted in for the turns it holds.
const COUNTED_ROWS = 64;

/// How many turns are left to load above `rows`, for where a chat shorter than the view rests: at the
/// view's foot while turns come in above it, at the top when it is whole. Undefined: some, their count
/// is not known. History that holds only records before the first turn (`noOlderTurns`), or as many
/// prompts as the chat has, is whole.
export function unloadedTurns(view: {
  rows: readonly AcpmuxRow[];
  canLoadOlder: boolean;
  noOlderTurns: boolean;
  earlier: PromptHeads | undefined;
  promptCount: number | undefined;
}): number | undefined {
  const { rows, canLoadOlder, noOlderTurns, earlier, promptCount } = view;
  if (!canLoadOlder || noOlderTurns) return 0;
  if (earlier && earlier.length > 0) return earlier.length;
  if (promptCount === undefined || rows.length > COUNTED_ROWS) return undefined;
  let held = 0;
  for (const row of rows) if (row.kind === "user" && !row.steer && !row.pending) held += 1;
  return Math.max(0, promptCount - held);
}

/// Whether older turns are left to load above `rows` (`unloadedTurns`).
export const olderTurnsLeft = (view: Parameters<typeof unloadedTurns>[0]): boolean => unloadedTurns(view) !== 0;

export type ListClientProps = {
  sessionId: string | undefined;
  following: boolean;
  canLoadNewer: boolean;
  onSeenRows: ((rows: readonly AcpmuxRow[]) => void) | undefined;
  onKeepFrom: ((rowId: string | null, at?: number) => void) | undefined;
  onLoadNewer: (() => Promise<void>) | undefined;
  onReturnToLatest: (() => Promise<void>) | undefined;
  sends: number;
  focusComposer: (() => void) | undefined;
  /// The list's scroller, for the send's word to the composer's prompt (conversation/sendMorph.ts).
  scroller?: React.RefObject<HTMLElement | null>;
  /// The page is hidden and the list let its rows go (transcript/useHiddenRelease.ts): no row is on
  /// screen, so none is told as seen.
  released?: boolean;
};

/**
 * The list's side of the client. Call it before the effect that hands the engine each commit's frame:
 * a send or a landed return then sets the engine to follow, and that commit's pass puts the view at
 * the end before the frame paints.
 *
 * `viewed` is for the engine's `placed` event, `nearEnd` for its `nearEnd`, and `toLatest` is Jump to
 * latest: to the end of the chat, read first when the rows end before it. Its `glide` is the ride
 * there over rows the list holds; rows read first are cut to. Its `path` names what asked, for the
 * follow trace (followTrace.ts): "jump" unless told. `keepFrom` tells the row to keep from
 * now, for a list that let its rows go: no frame comes to tell it in.
 */
export function useListClient(engine: ListView, props: ListClientProps) {
  const { sessionId, following, canLoadNewer, onSeenRows, onKeepFrom, onReturnToLatest, sends } = props;
  const now = useRef(props);
  useLayoutEffect(() => {
    now.current = props;
  });

  // The rows on screen and the row to keep from, at most once a frame: a scroll that renders nothing
  // still moves them.
  const [seen] = useState(() => new SeenRows());
  const [kept] = useState(() => new KeepFrom());
  const frame = useRef(0);
  const pendingReport = useRef(false);
  const docOf = () =>
    now.current.scroller?.current?.ownerDocument ?? (typeof document === "undefined" ? undefined : document);
  const report = useCallback(() => {
    frame.current = 0;
    if (isPageHidden(docOf())) {
      pendingReport.current = true;
      return;
    }
    pendingReport.current = false;
    const { onSeenRows: tellSeen, onKeepFrom: tellKept, released } = now.current;
    const shown = tellSeen || tellKept ? engine.onScreen() : undefined;
    // A list that let its rows go shows none: the rows its view holds then are not seen.
    if (tellSeen && !released) {
      const rows = seen.next(shown);
      if (rows) tellSeen(rows);
    }
    if (tellKept) {
      const from = kept.next(shown, engine.following);
      if (from) tellKept(from.row?.id ?? null, from.row?.at);
    }
  }, [engine, seen, kept]);
  /// The row to keep from, told now: the oldest row of the view as the engine keeps it. A hidden page
  /// runs no frame, and a reply that streams into it moves the view all the same: told a frame late
  /// (on return), the client would hold every record down from the row the view had as it hid.
  const keepFrom = useCallback(() => {
    const tellKept = now.current.onKeepFrom;
    if (!tellKept) return;
    const from = kept.next(engine.onScreen(), engine.following);
    if (from) tellKept(from.row?.id ?? null, from.row?.at);
  }, [engine, kept]);
  const viewed = useCallback(() => {
    const { onSeenRows: tellSeen, onKeepFrom: tellKept } = now.current;
    if (!tellSeen && !tellKept) return;
    if (isPageHidden(docOf())) {
      pendingReport.current = true;
      return;
    }
    if (frame.current !== 0) return;
    frame.current = requestAnimationFrame(report);
  }, [report]);
  useEffect(() => {
    const doc = docOf();
    const stopVisibility =
      doc && typeof doc.addEventListener === "function"
        ? onPageVisibilityChange((hidden) => {
            if (hidden) {
              if (frame.current !== 0) {
                cancelAnimationFrame(frame.current);
                frame.current = 0;
                pendingReport.current = true;
              }
            } else if (pendingReport.current) {
              pendingReport.current = false;
              viewed();
            }
          }, doc)
        : () => {};
    return () => {
      stopVisibility();
      if (frame.current !== 0) cancelAnimationFrame(frame.current);
      frame.current = 0;
      pendingReport.current = false;
    };
  }, [viewed]);
  // A commit with no pass (the same frame, another callback) still tells a new listener.
  useEffect(() => viewed(), [viewed, onSeenRows, onKeepFrom, sessionId]);

  const nearEnd = useCallback(() => (now.current.canLoadNewer ? now.current.onLoadNewer?.() : undefined), []);

  /// A press of Jump to latest (or a send) while the rows end before the latest message: the newest
  /// page is read first, and the view goes to its end once it is held.
  const pending = useRef<{ focused: boolean; path?: string } | undefined>(undefined);
  const land = useCallback(
    (focused: boolean, glide?: ListGlide, path?: string) => {
      engine.pin(glide, path);
      if (focused) now.current.focusComposer?.();
    },
    [engine],
  );
  const toLatest = useCallback(
    (focused: boolean, glide?: ListGlide, path?: string) => {
      const { canLoadNewer: windowed, onReturnToLatest: read } = now.current;
      if (windowed && read) {
        pending.current = { focused, path };
        void read();
        return;
      }
      land(focused, glide, path);
    },
    [land],
  );
  // Another chat's press does not land in this one.
  useLayoutEffect(() => {
    pending.current = undefined;
  }, [sessionId]);
  useLayoutEffect(() => {
    const waits = pending.current;
    if (canLoadNewer || !waits) return;
    pending.current = undefined;
    land(waits.focused, undefined, waits.path);
  }, [canLoadNewer, land]);

  // The reader scrolled to the end of rows that end before the latest message: the newest page takes
  // the window's place. Only a view that starts to follow counts: a window made while the view still
  // follows (a rail jump, a frame before it scrolls) is not a return.
  const followed = useRef(following);
  useEffect(() => {
    const started = following && !followed.current;
    followed.current = following;
    if (started && canLoadNewer) void onReturnToLatest?.();
  }, [following, canLoadNewer, onReturnToLatest]);

  // The reader sent a prompt: the view goes to the latest message before the frame paints, also from
  // a place scrolled up. Another chat's count is no send in this one.
  const sent = useRef({ sessionId, sends });
  useLayoutEffect(() => {
    const before = sent.current;
    sent.current = { sessionId, sends };
    if (before.sessionId !== sessionId || before.sends === sends) return;
    // Only a prompt sent from the latest row becomes its message in place; sent from anywhere else it
    // fades in where it lands (conversation/sendMorph.ts). Read before the view goes there: after
    // `toLatest` every view follows. The engine still holds the rows drawn before this commit, so a
    // chat that drew none has no latest row to become.
    const node = now.current.scroller?.current;
    if (node) noteSendFromLatest(engine.atLatest === true, node);
    toLatest(false, undefined, "send");
  }, [engine, sessionId, sends, toLatest]);

  return { viewed, nearEnd, toLatest, keepFrom };
}
