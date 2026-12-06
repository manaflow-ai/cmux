// Pretext-free left/right timeline scrubber rail backed directly by @tanstack/virtual-core.
// Reuses cmux's authentic threadMinimap tokens, ZipperWave, glass PreviewCard, RailShowControl,
// bookmarks, and prompt-index lazy loading with zero PlacedLayout coupling.
import React, { useEffect, useLayoutEffect, useReducer, useRef, useState } from "react";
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
  replyPreview,
  visibleTurns,
  type MinimapTurn,
  type ReplyBlock,
} from "../threadMinimap/model";
import { usePromptMarks } from "../threadMinimap/promptMarks";
import { RailShowControl } from "../threadMinimap/RailShowControl";
import { RAIL_SHOW_LABEL } from "../threadMinimap/railShowLabels";
import { RAIL_ACCESSIBILITY_ID, railEdge, useRailSide } from "../threadMinimap/railSide";
import { reducedMotion } from "../threadMinimap/scrollMotion";
import { tickRanges } from "../threadMinimap/tickWindow";
import "../threadMinimap/threadMinimap.css";
import {
  INITIAL_MINIMAP_UI,
  MinimapController,
  buildMinimapModel,
  buildMinimapSlots,
  buildVirtualRowTops,
  isRelatedTargetInside,
  jumpToVirtualTurn,
  minimapUiReducer,
  readMinimapExperiments,
  resolveMinimapPlacement,
  rowIndexAtClientY,
  turnSeqFromId,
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
  const getController = () => {
    if (controllerRef.current === null) controllerRef.current = new MinimapController();
    return controllerRef.current;
  };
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

  useLayoutEffect(() => {
    const ctrl = getController();
    const pendingId = ctrl.getPendingJump(sessionId);
    if (!pendingId) return;
    const foundIdx = entries.findHeld((turn) => turn.id === pendingId);
    const matched = foundIdx >= 0 ? entries.at(foundIdx) : undefined;
    if (matched && matched.index >= 0) {
      ctrl.clearPendingJump();
      jumpToVirtualTurn({ virtualizer, turn: matched, topInset });
    }
  }, [entries, sessionId, topInset, virtualizer]);

  useLayoutEffect(() => {
    const listNode = listRef.current;
    if (!listNode || !overflow || ui.hovered !== undefined || ui.scrubbing) return;
    const targetTop = railScrollTop(
      { first: band.first, last: band.last },
      count,
      height,
      listNode.scrollTop,
      ROW_PITCH,
    );
    if (Math.abs(listNode.scrollTop - targetTop) > 0.5) {
      listNode.scrollTop = targetTop;
      dispatch({ type: "scroll", top: targetTop });
    }
  }, [band.first, band.last, count, height, overflow, ui.hovered, ui.scrubbing]);

  useEffect(() => {
    const ctrl = getController();
    return () => ctrl.dispose();
  }, [sessionId]);

  if (readOnly || arm === "off" || count < MIN_PROMPTS || viewportHeight <= 0 || height < ROW_PITCH) {
    return null;
  }

  const warmIndexOnce = () => {
    if (!loadPromptIndex || entries.pendingCount <= 0 || !getController().shouldAskIndex(sessionId)) return;
    void loadPromptIndex();
  };

  const jumpToTick = (index: number) => {
    const turn = entries.at(index);
    if (!turn) return;
    const ctrl = getController();
    if (turn.index >= 0) {
      ctrl.clearPendingJump();
      jumpToVirtualTurn({ virtualizer, turn, topInset });
      return;
    }
    if (turn.pending) {
      ctrl.setPendingJump(sessionId, turn.id);
      warmIndexOnce();
      return;
    }
    const seq = turnSeqFromId(turn.id);
    if (seq !== undefined && loadThrough) {
      ctrl.setPendingJump(sessionId, turn.id);
      void loadThrough(seq);
    }
  };

  const maybeLoadPreview = (turn: MinimapTurn) => {
    if (turn.pending || turn.reply.length > 0 || !loadTurnPreview || previews[turn.key]) return;
    const seq = turnSeqFromId(turn.id);
    if (seq === undefined) return;
    void loadTurnPreview(seq).then((text) => {
      if (!text) return;
      setPreviews((prev) => (prev[turn.key] ? prev : { ...prev, [turn.key]: replyPreview(text) }));
    });
  };

  const activeIndex = ui.hovered ?? ui.focused;
  const activeTurn = activeIndex !== undefined ? entries.at(activeIndex) : undefined;
  const ranges = tickRanges(count, ui.listScrollTop, height, [ui.hovered, ui.focused], ROW_PITCH);
  const fades = railFades({ first: band.first, last: band.last }, count, height, ui.listScrollTop, ROW_PITCH);
  const fadeReach = railFadeReach(count, height, ui.listScrollTop, ROW_PITCH);
  const slots = buildMinimapSlots({ entries, ranges, band, activeIndex });
  const railWidth = Math.max(ROW_WIDTH, placement.width);
  const cardCenter = activeIndex !== undefined ? boxTop + (activeIndex + 0.5) * ROW_PITCH - ui.listScrollTop : boxTop;

  return (
    <div className="acpmux-minimap">
      <ContextMenu items={sideMenu} asChild>
        <nav
          ref={railRef}
          id={RAIL_ACCESSIBILITY_ID}
          className="acpmux-minimap__rail"
          aria-label={t("minimap.label")}
          data-side={side}
          data-hovering={ui.hovered !== undefined || undefined}
          data-scrubbing={ui.scrubbing || undefined}
          data-reduce={reducedMotion() || undefined}
          data-show={show === "prompts" ? undefined : show}
          style={
            {
              ...railEdge(side, placement.left),
              top: boxTop,
              width: railWidth,
              height,
              "--acpmux-minimap-lit": exp.lit,
              "--acpmux-minimap-mark": exp.mark.bar,
              "--acpmux-minimap-mark-dot": exp.mark.dot,
            } as React.CSSProperties
          }
          onPointerEnter={warmIndexOnce}
          onPointerMove={(event) => {
            const idx = rowIndexAtClientY(listRef.current, count, event.clientY);
            if (idx === undefined) return;
            dispatch({ type: "hover", index: idx });
            const turn = entries.at(idx);
            if (turn) maybeLoadPreview(turn);
            if (ui.scrubbing) jumpToTick(idx);
            else
              getController().aimWave(
                () => railRef.current,
                () => listRef.current,
                () => count,
                event.clientY,
              );
          }}
          onPointerDown={(event) => {
            if (event.button !== 0) return;
            const idx = rowIndexAtClientY(listRef.current, count, event.clientY);
            if (idx === undefined) return;
            event.currentTarget.setPointerCapture(event.pointerId);
            dispatch({ type: "scrubStart", index: idx });
            getController().leaveWave();
            jumpToTick(idx);
          }}
          onPointerUp={(event) => {
            if (!ui.scrubbing) return;
            if (event.currentTarget.hasPointerCapture(event.pointerId))
              event.currentTarget.releasePointerCapture(event.pointerId);
            dispatch({ type: "scrubEnd" });
          }}
          onPointerLeave={(event) => {
            if (ui.scrubbing || isRelatedTargetInside(cardRef.current, event.relatedTarget)) return;
            getController().releaseWave();
            dispatch({ type: "hover", index: undefined });
          }}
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
            onFocusTick={(index) => dispatch({ type: "focus", index })}
            onBlurTick={(index) => dispatch({ type: "blur", index })}
            onScrollTop={(top) => dispatch({ type: "scroll", top })}
          />
          {activeTurn && activeIndex !== undefined && !ui.scrubbing && (
            <TimelineMinimapCard
              cardRef={cardRef}
              railRef={railRef}
              activeTurn={activeTurn}
              activeIndex={activeIndex}
              cardX={placement.left + railWidth + 8}
              cardCenter={cardCenter}
              viewportHeight={foot || viewportHeight}
              scroller={scroller}
              reply={activeTurn.reply.length > 0 ? activeTurn.reply : (previews[activeTurn.key] ?? [])}
              railLeft={placement.left}
              side={side}
              marks={marks}
              onLeave={() => {
                getController().releaseWave();
                dispatch({ type: "hover", index: undefined });
              }}
            />
          )}
        </nav>
      </ContextMenu>
    </div>
  );
}
