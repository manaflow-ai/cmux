// Renders the virtualized row slice inside MessageScrollerContent with derived structural spacing,
// step-run join metadata, and O(1) element reuse for untouched rows during live streaming.
import { useState, type KeyboardEvent, type ReactElement } from "react";
import type { VirtualItem } from "@tanstack/react-virtual";
import { turnOpener, type ReferenceScope, type ReferenceScopeCache } from "../conversation/bareReferences";
import { BACKGROUND_TURN } from "../conversation/backgroundTurns";
import { HOOK_RUN } from "../conversation/hookRun";
import { THINKING, WORKED, WORKING } from "../conversation/turns";
import type { Folds } from "../conversation/viewFolds";
import {
  hasReplyActions,
  isBeforeFooter,
  isContinuationFooter,
  isLastFooter,
  isLineRow,
  isLiveLine,
  isLiveStep,
  keepsReplyRoom,
  LANE_NOTICE_BATCH,
  nextDrawnRow,
  opensBackgroundTurn,
  PENDING_MESSAGES,
  prevDrawnRow,
  rowFrameKey,
  statusEdge,
  type AcpmuxRow,
} from "../model";
import { NoticeRow } from "../rows/NoticeRow";
import type { NativeRegistry, OpenDiff } from "../rows/rowProps";
import { SUBAGENTS } from "../subagents/subagentFold";
import { isRunGroup, SUBAGENT_DONE, SUBAGENT_ROW, SUBAGENT_STARTED } from "../subagents/subagentRows";
import { isEditRow } from "../turnChanges/sessionRows";
import { rowKind, sameReferenceScope } from "../virtualTranscriptModel";
import type { LiveTailStore } from "./liveTailStore";
import { rowDomId, type RowSelectionState } from "./rowNavigation";
import { rowGapKind } from "./rowSpacing";
import { TimelineRow } from "./TimelineRow";

const isStepRow = (row: AcpmuxRow | undefined) =>
  row !== undefined &&
  (isLineRow(row) ||
    row.kind === PENDING_MESSAGES ||
    row.kind === LANE_NOTICE_BATCH ||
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

const isOwnPromptRow = (row: AcpmuxRow | undefined) =>
  row !== undefined && row.kind === "user" && !row.incoming && row.received === undefined;

const isLiveIndicatorRow = (row: AcpmuxRow | undefined) =>
  row !== undefined && (row.kind === WORKING || row.kind === THINKING || isLiveLine(row));

function disclosureControls(rows: readonly AcpmuxRow[], after: number): string | undefined {
  const ids: string[] = [];
  for (let i = after; i < rows.length; i += 1) {
    const row = rows[i];
    if (!row || !row.settled) break;
    ids.push(rowDomId(row.id));
  }
  return ids.length > 0 ? ids.join(" ") : undefined;
}

export type TimelineRowListProps = {
  virtualItems: readonly VirtualItem[];
  rows: readonly AcpmuxRow[];
  registry: NativeRegistry;
  sessionId?: string;
  streams: boolean;
  liveTailStore?: LiveTailStore;
  expanded: Folds;
  finalFooter: string | undefined;
  selection: RowSelectionState;
  tabStopId: string | undefined;
  entranceClasses: ReadonlyMap<string, string>;
  githubRepository?: string;
  rowRepositories?: (index: number) => string | undefined;
  referenceScopeCache: ReferenceScopeCache;
  scopeOf: (openerId: string) => ReferenceScope | undefined;
  onToggleActivity: (id: string) => void;
  onLoadFold?: (fold: number) => Promise<void>;
  onOpenDiff?: OpenDiff;
  onFocusRow: (id: string) => void;
  onRowKeyDown: (index: number, event: KeyboardEvent<HTMLElement>) => void;
};

type CachedRowEntry = {
  index: number;
  start: number;
  size: number;
  totalCount: number;
  row: AcpmuxRow;
  prev: AcpmuxRow | undefined;
  next: AcpmuxRow | undefined;
  prevIsStep: boolean;
  nextIsStep: boolean;
  Component: unknown;
  sessionId: string | undefined;
  streams: boolean;
  liveTailStore: LiveTailStore | undefined;
  isExpanded: boolean;
  controls: string | undefined;
  isFinalFooter: boolean;
  active: boolean;
  selected: boolean;
  tabStop: boolean;
  entranceClass: string;
  githubRepository: string | undefined;
  referenceScope: ReferenceScope | undefined;
  onToggleActivity: unknown;
  onLoadFold: unknown;
  onOpenDiff: unknown;
  onFocusRow: unknown;
  onRowKeyDown: unknown;
  element: ReactElement;
};

const rowElementCaches = new WeakMap<object, Map<string, CachedRowEntry>>();

function getRowElementCache(token: object): Map<string, CachedRowEntry> {
  let cache = rowElementCaches.get(token);
  if (!cache) {
    cache = new Map();
    rowElementCaches.set(token, cache);
  }
  return cache;
}

function sameCachedRow(cached: CachedRowEntry, next: Omit<CachedRowEntry, "element">): boolean {
  return (
    cached.row === next.row &&
    cached.prev === next.prev &&
    cached.next === next.next &&
    cached.index === next.index &&
    cached.start === next.start &&
    cached.size === next.size &&
    cached.totalCount === next.totalCount &&
    cached.prevIsStep === next.prevIsStep &&
    cached.nextIsStep === next.nextIsStep &&
    cached.Component === next.Component &&
    cached.sessionId === next.sessionId &&
    cached.streams === next.streams &&
    cached.liveTailStore === next.liveTailStore &&
    cached.isExpanded === next.isExpanded &&
    cached.controls === next.controls &&
    cached.isFinalFooter === next.isFinalFooter &&
    cached.active === next.active &&
    cached.selected === next.selected &&
    cached.tabStop === next.tabStop &&
    cached.entranceClass === next.entranceClass &&
    cached.githubRepository === next.githubRepository &&
    cached.onToggleActivity === next.onToggleActivity &&
    cached.onLoadFold === next.onLoadFold &&
    cached.onOpenDiff === next.onOpenDiff &&
    cached.onFocusRow === next.onFocusRow &&
    cached.onRowKeyDown === next.onRowKeyDown &&
    sameReferenceScope(cached.referenceScope, next.referenceScope)
  );
}

function buildRowLookup(
  virtualItems: readonly VirtualItem[],
  rows: readonly AcpmuxRow[],
): ReadonlyMap<string, { row: AcpmuxRow; index: number }> | null {
  const needsLookup = virtualItems.some((item) => {
    const direct = rows[item.index];
    return !direct || rowFrameKey(direct) !== item.key;
  });
  if (!needsLookup) return null;
  const lookup = new Map<string, { row: AcpmuxRow; index: number }>();
  for (let i = 0; i < rows.length; i += 1) {
    lookup.set(rowFrameKey(rows[i]!), { row: rows[i]!, index: i });
  }
  return lookup;
}

function renderCachedRowElements(props: TimelineRowListProps, cache: Map<string, CachedRowEntry>): ReactElement[] {
  const {
    virtualItems,
    rows,
    registry,
    sessionId,
    streams,
    liveTailStore,
    expanded,
    finalFooter,
    selection,
    tabStopId,
    entranceClasses,
    githubRepository,
    rowRepositories,
    referenceScopeCache,
    scopeOf,
    onToggleActivity,
    onLoadFold,
    onOpenDiff,
    onFocusRow,
    onRowKeyDown,
  } = props;
  const rowByKey = buildRowLookup(virtualItems, rows);
  const keepKeys = new Set<string>();
  const elements: ReactElement[] = [];

  for (const virtualItem of virtualItems) {
    const direct = rows[virtualItem.index];
    const resolved =
      direct && rowFrameKey(direct) === virtualItem.key
        ? { row: direct, index: virtualItem.index }
        : rowByKey?.get(String(virtualItem.key));
    if (!resolved) continue;
    const { row, index } = resolved;
    const key = rowFrameKey(row);
    keepKeys.add(key);

    const kind = rowKind(row);
    const Component = registry[kind] ?? NoticeRow;
    const prev = prevDrawnRow(rows, index);
    const next = nextDrawnRow(rows, index);
    const isExpanded = expanded.has(row.id);
    const opensDisclosure = (row.kind === WORKED || row.kind === WORKING) && isExpanded;
    const controls = opensDisclosure ? disclosureControls(rows, index + 1) : undefined;
    const openerId = turnOpener(referenceScopeCache, rows, index);
    const referenceScope: ReferenceScope | undefined = openerId ? scopeOf(openerId) : undefined;
    const rowIsStep = isStepRow(row) || isLiveStep(row, prev);
    const prevPrev = index > 0 ? prevDrawnRow(rows, index - 1) : undefined;
    const prevIsStep = isStepRow(prev) || (prev !== undefined && isLiveStep(prev, prevPrev));
    const nextIsStep = isStepRow(next) || (next !== undefined && isLiveStep(next, row));
    const isFinalFooter = row.kind === "turnSummary" && row.id === finalFooter;
    const active = selection.activeId === row.id;
    const selected = selection.selectedIds.has(row.id);
    const tabStop = tabStopId === row.id;
    const entranceClass = entranceClasses.get(key) ?? "";
    const resolvedRepo = rowRepositories?.(index) ?? githubRepository;

    const entryKey: Omit<CachedRowEntry, "element"> = {
      index: virtualItem.index,
      start: virtualItem.start,
      size: virtualItem.size,
      totalCount: rows.length,
      row,
      prev,
      next,
      prevIsStep,
      nextIsStep,
      Component,
      sessionId,
      streams,
      liveTailStore,
      isExpanded,
      controls,
      isFinalFooter,
      active,
      selected,
      tabStop,
      entranceClass,
      githubRepository: resolvedRepo,
      referenceScope,
      onToggleActivity,
      onLoadFold,
      onOpenDiff,
      onFocusRow,
      onRowKeyDown,
    };

    const cached = cache.get(key);
    if (cached && sameCachedRow(cached, entryKey)) {
      elements.push(cached.element);
      continue;
    }

    const element = (
      <TimelineRow
        key={key}
        virtualItem={virtualItem}
        row={row}
        kind={kind}
        gapKind={rowGapKind(row, next)}
        totalCount={rows.length}
        Component={Component}
        sessionId={sessionId}
        liveTools={streams}
        liveTailStore={liveTailStore}
        expanded={isExpanded}
        controls={controls}
        replyActions={hasReplyActions(row, next) || keepsReplyRoom(row, next)}
        joinsPrevious={rowIsStep && prevIsStep}
        joinsNext={rowIsStep && nextIsStep}
        opensTurn={opensBackgroundTurn(row, prev)}
        beforeFooter={isBeforeFooter(row, next)}
        beforeIndicator={isOwnPromptRow(row) && isLiveIndicatorRow(next)}
        beforeOwnMessage={isOwnPromptRow(row) && isOwnPromptRow(next)}
        status={statusEdge(row, next, prev)}
        lastFooter={isLastFooter(row, next)}
        finalFooter={isFinalFooter}
        continuationFooter={isContinuationFooter(row, next)}
        lastTurn={row.lastTurn === true && !next}
        active={active}
        selected={selected}
        tabStop={tabStop}
        entranceClass={entranceClass}
        githubRepository={resolvedRepo}
        referenceScope={referenceScope}
        onToggleActivity={onToggleActivity}
        onLoadFold={onLoadFold}
        onOpenDiff={onOpenDiff}
        onFocusRow={onFocusRow}
        onRowKeyDown={onRowKeyDown}
      />
    );
    cache.set(key, { ...entryKey, element });
    elements.push(element);
  }

  for (const key of cache.keys()) {
    if (!keepKeys.has(key)) cache.delete(key);
  }

  return elements;
}

export function TimelineRowList(props: TimelineRowListProps) {
  const [cacheToken] = useState<object>(() => ({}));
  return <>{renderCachedRowElements(props, getRowElementCache(cacheToken))}</>;
}
