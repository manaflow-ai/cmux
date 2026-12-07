// Pretext-free, zero-effect full-thread timeline scrubber backed directly by @tanstack/virtual-core.
// Single spatial model: always spans 0%..100% of the conversation (1:1 up to 48 turns, proportional
// beyond) with one MinimapPhase state machine driving ticks, fisheye wave, PreviewCard, and jumps.
import { useReducer, useRef, useState } from "react";
import { ContextMenu } from "../../../ui/ContextMenu";
import { useMessageScroller } from "../../../ui/chat/messageScrollerContext";
import { useChatDisplay, useRailControl, useRailShow, useThreadMinimapArm } from "../chatDisplay";
import { useChatSizing } from "../chatWidth";
import { useT } from "../i18n";
import type { AcpmuxRow } from "../model";
import type { PromptHeads } from "../promptHeads";
import { railHeightConfig } from "../threadMinimap/height.experiment";
import {
  MIN_PROMPTS,
  ROW_PITCH,
  ROW_WIDTH,
  railHeight,
  railShowsOffered,
  railTop,
  type MinimapTurn,
  type ReplyBlock,
} from "../threadMinimap/model";
import { usePromptMarks } from "../threadMinimap/promptMarks";
import { RailShowControl } from "../threadMinimap/RailShowControl";
import { RAIL_SHOW_LABEL } from "../threadMinimap/railShowLabels";
import { RAIL_ACCESSIBILITY_ID, useRailSide } from "../threadMinimap/railSide";
import "../threadMinimap/threadMinimap.css";
import {
  buildMinimapNavDataAttrs,
  buildMinimapRailStyle,
  deriveMinimapCardState,
  handleMinimapLostCapture,
  handleMinimapPointerCancel,
  handleMinimapPointerDown,
  handleMinimapPointerLeave,
  handleMinimapPointerMove,
  handleMinimapPointerUp,
  handleMinimapTickKeyDown,
  prefetchMinimapPreview,
  requestPromptIndexOnce,
  type MinimapRailHandlerContext,
  type MinimapScrubSession,
  type RemoteScrubState,
} from "./timelineMinimapActions";
import {
  INITIAL_MINIMAP_PHASE,
  buildMinimapModel,
  buildMinimapSlots,
  computeRailSlotCount,
  isRelatedTargetInside,
  minimapPhaseReducer,
  readMinimapExperiments,
  resolveMinimapPlacement,
  shouldHideMinimap,
  visibleSlotBand,
} from "./timelineMinimapHelpers";
import { TimelineMinimapCard, TimelineMinimapList } from "./TimelineMinimapParts";

export type TimelineMinimapProps = {
  rows: readonly AcpmuxRow[];
  sessionId?: string;
  earlier?: PromptHeads;
  later?: PromptHeads;
  promptCount?: number;
  loadThrough?: (seq: number) => Promise<boolean>;
  loadPromptIndex?: () => Promise<boolean>;
  loadTurnPreview?: (seq: number) => Promise<string | undefined>;
  dockSpace: number;
  topInset: number;
  readOnly?: boolean;
};

export function TimelineMinimap({
  rows,
  sessionId = "",
  earlier,
  later,
  promptCount,
  loadThrough,
  loadPromptIndex,
  loadTurnPreview,
  dockSpace,
  topInset,
  readOnly = false,
}: TimelineMinimapProps) {
  const t = useT();
  const { virtualizer } = useMessageScroller();
  const { scrollOffset, viewportWidth, viewportHeight } = virtualizer.snapshot;
  const display = useChatDisplay();
  const { scale } = useChatSizing();
  const [exp] = useState(readMinimapExperiments);
  const arm = useThreadMinimapArm() ?? exp.layoutArm;
  const show = useRailShow();
  const controlOn = useRailControl();
  const { side, menu: sideMenu } = useRailSide();
  const marks = usePromptMarks(sessionId || undefined);

  const railRef = useRef<HTMLElement | null>(null);
  const cardRef = useRef<HTMLDivElement | null>(null);
  const askedIndexSessionRef = useRef<string | undefined>(undefined);
  const scrubRef = useRef<MinimapScrubSession | null>(null);
  const remoteScrubRef = useRef<RemoteScrubState | null>(null);
  const [phase, dispatch] = useReducer(minimapPhaseReducer, INITIAL_MINIMAP_PHASE);
  const [previews, setPreviews] = useState<Readonly<Record<string, readonly ReplyBlock[]>>>({});
  const scroller = virtualizer.getScrollElement();

  const model = buildMinimapModel({ rows, sessionId, earlier, later, promptCount, show });
  const { entries } = model;
  const count = entries.length;
  const foot = Math.max(0, viewportHeight - dockSpace);
  const maxHeight = railHeight(count, viewportHeight, viewportHeight, foot, 1, railHeightConfig(exp.heightArm));
  const slotCount = computeRailSlotCount(count, maxHeight);
  const height = slotCount * ROW_PITCH;
  const boxTop = railTop(height, viewportHeight, foot);
  const placement = resolveMinimapPlacement({ paneWidth: viewportWidth, display, scale, side });

  if (
    shouldHideMinimap({ readOnly, arm, count, viewportHeight, height, minPrompts: MIN_PROMPTS, rowPitch: ROW_PITCH })
  ) {
    return null;
  }

  const warmIndexOnce = () =>
    requestPromptIndexOnce(loadPromptIndex, entries.pendingCount, askedIndexSessionRef, sessionId);

  const maybeLoadPreview = (turn: MinimapTurn | undefined) => {
    if (!turn) return;
    prefetchMinimapPreview({
      turn,
      previews,
      loadTurnPreview,
      onLoaded: (key, blocks) => setPreviews((prev) => (prev[key] ? prev : { ...prev, [key]: blocks })),
    });
  };

  const band = visibleSlotBand({
    entries,
    virtualizer,
    rowCount: rows.length,
    scrollOffset,
    viewportHeight,
    topInset,
    foot,
    slotCount,
  });
  const cardState = deriveMinimapCardState({
    entries,
    phase,
    slotCount,
    previews,
    boxTop,
    foot,
    viewportHeight,
  });
  const slots = buildMinimapSlots({
    entries,
    slotCount,
    band,
    activeSlotIndex: cardState.activeSlotIndex,
    isBookmarked: (turn) => marks.has(turn),
  });
  const railWidth = Math.max(ROW_WIDTH, placement.width);
  const navAttrs = buildMinimapNavDataAttrs({ side, phase, show });
  const railCtx = (): MinimapRailHandlerContext => ({
    entries,
    virtualizer,
    topInset,
    sessionId,
    phase,
    cardRef,
    scrubRef,
    remoteScrubRef,
    warmIndexOnce,
    maybeLoadPreview,
    loadThrough,
    dispatch,
  });

  return (
    <div className="acpmux-minimap">
      <ContextMenu items={sideMenu} asChild>
        <nav
          ref={railRef}
          id={RAIL_ACCESSIBILITY_ID}
          className="acpmux-minimap__rail"
          aria-label={t("minimap.label")}
          style={buildMinimapRailStyle({ side, left: placement.left, boxTop, railWidth, height, exp })}
          {...navAttrs}
          onPointerEnter={warmIndexOnce}
          onPointerMove={(event) => handleMinimapPointerMove(event, railCtx())}
          onPointerDown={(event) => handleMinimapPointerDown(event, railCtx())}
          onPointerUp={(event) => handleMinimapPointerUp(event, railCtx())}
          onPointerCancel={(event) => handleMinimapPointerCancel(event, railCtx())}
          onLostPointerCapture={() => handleMinimapLostCapture(railCtx())}
          onPointerLeave={(event) => handleMinimapPointerLeave(event, railCtx())}
          onBlur={(event) => {
            if (
              isRelatedTargetInside(railRef.current, event.relatedTarget) ||
              isRelatedTargetInside(cardRef.current, event.relatedTarget)
            ) {
              return;
            }
            dispatch({ type: "blur" });
          }}
        >
          {controlOn && (
            <RailShowControl
              show={show}
              offered={railShowsOffered(model.loadedTurns, model.loadedTicks)}
              labels={RAIL_SHOW_LABEL}
              onOpen={() => dispatch({ type: "leave" })}
            />
          )}
          <TimelineMinimapList
            slots={slots}
            height={height}
            fallbackLabel={t("minimap.label")}
            onFocusTick={(turnIndex) => {
              warmIndexOnce();
              dispatch({ type: "focus", turnIndex });
              maybeLoadPreview(entries.at(turnIndex));
            }}
            onKeyDownTick={(event, turnIndex) => handleMinimapTickKeyDown(event, turnIndex, railCtx())}
          />
        </nav>
      </ContextMenu>
      {/* Mounted as a sibling of <nav> directly under .acpmux-minimap (origin 0,0 of the viewport)
          so PreviewCard's anchor never double-counts boxTop or placement.left. */}
      {cardState.visibleCard && (
        <TimelineMinimapCard
          cardRef={cardRef}
          railRef={railRef}
          activeTurn={cardState.visibleCard.activeTurn}
          activeTurnIndex={cardState.visibleCard.activeTurnIndex}
          cardX={placement.left + railWidth}
          cardCenter={cardState.cardCenter}
          viewportHeight={cardState.cardViewportHeight}
          scroller={scroller}
          reply={cardState.cardReply}
          positionLabel={cardState.positionLabel}
          scrubbing={cardState.visibleCard.scrubbing}
          railLeft={placement.left}
          side={side}
          marks={marks}
          onLeave={() => dispatch({ type: "leave" })}
        />
      )}
    </div>
  );
}
