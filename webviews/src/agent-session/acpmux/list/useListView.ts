// What the anchored list's shell reads besides the engine's frame: the scroller's box, how far the
// bottom stack reaches over it, and the chat's Retry target.

import { observeElementResize, observeElementsResize } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useCallback, useLayoutEffect, useMemo, useRef, useState } from "react";
import { flushSync } from "react-dom";
import { dockClearSpans, dockClearStops } from "../conversation/dockClear";
import { type DockMotionView, watchDockMotion } from "./listDockMotion";
import { type RetryScan, retryScanOf } from "../conversation/turns";
import type { AcpmuxRow } from "../model";
import { DOCK_NOTICE } from "../noticeSlotModel";
import { TRAY_GHOST } from "../subagents/trayMotionModel";

/// The scroller's box. `width` includes the scrollbar's lane (`lane`): rows lay out across it, against
/// the scroller's full width like the composer. `paneWidth` is the pane's own width.
export type ListBox = { height: number; width: number; lane: number; paneWidth: number };

/// The last box a list measured, which the next list's first render starts from.
let lastBox: ListBox = { height: 600, width: 760, lane: 0, paneWidth: 760 };

const sameBox = (a: ListBox, b: ListBox) =>
  a.height === b.height && a.width === b.width && a.lane === b.lane && a.paneWidth === b.paneWidth;

/// A size report is drawn in the frame it arrives in: a state update from an observer would render after
/// that frame's paint, and the rows would sit one frame at the place of the old size (a taller composer
/// over the last row, a shorter view's end below its foot). An effect's own update is drawn at once already.
function drawNow(update: () => void, fromObserver: boolean) {
  if (fromObserver) flushSync(update);
  else update();
}

function observeVisibleResize<T>(
  doc: Document,
  observe: (cb: () => (() => void) | undefined) => () => void,
  read: () => T | undefined,
  same: (a: T, b: T) => boolean,
  commit: (value: T) => void,
): () => void {
  let pending = false;
  let last: T | undefined;
  const apply = (next: T | undefined) => {
    if (next === undefined || (last !== undefined && same(last, next))) return;
    last = next;
    commit(next);
  };
  if (isPageHidden(doc)) pending = true;
  else apply(read());
  let observing = false;
  const stop = observe(() => {
    if (isPageHidden(doc)) {
      pending = true;
      return;
    }
    const next = read();
    if (next === undefined || (last !== undefined && same(last, next))) return;
    return observing ? () => flushSync(() => apply(next)) : () => apply(next);
  });
  observing = true;
  const stopVis = onPageVisibilityChange((hidden) => {
    if (hidden || !pending) return;
    pending = false;
    apply(read());
  }, doc);
  return () => {
    stopVis();
    stop();
  };
}

/// The scroller's box, measured before paint and on every resize.
export function useListBox(ref: React.RefObject<HTMLElement | null>): ListBox {
  const [box, setBox] = useState(() => lastBox);
  useLayoutEffect(() => {
    const node = ref.current;
    if (!node) return;
    const readBox = (): ListBox | undefined => {
      if (node.clientHeight <= 0) return undefined;
      const lane = Math.max(0, node.offsetWidth - node.clientWidth);
      const width = node.clientWidth + lane;
      const shell = node.closest<HTMLElement>(".acpmux-shell")?.clientWidth;
      return { height: node.clientHeight, width, lane, paneWidth: shell && shell > 0 ? shell : width };
    };
    return observeVisibleResize(
      node.ownerDocument,
      (cb) => observeElementResize(node, cb),
      readBox,
      sameBox,
      (next) => {
        lastBox = next;
        setBox((before) => (sameBox(before, next) ? before : next));
      },
    );
  }, [ref]);
  return box;
}

/// The bottom stack over the view: `space` is how far it reaches over the view's foot (the room under
/// the last row), `height` its whole height, `holes` the view mask's stops behind its clear rows.
/// `tray`, `notice` and `card`: of its reach, the running tray's height, the notices' height and the
/// composer card's height, which the room under the last row takes apart (listStackRoom.ts).
/// `queued`: the ids of the prompts its queue draws or folds away, with a space between, and `chat`
/// the chat they were read in: another chat's queue is not this one's.
/// While the prompt field's growth plays, `space`, `height` and `card` are what they are once the
/// field lands (listDockMotion.ts): the room takes the end height once, and no frame of the motion
/// measures another.
export type ListDock = {
  space: number;
  height: number;
  holes: string;
  tray: number;
  notice: number;
  card: number;
  queued: string;
  chat?: string;
  freeze: () => void;
};

const NO_DOCK: ListDock = {
  space: 0,
  height: 0,
  holes: "",
  tray: 0,
  notice: 0,
  card: 0,
  queued: "",
  freeze: () => {},
};

const sameDock = (a: ListDock, b: ListDock) =>
  a.space === b.space &&
  a.height === b.height &&
  a.holes === b.holes &&
  a.tray === b.tray &&
  a.notice === b.notice &&
  a.card === b.card &&
  a.queued === b.queued &&
  a.chat === b.chat;

/// The prompts that wait in `dock`'s queue: a card each (composer/ComposerQueue.tsx), and the ones its
/// fold hides (`data-folded-ids`), which are still queued.
function dockQueued(dock: HTMLElement): string {
  let out = "";
  const append = (value: string | undefined) => {
    if (value) out = out ? `${out} ${value}` : value;
  };
  for (const card of dock.querySelectorAll<HTMLElement>(".acpmux-queued")) append(card.dataset.promptId);
  for (const list of dock.querySelectorAll<HTMLElement>("[data-folded-ids]")) append(list.dataset.foldedIds);
  return out;
}
const EMPTY_QUEUED: readonly string[] = [];

/// The prompts that wait in chat `chat`'s queue: the ones the stack draws (`ListDock.queued`) and the
/// ones the queue's snapshot lists (`queueIds`: a prompt can be queued with no card). The same array
/// while they are the same. A stack read in another chat draws none of this chat's: switched to a
/// chat with its own queue, the last chat's prompts read as cards that left, and room was kept for
/// them as for sent ones (agent-pane-queue-scroll-bottom, "in a chat switched to").
export function useQueued(
  stack: Pick<ListDock, "queued" | "chat">,
  chat: string | undefined,
  listed: readonly string[] | undefined,
): readonly string[] {
  const drawn = stack.chat === chat ? stack.queued : "";
  return useMemo(() => {
    const listedLen = listed?.length ?? 0;
    if (!drawn && listedLen === 0) return EMPTY_QUEUED;
    if (!drawn && listedLen === 1) return [listed![0]!];
    const seen = new Set<string>();
    const out: string[] = [];
    const add = (id: string) => {
      if (!seen.has(id)) {
        seen.add(id);
        out.push(id);
      }
    };
    for (let start = 0; start < drawn.length;) {
      const space = drawn.indexOf(" ", start);
      const end = space < 0 ? drawn.length : space;
      if (end > start) add(start === 0 && end === drawn.length ? drawn : drawn.slice(start, end));
      if (space < 0) break;
      start = space + 1;
    }
    for (let i = 0; i < listedLen; i += 1) add(listed![i]!);
    return out.length ? out : EMPTY_QUEUED;
  }, [drawn, listed]);
}

/// The running tray in `dock`, at its drawn height while what it opens plays. Not a leaving tray's copy
/// (subagents/trayMotion.tsx), which fades over the stack and takes no room.
export const dockTrayOf = (dock: HTMLElement) =>
  dock.querySelector<HTMLElement>(`:scope > .acpmux-running-tray:not(.${TRAY_GHOST})`);

/// The running tray's share of the stack's height: its box, less what a margin under 0 draws of it
/// over its neighbors. While its crown enters, the box reaches its corner radius down behind the
/// composer under a margin of that much (subagents/crownHat.css `acpmux-crown-settle-in`). Read as
/// the box alone, the tray was that much shorter once its entrance ended, with no change of the
/// stack's reach: a line that left, whose room stayed blank under the rows until the view was still.
function dockTrayHeight(dock: HTMLElement): number {
  const tray = dockTrayOf(dock);
  if (!tray) return 0;
  const style = getComputedStyle(tray);
  const over = Math.min(0, parseFloat(style.marginTop) || 0) + Math.min(0, parseFloat(style.marginBottom) || 0);
  return Math.max(0, tray.getBoundingClientRect().height + over);
}

/// The height of the stack's notices (noticeSlotModel.ts `DOCK_NOTICE`: the host's line, an app notice,
/// Retrying…): each box with its vertical margins.
function dockNoticeHeight(dock: HTMLElement): number {
  let height = 0;
  for (const line of dock.querySelectorAll(DOCK_NOTICE)) {
    const style = getComputedStyle(line);
    height +=
      line.getBoundingClientRect().height + (parseFloat(style.marginTop) || 0) + (parseFloat(style.marginBottom) || 0);
  }
  return height;
}

/// The composer's card in `dock` (composer/ComposerBox), whose lines a send gives back.
const dockCardHeight = (dock: HTMLElement) =>
  dock.querySelector(".acpmux-composer-box")?.getBoundingClientRect().height ?? 0;

/// The bottom stack's reach, measured before paint and whenever the stack or the view resizes. What
/// moves the rows with the stack on a clock that is not the engine's (the prompt field's growth, an
/// ask that comes or goes) is listDockMotion.ts: it says when to measure, and how much the field has
/// yet to grow.
///
/// `chat` and `queueIds`: the chat drawn and its queue's snapshot. Each change of either reads the
/// queue anew in the commit that draws it, and with a queue that changed the stack's reach too. A
/// change that leaves the stack's size as it was (a prompt the fold hides, or one in an opened list
/// whose height is capped, run by another client) runs no size observer: still read as queued, the
/// next resize that shrank the stack took it for a card that left then, and room was kept for it
/// (agent-pane-queue-scroll-bottom, "run elsewhere"; the shipped list's `noteQueue`).
export function useListDock(
  dock: HTMLElement | null | undefined,
  ref: React.RefObject<HTMLElement | null>,
  chat?: string,
  queueIds?: readonly string[],
  list?: DockMotionView,
): ListDock {
  const [measured, setMeasured] = useState(NO_DOCK);
  const freezeRef = useRef<() => void>(() => {});
  const freeze = useCallback(() => freezeRef.current(), []);
  /// The chat drawn, and the mounted stack's queue read (set by the effect below).
  const drawnRef = useRef<{ chat: string | undefined; queue?: () => void }>({ chat });
  useLayoutEffect(() => {
    const view = ref.current;
    const shown = drawnRef.current;
    // On Commit 1 of regular chats, `App.tsx`'s `dock` state callback ref is `null` even though
    // `.acpmux-dock` is already mounted in the DOM; resolve it synchronously so initial layout,
    // `openHold`, and the trajectory rail measure the real bottom stack before first paint, while
    // preserving explicit `dock === undefined` opt-out (e.g. Quick Chat).
    const targetDock =
      dock === null
        ? (view?.closest(".acpmux-main")?.querySelector<HTMLElement>(":scope > .acpmux-dock") ?? null)
        : (dock ?? null);
    if (!targetDock || !view) {
      freezeRef.current = () => {};
      setMeasured(NO_DOCK);
      return;
    }
    let last = NO_DOCK;
    /// `toGrow`: what the prompt field has yet to grow, in px (under 0: to shrink).
    const measure = (fromObserver: boolean, toGrow = 0) => {
      const stack = targetDock.getBoundingClientRect();
      const box = view.getBoundingClientRect();
      const drawn = stack.height > 0 ? Math.max(0, Math.min(stack.height, box.bottom - stack.top)) : 0;
      const space = drawn > 0 ? drawn + toGrow : 0;
      const holes = drawn > 0 ? dockClearStops(dockClearSpans(targetDock, box.bottom)) : "";
      const height = Math.max(0, stack.height) + toGrow;
      // Its parts are read only while it reaches over the view: in the page's flow it is no room.
      const tray = drawn > 0 ? dockTrayHeight(targetDock) : 0;
      const notice = drawn > 0 ? dockNoticeHeight(targetDock) : 0;
      const card = drawn > 0 ? dockCardHeight(targetDock) + toGrow : 0;
      const now = {
        space,
        height,
        holes,
        tray,
        notice,
        card,
        queued: dockQueued(targetDock),
        chat: shown.chat,
        freeze,
      };
      const changed = !sameDock(last, now);
      if (changed) last = now;
      const next = last;
      drawNow(() => setMeasured((before) => (sameDock(before, next) ? before : next)), fromObserver && changed);
    };
    const doc = view.ownerDocument;
    let pendingMeasure = false;
    let pendingSettle = false;
    if (isPageHidden(doc)) pendingMeasure = true;
    else measure(false);
    let toGrow = () => 0;
    let settle = () => {};
    shown.queue = () => {
      if (isPageHidden(doc)) {
        pendingMeasure = pendingSettle = true;
        return;
      }
      if (dockQueued(targetDock) !== last.queued || shown.chat !== last.chat) {
        settle();
        measure(false, toGrow());
      }
    };
    const stopVis = onPageVisibilityChange((hidden) => {
      if (hidden || !pendingMeasure) return;
      pendingMeasure = false;
      if (pendingSettle) {
        pendingSettle = false;
        settle();
      }
      measure(false, toGrow());
    }, doc);
    const unmounted = () => {
      stopVis();
      shown.queue = undefined;
    };
    if (typeof ResizeObserver === "undefined") return unmounted;
    const motion = watchDockMotion(targetDock, view, (yet) => measure(true, yet), list);
    freezeRef.current = motion.freeze;
    toGrow = motion.toGrow;
    settle = motion.settle;
    const stopStack = observeElementResize(targetDock, () => {
      if (isPageHidden(doc)) pendingMeasure = pendingSettle = true;
      else motion.resized();
    });
    const stopView = observeElementResize(view, () => {
      if (isPageHidden(doc)) {
        pendingMeasure = true;
        pendingSettle = true;
      } else {
        motion.settle();
        measure(true, motion.toGrow());
      }
    });
    return () => {
      stopStack();
      stopView();
      motion.stop();
      freezeRef.current = () => {};
      unmounted();
    };
  }, [dock, freeze, ref, list]);
  useLayoutEffect(() => {
    drawnRef.current.chat = chat;
    drawnRef.current.queue?.();
  }, [chat, queueIds]);
  return measured;
}

/// The chat's one Retry (turns.ts `retryScanOf`): the last prompt's reply footer, or the prompt if none.
/// Each scan reads only the rows after those the last scan's rows kept.
class RetryScanner {
  private last: RetryScan | undefined;

  scan(rows: readonly AcpmuxRow[]) {
    this.last = retryScanOf(rows, this.last);
    return this.last.target;
  }
}

/// The ids of the chat's Retry target. They key the context, so a streamed token redraws no prompt or footer.
export function useRetryTarget(rows: readonly AcpmuxRow[]): { promptId?: string; footerId?: string } {
  const [scanner] = useState(() => new RetryScanner());
  const target = useMemo(() => scanner.scan(rows), [scanner, rows]);
  const { promptId, footerId } = target;
  return useMemo(() => ({ promptId, footerId }), [promptId, footerId]);
}

/// The clear line: where what floats over the list's top starts (Jump to new, a subagent view's
/// corner). It is the lower of where the list shows (the scroller's top, plus the part a one-tab
/// pane's row floats over) and the header's bottom, so nothing placed from it reaches the tab strip
/// (https://github.com/manaflow-ai/cmux/issues/40021). Measured only while something floats there
/// (`floats`); a header or scroller that resizes moves the line before paint.
export function useClearTop(ref: React.RefObject<HTMLElement | null>, floats: boolean, topInset: number): number {
  const [clearTop, setClearTop] = useState(topInset);
  useLayoutEffect(() => {
    const scroller = ref.current;
    if (!floats || !scroller) return;
    const header = scroller.parentElement?.querySelector<HTMLElement>(":scope > .acpmux-header") ?? null;
    const readLine = (): number | undefined => {
      if (scroller.clientHeight <= 0 && scroller.clientWidth <= 0 && (!header || header.offsetHeight <= 0)) {
        return undefined;
      }
      const below = header ? header.offsetTop + header.offsetHeight : 0;
      return Math.max(scroller.offsetTop + topInset, below);
    };
    return observeVisibleResize(
      scroller.ownerDocument,
      (cb) => observeElementsResize([scroller, header], cb),
      readLine,
      Object.is,
      (line) => setClearTop((now) => (now === line ? now : line)),
    );
  }, [ref, floats, topInset]);
  return clearTop;
}
