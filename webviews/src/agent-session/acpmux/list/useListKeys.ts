// Keyboard focus and row selection on the anchored list: a roving tab stop over the rows, the arrow
// keys, Home and End, Shift for a range, Escape, and copy of the selected rows. The rules are the
// shipped list's (VirtualTranscript.tsx `rowKeyDown`, `focusRow`). The focused row and a range are
// kept as row ids, not nodes: the list mounts a window of rows, and either end can leave it while the
// reader moves. A row that is not mounted is reached through the engine (`scrollToRow`), then focused
// once it is drawn.

import { startTransition, useEffect, useInsertionEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { focusRoute } from "../../../ui/focusRoute";
import { copyTextResult } from "../conversation/clipboard";
import { type RowPresenceHints, rowPresence } from "../conversation/rowPresence";
import { transcriptRangeText } from "../conversation/transcriptCopy";
import { rowsDrawnNow } from "../liveThought";
import type { AcpmuxRow } from "../model";
import { toLatestKey } from "../transcript/rowKeys";
import { useCommittedEvent } from "../useCommittedEvent";
import type { ListEngine } from "./listEngine";
import type { RowWindow } from "./listPlacement";

/// A chat's focused row and selected range, by row id.
type Selection = { session: string; active: string | undefined; range?: { anchorId: string; focusId: string } };

const NO_INDICES: ReadonlySet<number> = new Set();
const NO_IDS: readonly string[] = [];

/// What `drawRowFrames` reads of the keyboard: the focused row, the selected rows, the row that holds
/// the tab stop, and the two handlers every row frame shares (stable, so no frame draws again for them).
export type ListKeys = {
  activeRowId: string | undefined;
  selectedRows: ReadonlySet<number>;
  tabStopId: string | undefined;
  onFocus: (id: string) => void;
  onRowKeyDown: (index: number, event: React.KeyboardEvent<HTMLElement>) => void;
};

/// `toLatest`: what End and Cmd-Down do besides moving focus to the last row (Jump to latest's move).
export function useListKeys(
  engine: Pick<ListEngine, "node" | "scrollToRow">,
  view: {
    rows: readonly AcpmuxRow[];
    sessionId: string | undefined;
    window: RowWindow;
    toLatest: (path?: string) => void;
  },
): ListKeys {
  const { rows, window: mounted, toLatest } = view;
  const session = view.sessionId ?? "";
  const [kept, setKept] = useState<Selection>(() => ({ session, active: rows[0]?.id }));
  // A session can reuse row ids: another chat is drawn fresh in the render that shows it, so a stale
  // focus or range never flashes. The reset below commits after that frame.
  const selection = kept.session === session ? kept : { session, active: rows[0]?.id };
  const { active, range } = selection;
  const latest = useRef(selection);
  useInsertionEffect(() => {
    latest.current = selection;
  });
  /// The row to focus once it is mounted.
  const pending = useRef<string | undefined>(undefined);
  /// Where the tab stop and the range's ends were found last (rowPresence `hints`).
  const hints = useRef<RowPresenceHints>({});
  const stale = kept.session !== session;
  useEffect(() => {
    if (!stale) return;
    pending.current = undefined;
    // Out of the switch's own frame: that render already draws the new chat as reset.
    startTransition(() => setKept((now) => (now.session === session ? now : latest.current)));
  }, [stale, session]);
  // The focused row or an end of the range left the chat: focus goes to the first row, the range goes.
  // Asked only when the answer moves: an update to the same value still costs a render per rows change.
  useEffect(() => {
    const now = latest.current;
    if (now.session !== session) return;
    const presence = rowPresence(rows, now.active, now.range?.anchorId, now.range?.focusId, hints.current);
    const stays = Boolean(now.active) && presence.active;
    const whole = !now.range || (presence.anchor && presence.focus);
    if ((stays || now.active === rows[0]?.id) && whole) return;
    const nextActive = stays ? now.active : rows[0]?.id;
    setKept(whole && now.range ? { session, active: nextActive, range: now.range } : { session, active: nextActive });
  }, [rows, session]);

  const bounds = useMemo(() => {
    if (!range) return undefined;
    let anchor = -1;
    let focus = -1;
    for (let i = 0; i < rows.length; i += 1) {
      const id = rows[i]!.id;
      if (anchor < 0 && id === range.anchorId) anchor = i;
      if (focus < 0 && id === range.focusId) focus = i;
      if (anchor >= 0 && focus >= 0) break;
    }
    if (anchor < 0 || focus < 0) return undefined;
    return { first: Math.min(anchor, focus), last: Math.max(anchor, focus) };
  }, [rows, range]);
  const selectedRows = useMemo(() => {
    if (!bounds) return NO_INDICES;
    const selected = new Set<number>();
    for (let index = bounds.first; index <= bounds.last; index += 1) selected.add(index);
    return selected;
  }, [bounds]);
  const selectedIds = useMemo(
    () => (bounds ? rows.slice(bounds.first, bounds.last + 1).map((row) => row.id) : NO_IDS),
    [rows, bounds],
  );

  /// Focus goes to row `index`. A mounted row takes it now, and the browser brings it into view as for
  /// any focused element. A row outside the mounted window goes to the view's top first, and takes
  /// focus once it is drawn (the effect below).
  const focusRow = (index: number, next: Selection["range"]) => {
    const id = rows[Math.max(0, Math.min(rows.length - 1, index))]?.id;
    if (id === undefined) return;
    setKept(next ? { session, active: id, range: next } : { session, active: id });
    const node = engine.node(id);
    if (node) {
      pending.current = undefined;
      focusRoute(node, "system", "a transcript row mounted");
      return;
    }
    pending.current = id;
    engine.scrollToRow(id);
  };
  useLayoutEffect(() => {
    const node = pending.current === undefined ? undefined : engine.node(pending.current);
    if (!node) return;
    pending.current = undefined;
    // The engine already put the row in view; End's last row is in view at the end of its ride.
    focusRoute(node, "system", "the transcript's pending focus", { preventScroll: true });
  }, [engine, mounted, active]);

  const onRowKeyDown = useCommittedEvent((index: number, event: React.KeyboardEvent<HTMLElement>) => {
    // Buttons and links own their keys. A focused row owns only navigation and copy keys, so selecting
    // prose never toggles a disclosure.
    if (event.target !== event.currentTarget) return;
    if (event.defaultPrevented || event.nativeEvent.isComposing || event.keyCode === 229) return;
    // End and Cmd-Down go to the latest message like Jump to latest; the last row takes the keys, and
    // the streaming reply is followed again.
    if (toLatestKey(event)) {
      event.preventDefault();
      const lastId = rows.at(-1)?.id;
      if (lastId !== undefined) {
        setKept({ session, active: lastId });
        const node = engine.node(lastId);
        if (node) focusRoute(node, "system", "the transcript's pending focus", { preventScroll: true });
        else pending.current = lastId;
      } else if (range) setKept({ session, active });
      toLatest("end-key");
      return;
    }
    const move = event.key === "ArrowDown" ? 1 : event.key === "ArrowUp" ? -1 : 0;
    const jump = event.key === "Home" ? 0 : event.key === "End" ? rows.length - 1 : undefined;
    if (move || jump !== undefined) {
      if (event.metaKey || event.ctrlKey || event.altKey) return;
      event.preventDefault();
      const next = Math.max(0, Math.min(rows.length - 1, jump ?? index + move));
      const nextId = rows[next]?.id;
      if (nextId === undefined) return;
      // Shift extends a range from the row it started on; any other move drops the range.
      focusRow(next, event.shiftKey ? { anchorId: range?.anchorId ?? rows[index]!.id, focusId: nextId } : undefined);
      return;
    }
    if (event.key === "Escape") {
      if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return;
      if (range) {
        event.preventDefault();
        setKept({ session, active });
      }
      return;
    }
    if ((event.metaKey || event.ctrlKey) && !event.altKey && !event.shiftKey && event.key.toLowerCase() === "c") {
      // Selected text is the browser's own copy.
      const native = window.getSelection?.();
      if (native && !native.isCollapsed) return;
      event.preventDefault();
      // What streamed since the last draw (a thought, a running command's output) is in the rows' own
      // stores, not `rows`.
      const text = transcriptRangeText(rowsDrawnNow(rows), selectedIds.length > 0 ? selectedIds : [rows[index]!.id]);
      if (text) void copyTextResult(text);
    }
  });
  // An update on what is kept now, not on this render's: a key's own focus move reports here before
  // the range that key set has rendered.
  const onFocus = useCommittedEvent((id: string) =>
    setKept((now) => {
      if (now.session !== session) return { session, active: id };
      return now.active === id ? now : { ...now, active: id };
    }),
  );

  // The focused row holds the tab stop while it is mounted, else the first mounted row does. A scan of
  // the mounted window alone: this runs on every render of the list.
  let activeMounted = false;
  if (active !== undefined)
    for (let index = mounted.first; index < mounted.last && !activeMounted; index += 1)
      activeMounted = rows[index]?.id === active;
  return {
    activeRowId: active,
    selectedRows,
    tabStopId: activeMounted ? active : rows[mounted.first]?.id,
    onFocus,
    onRowKeyDown,
  };
}
