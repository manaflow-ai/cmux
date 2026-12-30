// A subagent's transcript inside the Background tasks panel (BackgroundTasksPanel.tsx): its replies,
// and between them its work: a stretch of two or more tool calls folds under one quiet line, "Ran 11
// commands, read a file, 2 failed", which opens to its steps, each thought under "Thought process" and
// each call on a line that opens to what it ran and said; a lone call keeps its own line. A running
// call carries its own spinner; the shared one shows only while the agent has no row yet. Claude Code's drill-in, in our type (Leo, 2026-11-09:
// "this claude background tasks thing and being able to click into subagents'/helpers' stuff is really
// good"); before, every call and every thought drew a line of its own (transcriptRuns.experiment.ts
// keeps that as its `lines` arm).
//
// It draws on the click with no blank frame and no jump (Leo, 2026-10-29: "i also like the way it
// just loads in the subagent stuff instantly :("):
// - the rows are the subagent's view acpmux already streamed into the chat's snapshot
//   (`subagentViews`, subagentFold.ts), so the first paint never waits on the daemon;
// - only the newest WINDOW rows mount at first, placed at the bottom (or around the task opened)
//   in a layout effect, before the frame paints; older rows mount a window at a time as the reader
//   scrolls up to the top sentinel, with the scroll offset held so nothing moves;
// - while the reader is at the bottom, a new row keeps them there; scrolled up, at most MOUNTED rows
//   stay mounted as rows stream in, and the bottom sentinel mounts the rest;
// - a workflow agent's transcript (read a page at a time through acpmux) loads its older history from
//   the same top sentinel once every row it has is mounted (`onLoadOlder`), with the offset held too.
// The sentinels' IntersectionObservers (one above the mounted rows, one below a window opened around
// a task) are the only observers here: each disconnects when it fires, once every row on its side is
// mounted, and on unmount.
import { hasIntersectionObserver, observeElementIntersection } from "../../../ui/sharedIntersectionObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { Button } from "../../../ui/Button";
import { memo, useContext, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { experimentArm } from "../../../experiments/experiment";
import { entranceAllowed } from "../../shared/pageReveal";
import { useFold } from "../conversation/fold";
import { Markdown } from "../conversation/Markdown";
import { Bot, Spinner } from "../conversation/icons";
import { toolRunSummary } from "../conversation/toolRunSummary";
import { useT } from "../i18n";
import { useStableHandlers } from "../stableHandlers";
import { Icon } from "../icons/Icon";
import type { AcpmuxActivity, AcpmuxRow } from "../model";
import { SUBAGENTS } from "../subagents/subagentFold";
import {
  WINDOW,
  MOUNTED,
  windowRange,
  NestedAgents,
  runFold,
  carryRange,
  type Range,
  transcriptBlocks,
  type TranscriptBlock,
} from "./subagentTranscriptModel";
import { transcriptRunsLook } from "./transcriptRuns.experiment";
import { cssEscape } from "../../../cssEscape";
/// A tool call's output shown when opened, at most (the full output stays in the transcript).
const OUTPUT_CHARS = 4000;
/// How close to the bottom counts as at the bottom, in px.
const BOTTOM_SLACK = 24;

type Hold = { id?: string; edge: number; fromBottom: number; settled: boolean };

/// The first row the reader sees (its bottom edge below the view's top) and where that edge sits.
function capture(view: HTMLElement, settled: boolean): Hold {
  const fromBottom = view.scrollHeight - view.scrollTop;
  const top = view.getBoundingClientRect().top;
  for (const row of view.querySelectorAll<HTMLElement>("[data-row-id]")) {
    const edge = row.getBoundingClientRect().bottom - top;
    if (edge > 0) return { id: row.dataset.rowId, edge, fromBottom, settled };
  }
  return { edge: 0, fromBottom, settled };
}

/// Puts the held row's bottom edge back where it was; with that row gone, the distance from the bottom.
function restore(view: HTMLElement, hold: Hold) {
  const row = hold.id ? view.querySelector<HTMLElement>(`[data-row-id="${cssEscape(hold.id)}"]`) : null;
  if (!row) {
    view.scrollTop = view.scrollHeight - hold.fromBottom;
    return;
  }
  view.scrollTop += row.getBoundingClientRect().bottom - view.getBoundingClientRect().top - hold.edge;
}

const EMPTY_STRING_SET: ReadonlySet<string> = new Set();
const EMPTY_SUBAGENTS: readonly NonNullable<AcpmuxRow["subagents"]>[number][] = [];
const EMPTY_ITEMS: readonly AcpmuxActivity[] = [];

/// The block that draws row `id`: the row's own, or the run it folded into.
function unitHolding(units: readonly TranscriptBlock[], id: string): string | undefined {
  for (let i = 0; i < units.length; i += 1) {
    const unit = units[i]!;
    if (unit.type === "row") {
      if (unit.id === id) return unit.id;
      continue;
    }
    const rows = unit.rows;
    for (let j = 0; j < rows.length; j += 1) {
      if (rows[j]!.id === id) return unit.id;
    }
  }
  return undefined;
}

/// A row the transcript drew is gone. Streaming keeps every row where it was and appends below, so the
/// common case is one pass comparing ids in place, with nothing allocated; only rows that moved build a
/// set.
function rowsRemoved(prev: readonly AcpmuxRow[], next: readonly AcpmuxRow[]): boolean {
  if (next.length < prev.length) return true;
  let index = 0;
  while (index < prev.length && prev[index]!.id === next[index]!.id) index += 1;
  if (index === prev.length) return false;
  const ids = new Set<string>();
  for (let i = 0; i < next.length; i += 1) ids.add(next[i]!.id);
  for (let i = index; i < prev.length; i += 1) {
    if (!ids.has(prev[i]!.id)) return true;
  }
  return false;
}

function isRunBlockOpen(
  block: Extract<TranscriptBlock, { type: "run" }>,
  opened: ReadonlySet<string>,
  shut: ReadonlySet<string>,
  look: string,
  lastRun: string | undefined,
): boolean {
  const rows = block.rows;
  if (shut.size > 0) {
    for (let i = 0; i < rows.length; i += 1) {
      if (shut.has(rows[i]!.id)) return false;
    }
  }
  if (opened.size > 0) {
    for (let i = 0; i < rows.length; i += 1) {
      if (opened.has(rows[i]!.id)) return true;
    }
  }
  return look === "live" && block.running && block.id === lastRun;
}

/// A block the transcript drew starts somewhere else now, or a block before the newest changed what it
/// holds (a fold, rows read in above): the window's indices no longer name the same rows.
function blocksMoved(prev: readonly TranscriptBlock[], next: readonly TranscriptBlock[]): boolean {
  if (next.length < prev.length) return true;
  for (let index = 0; index < prev.length; index += 1) {
    const a = prev[index]!;
    const b = next[index]!;
    if (a.id !== b.id || a.type !== b.type) return true;
  }
  return false;
}

/// `current` when `next` mounts the same blocks, so an update that moves nothing renders nothing more.
const sameRange = (current: Range, next: Range): Range =>
  current.start === next.start && current.end === next.end ? current : next;

export function SubagentTranscript({
  rows,
  running,
  anchor,
  onLoadOlder,
  notice,
}: {
  rows: readonly AcpmuxRow[];
  running: boolean;
  /// The row of the task that was opened: the transcript opens on it.
  anchor?: string;
  /// Set while older history can be read (a workflow agent's transcript): reaching the top reads it.
  onLoadOlder?: () => Promise<unknown>;
  /// A line above the rows (a workflow agent's transcript: Loading, or why it is short).
  notice?: string;
}) {
  const scroller = useRef<HTMLDivElement>(null);
  const top = useRef<HTMLDivElement>(null);
  const bottom = useRef<HTMLDivElement>(null);
  // Read once per transcript: the arm is the gallery's override or a dogfood key, never a per-row read.
  const [look] = useState(() => experimentArm(transcriptRunsLook));
  // Which runs the reader opened or shut, by their rows' ids: a run is the same run however the
  // mounted window cuts it, and the task opened from the list opens the run that holds it.
  const [opened, setOpened] = useState<ReadonlySet<string>>(() => (anchor ? new Set([anchor]) : EMPTY_STRING_SET));
  const [shut, setShut] = useState<ReadonlySet<string>>(EMPTY_STRING_SET);
  // The window counts what the transcript draws (transcriptBlocks): a reply, a lone call, or a whole
  // run of work folded under one line, so a long run never leaves the window too short to scroll
  // (two sentinels in view, paging back and forth by themselves). The task opened from the list
  // anchors the window on the block that holds it.
  const units = useMemo(() => transcriptBlocks(rows, runFold(look)), [rows, look]);
  const anchorUnit = anchor === undefined ? undefined : unitHolding(units, anchor);
  const [range, setRange] = useState(() => windowRange(units, anchorUnit));
  // Opened before acpmux streamed any of its rows: the window is taken from the first rows that
  // arrive, so a long transcript still mounts one window, not every row.
  const [seeded, setSeeded] = useState(units.length > 0);
  if (!seeded && units.length > 0) {
    setSeeded(true);
    setRange(windowRange(units, anchorUnit));
  }
  // Rows removed (a workflow agent's transcript read again from a fresh page after its file was cut or
  // replaced: a row the transcript drew is gone): the window is taken again from the new rows, never
  // left past their end. Otherwise the same rows may draw as other blocks: work rows folded into one
  // run as a call streams in, older history read in above the first row, both with rows appended
  // below. carryRange moves each end of the window to the block that now holds its row, so the rows
  // the reader was on stay the ones mounted. A row is the same row by its id: a page that reuses ids
  // for other content reads as the same rows changing, as a streaming update does.
  const atBottom = useRef(anchor === undefined);
  // While the mounted window moves (rows added above, rows unmounted above, older text merged into a
  // row): the row the reader is on and where its bottom edge sat in the view. Each render puts that
  // edge back where it was (a no-op once it is), so nothing the reader sees moves; with that row gone
  // (rows replaced), the distance from the bottom holds instead. `settled` once the rows are in: the
  // next render applies it and lets go.
  const held = useRef<Hold | undefined>(undefined);
  // Scrolled up, the row the reader is on and its edge, taken from their scrolling once a frame: the
  // place a replacement of the rows keeps (`replaced`), read from the rows drawn before it.
  const place = useRef<Hold | undefined>(undefined);
  const cancelPlaceFrame = useRef<(() => void) | null>(null);
  const stopHideFlush = useRef<(() => void) | null>(null);
  // Rows removed: the window is taken again before the paint (the layout effect below), around the
  // reader's row when they were scrolled up.
  const [replaced, setReplaced] = useState(false);
  const [seen, setSeen] = useState(() => ({ rows, units }));
  if (rows !== seen.rows || units !== seen.units) {
    const before = seen;
    setSeen({ rows, units });
    if (rowsRemoved(before.rows, rows)) setReplaced(true);
    else if (before.units.length > 0 && blocksMoved(before.units, units))
      setRange((current) => sameRange(current, carryRange(before.units, units, current)));
  }
  const placed = useRef(false);
  const pendingPlaceCapture = useRef(false);
  const pendingVisibleSync = useRef(false);
  const stopVisibleSync = useRef<(() => void) | null>(null);
  const first = Math.min(range.start, Math.max(0, units.length - 1));
  const last = range.end === undefined || range.end >= units.length ? undefined : range.end;
  const layoutState = useRef({ unitsLength: units.length, anchor, last });
  const blocks = first === 0 && last === undefined ? units : units.slice(first, last);
  const tail = blocks.at(-1);
  const lastRun = tail?.type === "run" ? tail.id : undefined;
  const loadOlder = onLoadOlder;
  const runHandlers = useStableHandlers({
    onToggleRun: (run: Extract<TranscriptBlock, { type: "run" }>, isOpen: boolean) => {
      const runRows = run.rows;
      const without = (set: ReadonlySet<string>) => {
        if (set.size === 0) return set;
        let next: Set<string> | undefined;
        for (let i = 0; i < runRows.length; i += 1) {
          const id = runRows[i]!.id;
          if (set.has(id)) {
            if (!next) next = new Set(set);
            next.delete(id);
          }
        }
        return next ?? set;
      };
      const withIds = (set: ReadonlySet<string>) => {
        const next = new Set(set);
        for (let i = 0; i < runRows.length; i += 1) next.add(runRows[i]!.id);
        return next;
      };
      setOpened((now) => (isOpen ? without(now) : withIds(now)));
      setShut((now) => (isOpen ? withIds(now) : without(now)));
    },
  });

  // Before the first paint: at the bottom, or the opened task's row in view.
  useLayoutEffect(() => {
    layoutState.current = { unitsLength: units.length, anchor, last };
    const view = scroller.current;
    if (!view) return;
    const runSync = (requireConnected: boolean) => {
      const liveView = scroller.current;
      if (!liveView || (requireConnected && !liveView.isConnected) || isPageHidden(liveView.ownerDocument)) return;
      const { unitsLength, anchor: currentAnchor, last: currentLast } = layoutState.current;
      if (!placed.current) {
        if (unitsLength === 0) return;
        placed.current = true;
        const target = currentAnchor
          ? liveView.querySelector<HTMLElement>(`[data-row-id="${cssEscape(currentAnchor)}"]`)
          : null;
        if (target) liveView.scrollTop = Math.max(0, target.offsetTop - liveView.clientHeight / 3);
        else liveView.scrollTop = liveView.scrollHeight;
        return;
      }
      // Flush any rAF-coalesced scroll read or hidden-deferred anchor capture before checking pin-to-bottom or row replacement.
      if (cancelPlaceFrame.current || pendingPlaceCapture.current) {
        const hadFrame = cancelPlaceFrame.current !== null;
        cancelPlaceFrame.current?.();
        cancelPlaceFrame.current = null;
        stopHideFlush.current?.();
        stopHideFlush.current = null;
        pendingPlaceCapture.current = false;
        if (hadFrame)
          atBottom.current = liveView.scrollHeight - liveView.scrollTop - liveView.clientHeight <= BOTTOM_SLACK;
        if (!atBottom.current && held.current === undefined) place.current = capture(liveView, true);
      }
      // The window moved: hold what the reader sees where it was.
      if (held.current !== undefined) {
        restore(liveView, held.current);
        if (held.current.settled) held.current = undefined;
        return;
      }
      if (atBottom.current && currentLast === undefined) liveView.scrollTop = liveView.scrollHeight;
    };
    if (isPageHidden(view.ownerDocument)) {
      if (cancelPlaceFrame.current) {
        cancelPlaceFrame.current();
        cancelPlaceFrame.current = null;
        stopHideFlush.current?.();
        stopHideFlush.current = null;
        if (!atBottom.current) pendingPlaceCapture.current = true;
      }
      const needsSync =
        pendingPlaceCapture.current ||
        (!placed.current && units.length > 0) ||
        held.current !== undefined ||
        (atBottom.current && last === undefined);
      if (needsSync) {
        pendingVisibleSync.current = true;
        if (!stopVisibleSync.current) {
          stopVisibleSync.current = onPageVisibilityChange((hidden) => {
            if (hidden) return;
            const stop = stopVisibleSync.current;
            stopVisibleSync.current = null;
            stop?.();
            if (!pendingVisibleSync.current) return;
            pendingVisibleSync.current = false;
            runSync(true);
          }, view.ownerDocument);
        }
      }
      return;
    }
    pendingVisibleSync.current = false;
    if (stopVisibleSync.current) {
      stopVisibleSync.current();
      stopVisibleSync.current = null;
    }
    runSync(false);
  });

  // The rows were replaced (a fresh page). Scrolled up, the row the reader is on stays in view when it
  // is among the new rows: the window is taken around it and its edge held, never the newest window,
  // which sent the reader to the bottom (Leo, 2026-11-12: "IT JUST [...] SENDS ME TO THE BOTTOM").
  // After the effect above, so the frame drawn with the old window restores nothing.
  useLayoutEffect(() => {
    if (!replaced) return;
    setReplaced(false);
    const hold = atBottom.current ? undefined : place.current;
    const unit = hold?.id === undefined ? undefined : unitHolding(units, hold.id);
    if (hold && unit !== undefined) held.current = { ...hold, settled: true };
    setRange(windowRange(units, unit));
  }, [replaced, units]);

  useEffect(
    () => () => {
      cancelPlaceFrame.current?.();
      cancelPlaceFrame.current = null;
      stopHideFlush.current?.();
      stopHideFlush.current = null;
      stopVisibleSync.current?.();
      stopVisibleSync.current = null;
      pendingVisibleSync.current = false;
      pendingPlaceCapture.current = false;
    },
    [],
  );

  // Rows streaming in keep the mounted units bounded. Following the newest row, once a window's worth
  // has streamed in under the reader, the units above the newest window unmount (the top sentinel
  // brings them back). Scrolled up, the window stops following at MOUNTED units, so nothing above
  // the reader moves; the bottom sentinel mounts the rest as they scroll down.
  useLayoutEffect(() => {
    if (range.end !== undefined || units.length - range.start <= MOUNTED) return;
    setRange(atBottom.current ? { start: units.length - WINDOW } : { start: range.start, end: range.start + MOUNTED });
  }, [units.length, range]);

  // Scrolling up to the top sentinel mounts the window before it, holding the scroll; scrolling
  // down to the bottom one (a window around an anchor) mounts the window after it, and the one
  // that reaches the newest row follows it from then on.
  useEffect(() => {
    const view = scroller.current;
    if (!view || !hasIntersectionObserver(view)) return;
    const stops: Array<() => void> = [];
    const watch = (sentinel: HTMLElement | null, margin: string, grow: () => void) => {
      if (!sentinel) return;
      let stopVisibility: (() => void) | null = null;
      const stopObserver = observeElementIntersection(
        sentinel,
        (entry, stop) => {
          if (!entry.isIntersecting) return;
          stop();
          if (isPageHidden(view.ownerDocument)) {
            if (!stopVisibility) {
              stopVisibility = onPageVisibilityChange((hidden) => {
                if (hidden) return;
                const cancel = stopVisibility;
                stopVisibility = null;
                cancel?.();
                if (view.isConnected && !isPageHidden(view.ownerDocument)) grow();
              }, view.ownerDocument);
            }
            return;
          }
          grow();
        },
        { root: view, rootMargin: margin },
      );
      stops.push(() => {
        stopObserver();
        stopVisibility?.();
        stopVisibility = null;
      });
    };
    // Each move keeps at most MOUNTED units: a window gained at one end unmounts as many at the other.
    if (first > 0)
      watch(top.current, "200px 0px 0px 0px", () => {
        held.current = capture(view, true);
        const start = Math.max(0, first - WINDOW);
        const end = last ?? units.length;
        setRange(end - start > MOUNTED ? { start, end: start + MOUNTED } : { start, end: last });
      });
    else if (loadOlder && units.length > 0)
      watch(top.current, "200px 0px 0px 0px", () => {
        const hold = capture(view, false);
        held.current = hold;
        // The older page's units are set before the read settles, so the render that draws them comes
        // after this: it holds the scroll once more, then lets go.
        void loadOlder()
          .catch(() => undefined)
          .finally(() => {
            hold.settled = true;
          });
      });
    if (last !== undefined)
      watch(bottom.current, "0px 0px 200px 0px", () => {
        held.current = capture(view, true);
        const end = last + WINDOW;
        // The window that reaches the newest row follows it from then on.
        setRange(
          end >= units.length
            ? { start: Math.max(first, units.length - MOUNTED) }
            : { start: Math.max(first, end - MOUNTED), end },
        );
      });
    return () => stops.forEach((stop) => stop());
  }, [first, last, units.length, loadOlder]);

  return (
    <div
      ref={scroller}
      className="acpmux-bg__transcript"
      onScroll={(event) => {
        const view = event.currentTarget;
        if (isPageHidden(view.ownerDocument)) return;
        if (cancelPlaceFrame.current) return;
        const win = view.ownerDocument.defaultView;
        const raf = win?.requestAnimationFrame ?? globalThis.requestAnimationFrame;
        const caf = win?.cancelAnimationFrame ?? globalThis.cancelAnimationFrame;
        const armReturnCapture = () => {
          pendingPlaceCapture.current = true;
          pendingVisibleSync.current = true;
          if (stopVisibleSync.current) return;
          stopVisibleSync.current = onPageVisibilityChange((hidden) => {
            if (hidden) return;
            const stop = stopVisibleSync.current;
            stopVisibleSync.current = null;
            stop?.();
            if (!view.isConnected || isPageHidden(view.ownerDocument)) return;
            if (pendingPlaceCapture.current) {
              pendingPlaceCapture.current = false;
              if (!atBottom.current && held.current === undefined) place.current = capture(view, true);
            }
            if (!pendingVisibleSync.current) return;
            pendingVisibleSync.current = false;
            if (held.current !== undefined) {
              restore(view, held.current);
              if (held.current.settled) held.current = undefined;
            } else if (atBottom.current && layoutState.current.last === undefined) {
              view.scrollTop = view.scrollHeight;
            }
          }, view.ownerDocument);
        };
        const readScroll = () => {
          stopHideFlush.current?.();
          stopHideFlush.current = null;
          if (!view.isConnected) return;
          if (isPageHidden(view.ownerDocument)) {
            if (!atBottom.current) armReturnCapture();
            return;
          }
          pendingPlaceCapture.current = false;
          atBottom.current = view.scrollHeight - view.scrollTop - view.clientHeight <= BOTTOM_SLACK;
          if (!atBottom.current) place.current = capture(view, true);
        };
        if (!raf) return readScroll();
        const id = raf(() => {
          cancelPlaceFrame.current = null;
          readScroll();
        });
        cancelPlaceFrame.current = () => caf?.(id);
        // If the page hides before the coalesced scroll frame fires, snapshot `atBottom` right as it
        // hides (before hidden streaming grows `scrollHeight`) and defer `capture()` until return.
        stopHideFlush.current?.();
        stopHideFlush.current = onPageVisibilityChange((hidden) => {
          if (!hidden) return;
          stopHideFlush.current?.();
          stopHideFlush.current = null;
          if (!cancelPlaceFrame.current) return;
          cancelPlaceFrame.current();
          cancelPlaceFrame.current = null;
          if (!view.isConnected) return;
          if (view.clientHeight > 0) {
            atBottom.current = view.scrollHeight - view.scrollTop - view.clientHeight <= BOTTOM_SLACK;
          }
          if (!atBottom.current) armReturnCapture();
        }, view.ownerDocument);
      }}
    >
      {notice && <p className="acpmux-bg__notice">{notice}</p>}
      {(first > 0 || loadOlder) && <div ref={top} className="acpmux-bg__sentinel" aria-hidden="true" />}
      {blocks.map((block) => {
        if (block.type === "row")
          return <TranscriptRow key={block.row.id} row={block.row} version={block.row.version} />;
        const isOpen = isRunBlockOpen(block, opened, shut, look, lastRun);
        return <RunLine key={block.id} run={block} open={isOpen} onToggle={runHandlers.onToggleRun} />;
      })}
      {last !== undefined && <div ref={bottom} className="acpmux-bg__sentinel" aria-hidden="true" />}
      {/* A spinner of its own only while nothing else shows the agent works: a running call carries its
          own, and an empty spinner-only row under the last one said nothing (Leo, 2026-11-24). */}
      {running && last === undefined && units.length === 0 && !notice && (
        <div className="acpmux-bg__working">
          <Spinner size={14} loading />
        </div>
      )}
    </div>
  );
}

/// One row, redrawn only when its version moves or its reply settles.
const TranscriptRow = memo(
  function TranscriptRow({ row }: { row: AcpmuxRow; version: number }) {
    if (row.kind === "assistant" && row.text)
      return (
        <div className="acpmux-bg__reply" data-row-id={row.id}>
          <Markdown streaming={row.streaming === true} messageAt={row.at}>
            {row.text}
          </Markdown>
        </div>
      );
    if (row.kind === "user" && row.text)
      return (
        <p className="acpmux-bg__prompt" data-row-id={row.id}>
          {row.text}
        </p>
      );
    if (row.kind === SUBAGENTS)
      return (
        <div data-row-id={row.id}>
          {(row.subagents ?? EMPTY_SUBAGENTS).map((agent) => (
            <NestedAgent
              key={agent.id}
              id={agent.id}
              name={agent.task?.trim() || agent.name}
              running={agent.state === "running" && !(agent.kind === "workflow" && agent.paused)}
              // A workflow has no transcript of its own (its agents' are listed in the panel).
              opens={agent.kind !== "workflow"}
            />
          ))}
        </div>
      );
    const items = row.items ?? EMPTY_ITEMS;
    if (items.length === 0) return null;
    return (
      <div data-row-id={row.id}>
        {items.map((item, index) =>
          item.kind === "thought" ? (
            <Thought key={index} text={item.text} />
          ) : item.kind === "tool" && item.tool ? (
            <ToolLine key={item.tool.id} item={item} />
          ) : null,
        )}
      </div>
    );
  },
  // A reply settles (`streaming` goes false) without a new version when its agent completes.
  (a, b) => a.row.id === b.row.id && a.version === b.version && a.row.streaming === b.row.streaming,
);

/// A run of work between two replies: one quiet line naming what it did, "Ran 11 commands, read a file,
/// 2 failed" (the failures in the danger colour), that opens in place to its steps on the shared fold.
/// Folded, it carries its first row's id, so the panel's scroll hold and the opened task find it.
const RunLine = memo(function RunLine({
  run,
  open,
  onToggle,
}: {
  run: Extract<TranscriptBlock, { type: "run" }>;
  open: boolean;
  onToggle: (run: Extract<TranscriptBlock, { type: "run" }>, open: boolean) => void;
}) {
  const t = useT();
  const { present: foldPresent, ref: foldRef } = useFold(open, entranceAllowed);
  return (
    <div className="acpmux-bg__run" data-run-id={run.id} data-row-id={open ? undefined : run.id}>
      <Button
        variant="ghost"
        size="sm"
        type="button"
        className="acpmux-bg__line acpmux-bg__line--fold"
        aria-expanded={open}
        onClick={() => onToggle(run, open)}
      >
        {run.running ? <Spinner size={12} loading /> : null}
        {/* The failures sit outside the summary that ellipsizes: a long summary never cuts them. */}
        <span className="acpmux-bg__run-name">
          <span className="acpmux-bg__label">{toolRunSummary(t, run.items)}</span>
          {run.failed > 0 && (
            <>
              <span className="acpmux-bg__run-sep">{t("toolRun.separator")}</span>
              <span className="acpmux-bg__failed acpmux-bg__run-sep">
                {t("backgroundTasks.failed", { n: run.failed })}
              </span>
            </>
          )}
        </span>
        <Icon name={open ? "disclosure.expanded" : "disclosure.collapsed"} size={12} row />
      </Button>
      {foldPresent && (
        <div ref={foldRef} className="acpmux-bg__run-steps" inert={!open || undefined}>
          {run.rows.map((row) => (
            <TranscriptRow key={row.id} row={row} version={row.version} />
          ))}
        </div>
      )}
    </div>
  );
});

function NestedAgent({ id, name, running, opens }: { id: string; name: string; running: boolean; opens: boolean }) {
  const { open: openAgent, stop } = useContext(NestedAgents);
  const open = opens ? openAgent : undefined;
  return (
    // A list row (BackgroundTasksPanel.tsx ListRow's markup), hung on the list's grid: its glyph in the
    // gutter, its name on the title's column.
    <div className="acpmux-bg__row" data-state={running ? "running" : "done"} data-kind="agent">
      <Button variant="ghost" type="button" className="acpmux-bg__row-open" disabled={!open} onClick={() => open?.(id)}>
        {running ? (
          <Spinner size={12} loading />
        ) : (
          <span className="acpmux-bg__glyph" data-kind="agent" aria-hidden="true">
            <Bot size={14} />
          </span>
        )}
        <span className="acpmux-bg__label">{name}</span>
        {open && (
          <span className="acpmux-bg__chevron" aria-hidden="true">
            <Icon name="disclosure.collapsed" size={12} row />
          </span>
        )}
      </Button>
      {running && stop?.(id, name)}
    </div>
  );
}

function Thought({ text }: { text: string }) {
  const t = useT();
  const [open, setOpen] = useState(false);
  if (!text.trim()) return null;
  return (
    <div className="acpmux-bg__thought">
      <Button
        variant="ghost"
        size="sm"
        type="button"
        className="acpmux-bg__line acpmux-bg__line--fold"
        aria-expanded={open}
        onClick={() => setOpen(!open)}
      >
        <span>{t("backgroundTasks.thought")}</span>
        <Icon name={open ? "disclosure.expanded" : "disclosure.collapsed"} size={12} row />
      </Button>
      {open && <p className="acpmux-bg__thought-text">{text}</p>}
    </div>
  );
}

function ToolLine({ item }: { item: AcpmuxActivity }) {
  const [open, setOpen] = useState(false);
  const call = item.tool!;
  const title = call.description?.trim() || call.title || item.text;
  const ran = call.command ?? call.inputSummary;
  const output = call.output ? call.output.slice(-OUTPUT_CHARS) : undefined;
  const failed = call.status === "failed";
  return (
    <div className="acpmux-bg__tool" data-failed={failed || undefined}>
      <Button
        variant="ghost"
        size="sm"
        type="button"
        className="acpmux-bg__line acpmux-bg__line--fold"
        aria-expanded={open}
        onClick={() => setOpen(!open)}
      >
        {call.status === "in_progress" || call.status === "pending" ? <Spinner size={12} loading /> : null}
        <span className="acpmux-bg__label">{title}</span>
        <Icon name={open ? "disclosure.expanded" : "disclosure.collapsed"} size={12} row />
      </Button>
      {open && (ran || output) && (
        <pre className="acpmux-bg__output">
          {ran && <code className="acpmux-bg__ran">{ran}</code>}
          {output && <code>{output}</code>}
        </pre>
      )}
    </div>
  );
}
