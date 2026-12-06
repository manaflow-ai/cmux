// Clean, pretext-free transcript row renderer wrapped in shadcn MessageScrollerItem + ChatPrimitives.
// Preserves cmux's row DOM/accessibility contracts, error boundary isolation, and live-row subscriptions
// with zero JS height estimation, zero ResizeObservers, and zero React effects.
import React, { Component as ReactComponent, type ErrorInfo, type ReactNode } from "react";
import type { VirtualItem } from "@tanstack/react-virtual";
import { MessageScrollerItem } from "../../../ui/chat/MessageScroller";
import { Marker } from "../../../ui/chat/ChatPrimitives";
import { rovingTabStopProps } from "../../../ui/listRowKeyboard";
import { DisclosureRow } from "../conversation/transcriptDisclosureModel";
import { ReferenceScopeContext, type ReferenceScope } from "../conversation/bareReferences";
import { isRunPart } from "../conversation/runPartId";
import { DATE } from "../conversation/turns";
import { useT, type Translate } from "../i18n";
import { useLiveLineRow, useLiveOpenRow } from "../liveCallLine";
import { useLiveThoughtRow } from "../liveThought";
import { useLiveToolRow } from "../liveToolOutput";
import { isLineRow, rowFrameKey, SINCE_DIVIDER, type AcpmuxRow, type StatusEdge } from "../model";
import type { OpenDiff, RowProps } from "../rows/rowProps";
import { useLiveTailRow, type LiveTailStore } from "./liveTailStore";
import { rowDomId } from "./rowNavigation";
import { isScrollAnchorRow, type RowGapKind } from "./rowSpacing";

type RowBoundaryState = { id: string; version: number; failed: boolean };

class RowBoundary extends ReactComponent<{ row: AcpmuxRow; children?: ReactNode }, RowBoundaryState> {
  state: RowBoundaryState = { id: this.props.row.id, version: this.props.row.version, failed: false };

  static getDerivedStateFromProps(
    props: { row: AcpmuxRow },
    state: RowBoundaryState,
  ): Partial<RowBoundaryState> | null {
    const { id, version } = props.row;
    return id === state.id && version === state.version ? null : { id, version, failed: false };
  }

  static getDerivedStateFromError(): Partial<RowBoundaryState> {
    return { failed: true };
  }

  componentDidCatch(error: unknown, info: ErrorInfo) {
    console.error("agent pane row failed to draw", {
      row: this.props.row.id,
      kind: this.props.row.kind,
      version: this.props.row.version,
      message: error instanceof Error ? `${error.name}: ${error.message}` : String(error),
      ...(error instanceof Error && error.stack ? { stack: error.stack } : {}),
      ...(info.componentStack ? { componentStack: info.componentStack } : {}),
    });
  }

  render() {
    return this.state.failed ? <UnrenderedRow /> : this.props.children;
  }
}

function UnrenderedRow() {
  const t = useT();
  return (
    <div className="cv-unrendered cv-unrendered--row" role="note" data-row-failed="true">
      <p className="cv-unrendered__note">{t("row.renderFailed")}</p>
    </div>
  );
}

export type RowContentProps = {
  Component: React.ComponentType<RowProps>;
  liveTools?: boolean;
  liveTailStore?: LiveTailStore;
} & RowProps;

function LiveTailRowContent({
  store,
  Component,
  liveTools = false,
  ...props
}: RowContentProps & { store: LiveTailStore }) {
  const tailRow = useLiveTailRow(store, props.row.id, props.row);
  const row = useLiveLineRow(
    useLiveThoughtRow(useLiveToolRow(useLiveOpenRow(tailRow, liveTools), liveTools), liveTools),
    liveTools,
  );
  return (
    <RowBoundary row={row}>
      <Component {...props} row={row} />
    </RowBoundary>
  );
}

function PlainRowContent({ Component, liveTools = false, ...props }: Omit<RowContentProps, "liveTailStore">) {
  const row = useLiveLineRow(
    useLiveThoughtRow(useLiveToolRow(useLiveOpenRow(props.row, liveTools), liveTools), liveTools),
    liveTools,
  );
  return (
    <RowBoundary row={row}>
      <Component {...props} row={row} />
    </RowBoundary>
  );
}

/** Row inner content; React Compiler auto-memoizes updates per row identity. */
export function RowContent({ Component, liveTools = false, liveTailStore, ...props }: RowContentProps) {
  if (liveTailStore) {
    return <LiveTailRowContent store={liveTailStore} Component={Component} liveTools={liveTools} {...props} />;
  }
  return <PlainRowContent Component={Component} liveTools={liveTools} {...props} />;
}

export type TimelineRowProps = {
  virtualItem: VirtualItem;
  row: AcpmuxRow;
  kind: string;
  gapKind: RowGapKind;
  totalCount: number;
  Component: React.ComponentType<RowProps>;
  sessionId?: string;
  liveTools?: boolean;
  liveTailStore?: LiveTailStore;
  expanded: boolean;
  controls?: string;
  replyActions: boolean;
  joinsPrevious: boolean;
  joinsNext: boolean;
  opensTurn: boolean;
  beforeFooter: boolean;
  beforeIndicator: boolean;
  beforeOwnMessage: boolean;
  status: StatusEdge | undefined;
  lastFooter: boolean;
  finalFooter: boolean;
  continuationFooter: boolean;
  lastTurn: boolean;
  active: boolean;
  selected: boolean;
  tabStop: boolean;
  githubRepository?: string;
  referenceScope?: ReferenceScope;
  onToggleActivity: (id: string) => void;
  onLoadFold?: (fold: number) => Promise<void>;
  onOpenDiff?: OpenDiff;
  onFocusRow: (id: string) => void;
  onRowKeyDown: (index: number, event: React.KeyboardEvent<HTMLElement>) => void;
};

const speaker = (kind: string, t: Translate) =>
  kind === "user" ? t("transcript.you") : kind === "assistant" ? t("transcript.agent") : undefined;

export function TimelineRow({
  virtualItem,
  row,
  kind,
  gapKind,
  totalCount,
  Component,
  sessionId,
  liveTools,
  liveTailStore,
  expanded,
  controls,
  replyActions,
  joinsPrevious,
  joinsNext,
  opensTurn,
  beforeFooter,
  beforeIndicator,
  beforeOwnMessage,
  status,
  lastFooter,
  finalFooter,
  continuationFooter,
  lastTurn,
  active,
  selected,
  tabStop,
  githubRepository,
  referenceScope,
  onToggleActivity,
  onLoadFold,
  onOpenDiff,
  onFocusRow,
  onRowKeyDown,
}: TimelineRowProps) {
  const t = useT();
  const index = virtualItem.index;

  const navigateRowKey = (event: React.KeyboardEvent<HTMLElement>) => onRowKeyDown(index, event);
  const activateFocusedRow = () => onFocusRow(row.id);
  const rowTabStop = rovingTabStopProps(tabStop, navigateRowKey);

  const rowClassName = [
    "acpmux-row",
    `acpmux-${kind}`,
    isLineRow(row) ? "acpmux-row--line" : "",
    isRunPart(row) ? "acpmux-row--run-part" : "",
    row.below ? "acpmux-row--below" : "",
    joinsPrevious ? "acpmux-row--after-step" : "",
    joinsNext ? "acpmux-row--before-step" : "",
    beforeFooter ? "acpmux-row--before-footer" : "",
    beforeIndicator ? "acpmux-row--before-indicator" : "",
    beforeOwnMessage ? "acpmux-row--before-own-message" : "",
    replyActions ? "acpmux-row--reply-room" : "",
    status ? `acpmux-row--${status}` : "",
    lastFooter ? "acpmux-row--last-footer" : "",
    finalFooter ? "acpmux-row--final-footer" : "",
    continuationFooter ? "acpmux-row--continuation-footer" : "",
    lastTurn ? "acpmux-row--last-turn" : "",
  ]
    .filter(Boolean)
    .join(" ");

  const rendered = (
    <DisclosureRow.Provider value={row.id}>
      <ReferenceScopeContext.Provider value={referenceScope ?? null}>
        <RowContent
          Component={Component}
          liveTools={liveTools}
          liveTailStore={liveTailStore}
          row={row}
          replyActions={replyActions}
          sessionId={sessionId}
          onToggleActivity={onToggleActivity}
          onLoadFold={onLoadFold}
          expanded={expanded}
          controls={controls}
          onOpenDiff={onOpenDiff}
          githubRepository={githubRepository}
        />
      </ReferenceScopeContext.Provider>
    </DisclosureRow.Provider>
  );

  const isDivider = row.kind === SINCE_DIVIDER || row.kind === DATE;

  const measureKey = `${row.version}:${row.text?.length ?? 0}:${gapKind}:${expanded ? 1 : 0}:${row.below ? 1 : 0}:${row.status ?? ""}`;

  return (
    <MessageScrollerItem
      as="article"
      virtualItem={virtualItem}
      itemKey={rowFrameKey(row)}
      messageId={row.id}
      measureKey={measureKey}
      scrollAnchor={isScrollAnchorRow(row)}
      id={rowDomId(row.id)}
      className={rowClassName}
      data-row-gap={gapKind}
      data-row-card={row.ended ? "true" : undefined}
      data-opens-turn={opensTurn ? "true" : undefined}
      data-transcript-active={active ? "true" : undefined}
      data-transcript-selected={selected ? "true" : undefined}
      aria-current={active ? "true" : undefined}
      aria-label={speaker(kind, t)}
      aria-posinset={index + 1}
      aria-setsize={totalCount}
      onFocus={activateFocusedRow}
      {...rowTabStop}
    >
      {isDivider ? <Marker variant="separator">{rendered}</Marker> : rendered}
    </MessageScrollerItem>
  );
}
