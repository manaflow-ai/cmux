// Renders the virtualized row slice inside MessageScrollerContent with derived structural spacing
// and step-run join metadata — zero pretext, zero layout mirrors, zero effects.
import type React from "react";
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
import { rowKind } from "../virtualTranscriptModel";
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
  githubRepository?: string;
  rowRepositories?: (index: number) => string | undefined;
  referenceScopeCache: ReferenceScopeCache;
  scopeOf: (openerId: string) => ReferenceScope | undefined;
  onToggleActivity: (id: string) => void;
  onLoadFold?: (fold: number) => Promise<void>;
  onOpenDiff?: OpenDiff;
  onFocusRow: (id: string) => void;
  onRowKeyDown: (index: number, event: React.KeyboardEvent<HTMLElement>) => void;
};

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

export function TimelineRowList({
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
  githubRepository,
  rowRepositories,
  referenceScopeCache,
  scopeOf,
  onToggleActivity,
  onLoadFold,
  onOpenDiff,
  onFocusRow,
  onRowKeyDown,
}: TimelineRowListProps) {
  const rowByKey = buildRowLookup(virtualItems, rows);

  return (
    <>
      {virtualItems.map((virtualItem) => {
        const direct = rows[virtualItem.index];
        const resolved =
          direct && rowFrameKey(direct) === virtualItem.key
            ? { row: direct, index: virtualItem.index }
            : rowByKey?.get(String(virtualItem.key));
        if (!resolved) return null;
        const { row, index } = resolved;
        const kind = rowKind(row);
        const Component = registry[kind] ?? NoticeRow;
        const prev = prevDrawnRow(rows, index);
        const next = nextDrawnRow(rows, index);
        const gapKind = rowGapKind(row, next);
        const opensDisclosure = (row.kind === WORKED || row.kind === WORKING) && expanded.has(row.id);
        const controls = opensDisclosure ? disclosureControls(rows, index + 1) : undefined;
        const openerId = turnOpener(referenceScopeCache, rows, index);
        const referenceScope: ReferenceScope | undefined = openerId ? scopeOf(openerId) : undefined;
        const rowIsStep = isStepRow(row) || isLiveStep(row, prev);
        const prevPrev = index > 0 ? prevDrawnRow(rows, index - 1) : undefined;
        const prevIsStep = isStepRow(prev) || (prev !== undefined && isLiveStep(prev, prevPrev));
        const nextIsStep = isStepRow(next) || (next !== undefined && isLiveStep(next, row));
        return (
          <TimelineRow
            key={rowFrameKey(row)}
            virtualItem={virtualItem}
            row={row}
            kind={kind}
            gapKind={gapKind}
            totalCount={rows.length}
            Component={Component}
            sessionId={sessionId}
            liveTools={streams}
            liveTailStore={liveTailStore}
            expanded={expanded.has(row.id)}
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
            finalFooter={row.kind === "turnSummary" && row.id === finalFooter}
            continuationFooter={isContinuationFooter(row, next)}
            lastTurn={row.lastTurn === true && !next}
            active={selection.activeId === row.id}
            selected={selection.selectedIds.has(row.id)}
            tabStop={tabStopId === row.id}
            githubRepository={rowRepositories?.(index) ?? githubRepository}
            referenceScope={referenceScope}
            onToggleActivity={onToggleActivity}
            onLoadFold={onLoadFold}
            onOpenDiff={onOpenDiff}
            onFocusRow={onFocusRow}
            onRowKeyDown={onRowKeyDown}
          />
        );
      })}
    </>
  );
}
