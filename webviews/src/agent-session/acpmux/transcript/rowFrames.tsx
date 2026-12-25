import { HOOK_RUN } from "../conversation/hookRun";
import React from "react";
import { rowMark, MARK_PROMPT, MARK_INDICATOR, ownMessagesJoin } from "../transcriptGrid";
import { LoadFadeWindow } from "../../shared/loadFade";
import {
  type AcpmuxRow,
  isLineRow,
  isLiveStep,
  prevDrawnRow,
  rowFrameKey,
  nextDrawnRow,
  opensBackgroundTurn,
  isBeforeFooter,
  keepsReplyRoom,
  statusEdge,
  isLastFooter,
  isContinuationFooter,
  hasReplyActions,
  rowPropsWindow,
  SINCE_DIVIDER,
} from "../model";
import { RowFrameCache } from "../conversation/rowFrameCache";
import { settledRowHeight } from "../conversation/settledRowSkip";
import { type ReferenceScope } from "../conversation/bareReferences";
import { BACKGROUND_TURN } from "../conversation/backgroundTurns";
import { isEditRow } from "../turnChanges/sessionRows";
import { LIVE_THINKING, THINKING, WORKED, DATE } from "../conversation/turns";
import { type Folds } from "../conversation/viewFolds";
import { SUBAGENT_DONE, SUBAGENT_STARTED, SUBAGENT_ROW, isRunGroup } from "../subagents/subagentRows";
import { SUBAGENTS } from "../subagents/subagentFold";
import { type NativeRegistry, type OpenDiff } from "../rows/rowProps";
import { NoticeRow } from "../rows/NoticeRow";
import { isRowClone, rowKind } from "../virtualTranscriptModel";
import { type QueueDrawn } from "./drawnHeight";
import { OlderRowFade } from "./OlderRowFade";
import { rowDomId } from "./rowDomId";
import { RowFrame, RowContent } from "./RowFrame";
import { mountsOffscreen, skipsOffscreenRows, entersUnseen, holdsDrawnContent } from "../conversation/offscreenRows";
import { shelvedHeight } from "../conversation/shelvedRows";
import { rowInsetPxOn } from "./RowInsetPx";

/// A row drawn as tool rows: tool calls and thoughts, a background task's or a subagent's end, a
/// compaction, a failover, a policy the harness cannot keep, a hook's run, and the one-line
/// rows drawn on the tool rows' line (model.ts `isLineRow`: another agent's message, a notice, an
/// inbox notice, a report batch's or the waiting group's head), so they all sit one line apart.
const isStepRow = (row: AcpmuxRow | undefined) =>
  row !== undefined &&
  (isLineRow(row) ||
    row.kind === "backgroundTask" ||
    row.kind === SUBAGENT_DONE ||
    row.kind === SUBAGENT_STARTED ||
    row.kind === SUBAGENT_ROW ||
    (row.kind === SUBAGENTS && !isRunGroup(row)) ||
    row.kind === "compaction" ||
    row.kind === "failover" ||
    row.kind === "policyUnenforced" ||
    row.kind === HOOK_RUN ||
    row.kind === "agentPair" ||
    row.kind === BACKGROUND_TURN ||
    (row.kind === "activity" && !isEditRow(row)));

/// A step row by its layout mark: a step row above, or the running turn's line right under one
/// (model.ts `isLiveStep`, which `layoutConversation` marks MARK_STEP), so the live line and its
/// neighbours carry the after-step and before-step classes the layout implies (#31769).
const isStepAt = (rows: readonly AcpmuxRow[], index: number) => {
  const row = rows[index];
  return isStepRow(row) || (row?.below === true && isLiveStep(row, prevDrawnRow(rows, index)));
};

/// Index of `target` (from `prevDrawnRow` / `nextDrawnRow`) scanning from `index`; O(skipped rows).
const prevDrawnIndex = (rows: readonly AcpmuxRow[], index: number, target: AcpmuxRow | undefined): number => {
  if (!target) return -1;
  for (let i = index - 1; i >= 0; i -= 1) if (rows[i] === target) return i;
  return -1;
};
const nextDrawnIndex = (rows: readonly AcpmuxRow[], index: number, target: AcpmuxRow | undefined): number => {
  if (!target) return -1;
  for (let i = index + 1; i < rows.length; i += 1) if (rows[i] === target) return i;
  return -1;
};

/// Gap spanned by a zero-height overlay divider (`DATE`, or `SINCE_DIVIDER` without a recap):
/// the gap above the next row with height > 0, so consecutive zero-height dividers share the same
/// gap instead of reading 0 from each other.
function overlayGapBelow(
  rows: readonly AcpmuxRow[],
  index: number,
  geometry: { gapAt(index: number): number; heightAt(index: number): number },
): number {
  for (let next = index + 1; next < rows.length; next += 1) {
    if (geometry.heightAt(next) > 0) return geometry.gapAt(next);
  }
  return 0;
}

/// The rows array is immutable. Keep the control list by that array and start index so a divider
/// drag does not rescan every settled row under an open Worked-for disclosure on every frame.
const disclosureControlsByRows = new WeakMap<readonly AcpmuxRow[], Map<number, string | undefined>>();

const disclosureControls = (rows: readonly AcpmuxRow[], after: number): string | undefined => {
  let byStart = disclosureControlsByRows.get(rows);
  if (!byStart) {
    byStart = new Map();
    disclosureControlsByRows.set(rows, byStart);
  }
  if (byStart.has(after)) return byStart.get(after);

  const ids: string[] = [];
  for (let index = after; index < rows.length; index += 1) {
    const row = rows[index]!;
    // turnView marks every row copied under an open Worked-for disclosure as settled. This
    // includes assistant commentary before the tool calls; stopping on kind alone left that
    // first commentary row outside aria-controls and made the disclosure target incomplete.
    if (!row.settled) break;
    ids.push(rowDomId(row.id));
  }
  const controls = ids.length > 0 ? ids.join(" ") : undefined;
  byStart.set(after, controls);
  return controls;
};

/// The transcript's own sets of rows that enter, fade in as the chat loads, or fade in from a late
/// page of older history: read when the frames are drawn, so the render reads no ref itself.
export type RowFrameSources = {
  entering: { readonly current: { has(key: string): boolean } };
  loadFade: LoadFadeWindow;
  older: OlderRowFade;
};

/// What `drawRowFrames` draws the mounted rows' frames from: one object a transcript render hands it.
type RowFramesView = {
  rows: readonly AcpmuxRow[];
  mountedRanges: readonly { first: number; last: number }[];
  /// The chat render pipeline experiment (settledRowSkip.ts): settled rows hold their indexed height
  /// while the browser skips them off screen. Rows above `settledBefore` are settled by position.
  skipSettledRows: boolean;
  settledBefore: number;
  geometry: { topAt(index: number): number; gapAt(index: number): number; heightAt(index: number): number };
  /// The content in view, in the geometry's offsets: rows mounted far from it skip their contents
  /// (conversation/offscreenRows.ts). `viewHeight` 0 skips none.
  viewTop: number;
  viewHeight: number;
  /// The view's height for an arrival out of view (`entersUnseen`), where that is not `viewHeight`: a
  /// list that skips no row's contents still draws an arrival under a scrolled-up view in place.
  enterViewHeight?: number;
  /// Rows that end above this offset (the geometry's) are shelved (conversation/shelvedRows.ts);
  /// -Infinity shelves none.
  shelfAbove: number;
  frameKey: string;
  registry: NativeRegistry;
  setSizeRef: React.MutableRefObject<string>;
  rowWidth: number;
  expanded: Folds;
  observer: Pick<ResizeObserver, "observe" | "unobserve" | "disconnect"> | undefined;
  measureRef?: (node: HTMLElement | null) => void;
  queueDrawn: QueueDrawn;
  sentPromptIds: ReadonlySet<string>;
  /// Rows may enter (`RowFrameSources.entering`): not while a session switch loads.
  enters: boolean;
  onEntered: (id: string) => void;
  /// Rows may fade in as the chat loads (`RowFrameSources.loadFade`): not while a session switch loads.
  loadFades: boolean;
  onLoadFaded: (id: string) => void;
  onOlderShown: (id: string) => void;
  activeRowId: string | undefined;
  selectedRows: Pick<ReadonlySet<number>, "has">;
  tabStopId: string | undefined;
  finalFooter: string | undefined;
  onFocus: (id: string) => void;
  onRowKeyDown: (index: number, event: React.KeyboardEvent<HTMLElement>) => void;
  onToggleActivity: (id: string) => void;
  onLoadFold?: (fold: number) => Promise<void>;
  onOpenDiff: OpenDiff | undefined;
  streams: boolean | undefined;
  sessionId: string | undefined;
  githubRepository: string | undefined;
  rowRepositories: ((index: number) => string | undefined) | undefined;
  scopeAt: (index: number) => ReferenceScope | undefined;
  /// Place the running turn's live line (`LIVE_THINKING`) with a composited `transform: translateY(...)`
  /// so it stays directly beneath `Working for` and streaming replies without triggering Chromium CLS.
  compositedLiveLine?: boolean;
};

/// A key no other mounted row has this render: `preferred`, else the row's id, else the id numbered.
/// Two rows sharing a React key (a frame adopted twice, a row listed twice) make React keep the
/// wrong element or leave an orphaned one drawn over the transcript, so a clash never reaches React.
export function uniqueRowKey(used: Set<string>, preferred: string, id: string): string {
  let key = preferred;
  if (used.has(key)) key = id;
  for (let n = 1; used.has(key); n += 1) key = `${id}#${n}`;
  used.add(key);
  return key;
}

/// The stand-ins' elements (conversation/standIns.ts): no class and no children, only the row's box.
export function standInElements(
  rows: readonly AcpmuxRow[],
  ranges: readonly { first: number; last: number }[],
  geometry: { topAt(index: number): number; heightAt(index: number): number },
  frameKey: string,
): React.ReactElement[] {
  const out: React.ReactElement[] = [];
  const insetPx = rowInsetPxOn();
  const used = new Set<string>();
  for (const { first, last } of ranges)
    for (let index = first; index < last && index < rows.length; index += 1)
      out.push(
        <div
          key={`${frameKey}:${uniqueRowKey(used, rows[index]!.id, rows[index]!.id)}`}
          style={{
            position: "absolute",
            // The column's insets on the stand-ins' layer once (RowInsetPx.ts, off by default); else on each.
            left: insetPx ? 0 : "var(--cv-inset)",
            right: insetPx ? 0 : "var(--cv-inset-end, var(--cv-inset))",
            top: geometry.topAt(index),
            height: geometry.heightAt(index),
          }}
        />,
      );
  return out;
}

/// Each mounted row's frame, its props worked out again only when its rows or inputs changed
/// (conversation/rowFrameCache.ts): a streamed token redoes the live row's alone, and React skips
/// every other frame on the element `cache` kept, whatever the rows in view.
export function drawRowFrames(
  cache: RowFrameCache,
  sources: RowFrameSources,
  view: RowFramesView,
): React.ReactElement[] {
  const { rows, geometry } = view;
  const entering = view.enters ? sources.entering.current : undefined;
  const loadFade = view.loadFades ? sources.loadFade : undefined;
  const older = sources.older;
  const skips = view.viewHeight > 0 && skipsOffscreenRows();
  // The screen's height bounds the window's, and reading it forces no layout (innerHeight may).
  const windowHeight = skips ? (window.screen?.height ?? 0) : 0;
  cache.begin([
    view.frameKey,
    view.registry,
    view.rowWidth,
    view.observer,
    view.measureRef,
    view.queueDrawn,
    view.onEntered,
    view.onLoadFaded,
    view.onOlderShown,
    view.onFocus,
    view.onRowKeyDown,
    view.onToggleActivity,
    view.onLoadFold,
    view.onOpenDiff,
    view.streams,
    view.sessionId,
    view.compositedLiveLine,
  ]);
  const rowFrames: React.ReactElement[] = [];
  const used = new Set<string>();
  for (const { first, last } of view.mountedRanges)
    for (let absoluteIndex = first; absoluteIndex < last && absoluteIndex < rows.length; absoluteIndex += 1) {
      const row = rows[absoluteIndex]!;
      const isExpanded = row.foldOpen ?? view.expanded.has(row.id);
      const frameId = uniqueRowKey(used, rowFrameKey(row), row.id);
      const inputs = cache.scratch;
      inputs.index = absoluteIndex;
      inputs.top = geometry.topAt(absoluteIndex);
      inputs.intrinsicHeight = settledRowHeight(view.skipSettledRows, row, absoluteIndex, view.settledBefore, geometry);
      const isZeroHeightOverlay = row.kind === DATE || (row.kind === SINCE_DIVIDER && !row.since?.recap);
      inputs.gapBelow = isZeroHeightOverlay
        ? overlayGapBelow(rows, absoluteIndex, geometry)
        : absoluteIndex + 1 < rows.length
          ? geometry.gapAt(absoluteIndex + 1)
          : 0;
      inputs.expanded = isExpanded;
      inputs.active = view.activeRowId === row.id;
      inputs.selected = view.selectedRows.has(absoluteIndex);
      inputs.tabStop = view.tabStopId === row.id;
      inputs.finalFooter = row.id === view.finalFooter;
      inputs.sendThinking =
        (row.kind === THINKING && row.verbKey !== undefined && view.sentPromptIds.has(row.verbKey)) ||
        (row.kind === WORKED &&
          row.turnPhase === "running" &&
          row.id.startsWith(`${WORKED}-`) &&
          view.sentPromptIds.has(row.id.slice(WORKED.length + 1)));
      inputs.enter = entering?.has(frameId) ?? false;
      inputs.loadFade = loadFade?.fades(row.id) ?? false;
      inputs.shelved = shelvedHeight(inputs.top, geometry.heightAt(absoluteIndex), view.shelfAbove);
      inputs.held = holdsDrawnContent(inputs.top, geometry.heightAt(absoluteIndex), view.viewTop, view.viewHeight);
      inputs.older = older?.has(row.id) ? older : undefined;
      inputs.repository = view.githubRepository ?? view.rowRepositories?.(absoluteIndex);
      inputs.scope = view.scopeAt(absoluteIndex);
      // An open Worked-for row names every row under it (`disclosureControls`), cached by rows.
      const opensDisclosure = row.kind === WORKED && isExpanded;
      // Kept by frame id: the session's `frameKey` is in what every frame shares (`begin`).
      const keptFrame = opensDisclosure ? undefined : cache.take(frameId, rows);
      if (keptFrame) {
        rowFrames.push(keptFrame);
        continue;
      }
      const next = nextDrawnRow(rows, absoluteIndex);
      const prev = prevDrawnRow(rows, absoluteIndex);
      // A field-for-field clone of the row its content last drew keeps that object
      // (`RowFrameCache.drawnRow`): a frame drawn again for its place alone does not draw its content again.
      const drawnBefore = cache.drawnRow(frameId);
      const kind = rowKind(row);
      // Far from the view, a row keeps the content it last drew (`holdsDrawnContent`): a reply
      // streaming below a reader scrolled far up draws its newer tokens once it comes near.
      const contentRow =
        drawnBefore &&
        (isRowClone(drawnBefore, row) || (drawnBefore.id === row.id && rowKind(drawnBefore) === kind && inputs.held))
          ? drawnBefore
          : row;
      const Component = view.registry[kind] ?? NoticeRow;
      const controls = opensDisclosure ? disclosureControls(rows, absoluteIndex + 1) : undefined;
      const stepHere = isStepAt(rows, absoluteIndex);
      const prevIdx = stepHere ? prevDrawnIndex(rows, absoluteIndex, prev) : -1;
      const nextIdx = stepHere ? nextDrawnIndex(rows, absoluteIndex, next) : -1;
      const element = (
        <RowFrame
          // Session-list metadata can arrive after cached rows paint. It must not change their keys
          // (nor a new chat taking its session: `frameSession`); reply bodies fence their own identity
          // and timestamp.
          key={`${view.frameKey}:${frameId}`}
          row={row}
          kind={kind}
          joinsPrevious={(stepHere && prevIdx >= 0 && isStepAt(rows, prevIdx)) || isLiveStep(row, prev)}
          joinsNext={stepHere && nextIdx >= 0 && isStepAt(rows, nextIdx)}
          opensTurn={opensBackgroundTurn(row, prev)}
          beforeFooter={isBeforeFooter(row, next)}
          beforeIndicator={next !== undefined && rowMark(row) === MARK_PROMPT && rowMark(next) === MARK_INDICATOR}
          beforeOwnMessage={
            next !== undefined && rowMark(row) === MARK_PROMPT && rowMark(next) === MARK_PROMPT && ownMessagesJoin()
          }
          replyActions={keepsReplyRoom(row, next)}
          status={statusEdge(row, next, prev)}
          lastFooter={isLastFooter(row, next)}
          finalFooter={inputs.finalFooter}
          continuationFooter={isContinuationFooter(row, next)}
          lastTurn={row.lastTurn === true}
          index={absoluteIndex}
          setSizeRef={view.setSizeRef}
          intrinsicHeight={inputs.intrinsicHeight}
          top={inputs.top}
          compositedTop={view.compositedLiveLine === true && row.id === LIVE_THINKING}
          gapBelow={inputs.gapBelow}
          rowWidth={view.rowWidth}
          expanded={isExpanded}
          observer={view.observer}
          measureRef={view.measureRef}
          queueDrawn={view.queueDrawn}
          sendThinking={inputs.sendThinking}
          enter={inputs.enter}
          onEntered={view.onEntered}
          loadFade={inputs.loadFade}
          shelved={inputs.shelved}
          onLoadFaded={view.onLoadFaded}
          older={inputs.older as OlderRowFade | undefined}
          onOlderShown={view.onOlderShown}
          active={inputs.active}
          selected={inputs.selected}
          tabStop={inputs.tabStop}
          onFocus={view.onFocus}
          onRowKeyDown={view.onRowKeyDown}
          contentType={Component}
          controls={controls}
          onToggleActivity={view.onToggleActivity}
          onOpenDiff={view.onOpenDiff}
          githubRepository={inputs.repository}
          referenceScope={inputs.scope as ReferenceScope | undefined}
          // Read by the frame's first mount only, and not compared (sameRowFrame): no frame draws again
          // for them, and a kept frame's values are the ones it mounted with.
          offscreen={
            skips &&
            mountsOffscreen(inputs.top, geometry.heightAt(absoluteIndex), view.viewTop, view.viewHeight, windowHeight)
          }
          placedHeight={geometry.heightAt(absoluteIndex)}
          // An arrival out of view draws in place (read on the first mount only, like `offscreen`).
          enterUnseen={
            inputs.enter &&
            entersUnseen(
              inputs.top,
              geometry.heightAt(absoluteIndex),
              view.viewTop,
              view.enterViewHeight ?? view.viewHeight,
            )
          }
        >
          <RowContent
            Component={Component}
            liveTools={view.streams}
            row={contentRow}
            replyActions={hasReplyActions(row, next)}
            sessionId={view.sessionId}
            onToggleActivity={view.onToggleActivity}
            onLoadFold={view.onLoadFold}
            onOpenDiff={view.onOpenDiff}
            expanded={isExpanded}
            controls={controls}
            githubRepository={inputs.repository}
          />
        </RowFrame>
      );
      const span = rowPropsWindow(rows, absoluteIndex);
      rowFrames.push(cache.put(frameId, rows, span.first, span.last, element, contentRow));
    }
  cache.end();
  return rowFrames;
}
