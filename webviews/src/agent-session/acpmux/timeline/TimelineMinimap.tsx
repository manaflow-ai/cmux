// Pretext-free left/right timeline scrubber rail backed directly by @tanstack/virtual-core.
// Reuses cmux's authentic threadMinimap tokens, ZipperWave, glass PreviewCard, RailShowControl,
// bookmarks, and prompt-index lazy loading with zero PlacedLayout coupling.
import type React from "react";
import { useEffect, useLayoutEffect, useReducer, useRef, useState } from "react";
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
  railFadeReach,
  railFades,
  railHeight,
  railScrollTop,
  railShowsOffered,
  railTop,
  visibleTurns,
  type MinimapTurn,
  type ReplyBlock,
} from "../threadMinimap/model";
import { usePromptMarks } from "../threadMinimap/promptMarks";
import { RailShowControl } from "../threadMinimap/RailShowControl";
import { RAIL_SHOW_LABEL } from "../threadMinimap/railShowLabels";
import { RAIL_ACCESSIBILITY_ID, useRailSide } from "../threadMinimap/railSide";
import { tickRanges } from "../threadMinimap/tickWindow";
import "../threadMinimap/threadMinimap.css";
import {
  buildMinimapNavDataAttrs,
  buildMinimapRailStyle,
  deriveMinimapCardState,
  ensureMinimapController,
  jumpToMinimapEntry,
  prefetchMinimapPreview,
  requestPromptIndexOnce,
} from "./timelineMinimapActions";
import {
  INITIAL_MINIMAP_UI,
  MinimapController,
  buildMinimapModel,
  buildMinimapSlots,
  buildVirtualRowTops,
  createMinimapPointerHandlers,
  jumpToVirtualTurn,
  minimapUiReducer,
  readMinimapExperiments,
  resolveMinimapPlacement,
  shouldHideMinimap,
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

function useMinimapSyncEffects(args: {
  entries: ReturnType<typeof buildMinimapModel>["entries"];
  sessionId: string;
  topInset: number;
  virtualizer: ReturnType<typeof useMessageScroller>["virtualizer"];
  controllerRef: React.MutableRefObject<MinimapController | null>;
  listRef: React.MutableRefObject<HTMLOListElement | null>;
  overflow: boolean;
  hovered: number | undefined;
  scrubbing: boolean;
  bandFirst: number;
  bandLast: number;
  count: number;
  height: number;
  dispatch: React.Dispatch<Parameters<typeof minimapUiReducer>[1]>;
}) {
  const {
    entries,
    sessionId,
    topInset,
    virtualizer,
    controllerRef,
    listRef,
    overflow,
    hovered,
    scrubbing,
    bandFirst,
    bandLast,
    count,
    height,
    dispatch,
  } = args;

  useLayoutEffect(() => {
    const ctrl = ensureMinimapController(controllerRef);
    const pendingId = ctrl.getPendingJump(sessionId);
    if (!pendingId) return;
    const foundIdx = entries.findHeld((turn) => turn.id === pendingId);
    const matched = foundIdx >= 0 ? entries.at(foundIdx) : undefined;
    if (matched && matched.index >= 0) {
      ctrl.clearPendingJump();
      jumpToVirtualTurn({ virtualizer, turn: matched, topInset });
    }
  }, [entries, sessionId, topInset, virtualizer, controllerRef]);

  useLayoutEffect(() => {
    const listNode = listRef.current;
    if (!listNode || !overflow || hovered !== undefined || scrubbing) return;
    const targetTop = railScrollTop({ first: bandFirst, last: bandLast }, count, height, listNode.scrollTop, ROW_PITCH);
    if (Math.abs(listNode.scrollTop - targetTop) > 0.5) {
      listNode.scrollTop = targetTop;
      dispatch({ type: "scroll", top: targetTop });
    }
  }, [bandFirst, bandLast, count, height, overflow, hovered, scrubbing, listRef, dispatch]);

  useEffect(() => {
    const ctrl = ensureMinimapController(controllerRef);
    return () => ctrl.dispose();
  }, [sessionId, controllerRef]);
}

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
  const { totalSize, scrollOffset, viewportWidth, viewportHeight } = virtualizer.snapshot;
  const display = useChatDisplay();
  const { scale } = useChatSizing();
  const [exp] = useState(readMinimapExperiments);
  const arm = useThreadMinimapArm() ?? exp.layoutArm;
  const show = useRailShow();
  const controlOn = useRailControl();
  const { side, menu: sideMenu } = useRailSide();
  const marks = usePromptMarks(sessionId || undefined);

  const railRef = useRef<HTMLElement | null>(null);
  const listRef = useRef<HTMLOListElement | null>(null);
  const cardRef = useRef<HTMLDivElement | null>(null);
  const controllerRef = useRef<MinimapController | null>(null);
  const getController = () => ensureMinimapController(controllerRef);
  const [ui, dispatch] = useReducer(minimapUiReducer, INITIAL_MINIMAP_UI);
  const [previews, setPreviews] = useState<Readonly<Record<string, readonly ReplyBlock[]>>>({});
  const scroller = virtualizer.getScrollElement();

  const model = buildMinimapModel({ rows, sessionId, earlier, later, promptCount, show });
  const { entries } = model;
  const count = entries.length;
  const tops = buildVirtualRowTops(virtualizer, rows.length);
  const foot = Math.max(0, viewportHeight - dockSpace);
  const band = visibleTurns(entries, tops, totalSize, scrollOffset, viewportHeight, entries.heldStart, topInset, foot);
  const height = railHeight(
    count,
    viewportHeight,
    viewportHeight,
    foot,
    Math.max(1, band.end - band.lit + 1),
    railHeightConfig(exp.heightArm),
  );
  const boxTop = railTop(height, viewportHeight, foot);
  const overflow = count * ROW_PITCH > height;
  const placement = resolveMinimapPlacement({ paneWidth: viewportWidth, display, scale, side });

  useMinimapSyncEffects({
    entries,
    sessionId,
    topInset,
    virtualizer,
    controllerRef,
    listRef,
    overflow,
    hovered: ui.hovered,
    scrubbing: ui.scrubbing,
    bandFirst: band.first,
    bandLast: band.last,
    count,
    height,
    dispatch,
  });

  if (
    shouldHideMinimap({ readOnly, arm, count, viewportHeight, height, minPrompts: MIN_PROMPTS, rowPitch: ROW_PITCH })
  ) {
    return null;
  }

  const warmIndexOnce = () => requestPromptIndexOnce(loadPromptIndex, entries.pendingCount, getController(), sessionId);

  const jumpToTick = (index: number) =>
    jumpToMinimapEntry({
      index,
      entries,
      controller: getController(),
      virtualizer,
      sessionId,
      topInset,
      warmIndexOnce,
      loadThrough,
    });

  const maybeLoadPreview = (turn: MinimapTurn) =>
    prefetchMinimapPreview({
      turn,
      previews,
      loadTurnPreview,
      onLoaded: (key, blocks) => setPreviews((prev) => (prev[key] ? prev : { ...prev, [key]: blocks })),
    });

  const pointerHandlers = createMinimapPointerHandlers({
    count,
    entries,
    scrubbing: ui.scrubbing,
    railRef,
    listRef,
    cardRef,
    getController,
    dispatch,
    warmIndexOnce,
    jumpToTick,
    maybeLoadPreview,
  });

  const cardState = deriveMinimapCardState({ entries, ui, previews, boxTop, foot, viewportHeight });
  const ranges = tickRanges(count, ui.listScrollTop, height, [ui.hovered, ui.focused], ROW_PITCH);
  const fades = railFades({ first: band.first, last: band.last }, count, height, ui.listScrollTop, ROW_PITCH);
  const fadeReach = railFadeReach(count, height, ui.listScrollTop, ROW_PITCH);
  const slots = buildMinimapSlots({ entries, ranges, band, activeIndex: cardState.activeIndex });
  const railWidth = Math.max(ROW_WIDTH, placement.width);
  const navAttrs = buildMinimapNavDataAttrs({ side, hovered: ui.hovered, scrubbing: ui.scrubbing, show });
  const clearHover = () => {
    getController().releaseWave();
    dispatch({ type: "hover", index: undefined });
  };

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
          {...pointerHandlers}
        >
          {controlOn && (
            <RailShowControl
              show={show}
              offered={railShowsOffered(model.loadedTurns, model.loadedTicks)}
              labels={RAIL_SHOW_LABEL}
              onOpen={() => {
                getController().leaveWave();
                dispatch({ type: "hover", index: undefined });
              }}
            />
          )}
          <TimelineMinimapList
            listRef={listRef}
            slots={slots}
            overflow={overflow}
            height={height}
            fades={fades}
            fadeReach={fadeReach}
            marks={marks}
            fallbackLabel={t("minimap.label")}
            onJump={jumpToTick}
            onHoverTick={(index) => {
              warmIndexOnce();
              dispatch({ type: "hover", index });
              const turn = entries.at(index);
              if (turn) maybeLoadPreview(turn);
            }}
            onFocusTick={(index) => dispatch({ type: "focus", index })}
            onBlurTick={(index) => dispatch({ type: "blur", index })}
            onScrollTop={(top) => dispatch({ type: "scroll", top })}
          />
          {cardState.visibleCard && (
            <TimelineMinimapCard
              cardRef={cardRef}
              railRef={railRef}
              activeTurn={cardState.visibleCard.activeTurn}
              activeIndex={cardState.visibleCard.activeIndex}
              cardX={placement.left + railWidth + 8}
              cardCenter={cardState.cardCenter}
              viewportHeight={cardState.cardViewportHeight}
              scroller={scroller}
              reply={cardState.cardReply}
              railLeft={placement.left}
              side={side}
              marks={marks}
              onLeave={clearHover}
            />
          )}
        </nav>
      </ContextMenu>
    </div>
  );
}
