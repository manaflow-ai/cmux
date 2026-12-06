// Clean, pretext-free transcript row renderer wrapped in shadcn MessageScrollerItem + ChatPrimitives.
// Preserves cmux's row DOM/accessibility contracts, error boundary isolation, and live-row subscriptions
// with zero JS height estimation, zero ResizeObservers, and zero React effects.
import React, { Component as ReactComponent, memo, type ErrorInfo, type ReactNode } from "react";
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
import { sameReferenceScope, sameRowFrame } from "../virtualTranscriptModel";
import { useLiveTailRow, type LiveTailStore } from "./liveTailStore";
import { isMessagePresentationRow } from "./rowEntrance";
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

function RowContentInner({ Component, liveTools = false, liveTailStore, ...props }: RowContentProps) {
  if (liveTailStore) {
    return <LiveTailRowContent store={liveTailStore} Component={Component} liveTools={liveTools} {...props} />;
  }
  return <PlainRowContent Component={Component} liveTools={liveTools} {...props} />;
}

/** Row inner content; explicit memo preserves per-row stability even in uncompiled test/dev runs. */
export const RowContent = memo(RowContentInner, (prev, next) =>
  sameRowFrame(prev as unknown as Record<string, unknown>, next as unknown as Record<string, unknown>),
);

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
  entranceClass?: string;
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

function buildTimelineRowClassName(props: TimelineRowProps): string {
  const { row, kind } = props;
  return [
    "acpmux-row",
    `acpmux-${kind}`,
    props.entranceClass ?? "",
    isLineRow(row) ? "acpmux-row--line" : "",
    isRunPart(row) ? "acpmux-row--run-part" : "",
    row.below ? "acpmux-row--below" : "",
    props.joinsPrevious ? "acpmux-row--after-step" : "",
    props.joinsNext ? "acpmux-row--before-step" : "",
    props.beforeFooter ? "acpmux-row--before-footer" : "",
    props.beforeIndicator ? "acpmux-row--before-indicator" : "",
    props.beforeOwnMessage ? "acpmux-row--before-own-message" : "",
    props.replyActions ? "acpmux-row--reply-room" : "",
    props.status ? `acpmux-row--${props.status}` : "",
    props.lastFooter ? "acpmux-row--last-footer" : "",
    props.finalFooter ? "acpmux-row--final-footer" : "",
    props.continuationFooter ? "acpmux-row--continuation-footer" : "",
    props.lastTurn ? "acpmux-row--last-turn" : "",
  ]
    .filter(Boolean)
    .join(" ");
}

function wrapTimelineRowBody(row: AcpmuxRow, rendered: ReactNode): ReactNode {
  if (row.kind === SINCE_DIVIDER || row.kind === DATE) {
    return <Marker variant="separator">{rendered}</Marker>;
  }
  if (isMessagePresentationRow(row)) {
    return <div className="acpmux-row__message-presentation">{rendered}</div>;
  }
  return rendered;
}

function rowMeasureKey(row: AcpmuxRow, gapKind: RowGapKind, expanded: boolean): string {
  return `${row.version}:${row.text?.length ?? 0}:${gapKind}:${expanded ? 1 : 0}:${row.below ? 1 : 0}:${row.status ?? ""}`;
}

function TimelineRowInner(props: TimelineRowProps) {
  const {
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
    opensTurn,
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
  } = props;
  const t = useT();
  const index = virtualItem.index;
  const navigateRowKey = (event: React.KeyboardEvent<HTMLElement>) => onRowKeyDown(index, event);
  const activateFocusedRow = () => onFocusRow(row.id);
  const rowTabStop = rovingTabStopProps(tabStop, navigateRowKey);
  const rowClassName = buildTimelineRowClassName(props);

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

  return (
    <MessageScrollerItem
      as="article"
      virtualItem={virtualItem}
      itemKey={rowFrameKey(row)}
      messageId={row.id}
      measureKey={rowMeasureKey(row, gapKind, expanded)}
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
      {wrapTimelineRowBody(row, rendered)}
      <span className="acpmux-row__gap" aria-hidden="true" />
    </MessageScrollerItem>
  );
}

function sameTimelineRowProps(prev: TimelineRowProps, next: TimelineRowProps): boolean {
  return (
    prev.virtualItem.index === next.virtualItem.index &&
    prev.virtualItem.key === next.virtualItem.key &&
    prev.virtualItem.start === next.virtualItem.start &&
    prev.virtualItem.size === next.virtualItem.size &&
    prev.kind === next.kind &&
    prev.gapKind === next.gapKind &&
    prev.totalCount === next.totalCount &&
    prev.Component === next.Component &&
    prev.sessionId === next.sessionId &&
    prev.liveTools === next.liveTools &&
    prev.liveTailStore === next.liveTailStore &&
    prev.expanded === next.expanded &&
    prev.controls === next.controls &&
    prev.replyActions === next.replyActions &&
    prev.joinsPrevious === next.joinsPrevious &&
    prev.joinsNext === next.joinsNext &&
    prev.opensTurn === next.opensTurn &&
    prev.beforeFooter === next.beforeFooter &&
    prev.beforeIndicator === next.beforeIndicator &&
    prev.beforeOwnMessage === next.beforeOwnMessage &&
    prev.status === next.status &&
    prev.lastFooter === next.lastFooter &&
    prev.finalFooter === next.finalFooter &&
    prev.continuationFooter === next.continuationFooter &&
    prev.lastTurn === next.lastTurn &&
    prev.active === next.active &&
    prev.selected === next.selected &&
    prev.tabStop === next.tabStop &&
    prev.entranceClass === next.entranceClass &&
    prev.githubRepository === next.githubRepository &&
    prev.onToggleActivity === next.onToggleActivity &&
    prev.onLoadFold === next.onLoadFold &&
    prev.onOpenDiff === next.onOpenDiff &&
    prev.onFocusRow === next.onFocusRow &&
    prev.onRowKeyDown === next.onRowKeyDown &&
    sameReferenceScope(prev.referenceScope, next.referenceScope) &&
    sameRowFrame({ row: prev.row }, { row: next.row })
  );
}

export const TimelineRow = memo(TimelineRowInner, sameTimelineRowProps);
