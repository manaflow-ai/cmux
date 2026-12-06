// Focused presentational subcomponents for TimelineMinimap: virtualized tick rail list and glass preview card.
import type React from "react";
import { HIDDEN_SCROLLER_ATTRIBUTE } from "../../../scrollers";
import { Button } from "../../../ui/Button";
import { ROW_PITCH, railFade, replyMore, type MinimapTurn, type ReplyBlock } from "../threadMinimap/model";
import { PreviewCard } from "../threadMinimap/PreviewCard";
import type { usePromptMarks } from "../threadMinimap/promptMarks";
import type { RailSide } from "../threadMinimap/railSide";
import { RAIL_SCROLLS_ATTRIBUTE } from "../threadMinimap/railWheel";
import { isRelatedTargetInside, type MinimapSlot } from "./timelineMinimapHelpers";

export type MinimapListViewProps = {
  listRef: React.RefObject<HTMLOListElement | null>;
  slots: readonly MinimapSlot[];
  overflow: boolean;
  height: number;
  fades: { top: boolean; bottom: boolean };
  fadeReach: { top: number; bottom: number };
  marks: ReturnType<typeof usePromptMarks>;
  fallbackLabel: string;
  onJump: (index: number) => void;
  onHoverTick: (index: number) => void;
  onFocusTick: (index: number) => void;
  onBlurTick: (index: number) => void;
  onScrollTop: (top: number) => void;
};

export function TimelineMinimapList({
  listRef,
  slots,
  overflow,
  height,
  fades,
  fadeReach,
  marks,
  fallbackLabel,
  onJump,
  onHoverTick,
  onFocusTick,
  onBlurTick,
  onScrollTop,
}: MinimapListViewProps) {
  return (
    <ol
      ref={listRef}
      className="acpmux-minimap__list"
      {...{ [HIDDEN_SCROLLER_ATTRIBUTE]: "" }}
      {...(overflow ? { [RAIL_SCROLLS_ATTRIBUTE]: "" } : {})}
      data-fade-top={fades.top || undefined}
      data-fade-bottom={(overflow && fades.bottom) || undefined}
      style={
        {
          "--acpmux-minimap-fade": `${railFade(height)}px`,
          "--acpmux-minimap-fade-top-reach": fadeReach.top,
          "--acpmux-minimap-fade-bottom-reach": fadeReach.bottom,
          "--acpmux-minimap-pitch": `${ROW_PITCH}px`,
          "--acpmux-minimap-rows": Math.max(1, Math.ceil(height / ROW_PITCH)),
        } as React.CSSProperties
      }
      onScroll={(event) => onScrollTop(event.currentTarget.scrollTop)}
    >
      {slots.map((slot) =>
        slot.kind === "gap" ? (
          <li key={slot.key} className="acpmux-minimap__gap" aria-hidden="true" style={{ height: slot.height }} />
        ) : (
          <li key={slot.key} className="acpmux-minimap__entry">
            <Button
              bare
              type="button"
              className="acpmux-minimap__tick"
              data-tick={slot.index}
              data-tone={slot.tone}
              data-bookmarked={marks.has(slot.turn) || undefined}
              data-focus-ring="tick"
              aria-label={slot.turn.prompt || fallbackLabel}
              onClick={() => onJump(slot.index)}
              onPointerEnter={() => onHoverTick(slot.index)}
              onFocus={() => onFocusTick(slot.index)}
              onBlur={() => onBlurTick(slot.index)}
            >
              <span className="acpmux-minimap__bar" style={{ transform: `scaleX(${slot.scaleX.toFixed(4)})` }} />
              <span
                className="acpmux-minimap__dot"
                style={{ transform: `translateX(${slot.lengthPx.toFixed(2)}px)` }}
              />
            </Button>
          </li>
        ),
      )}
    </ol>
  );
}

export type MinimapHoverCardProps = {
  cardRef: React.RefObject<HTMLDivElement | null>;
  railRef: React.RefObject<HTMLElement | null>;
  activeTurn: MinimapTurn;
  activeIndex: number;
  cardX: number;
  cardCenter: number;
  viewportHeight: number;
  scroller: HTMLDivElement | null;
  reply: readonly ReplyBlock[];
  railLeft: number;
  side: RailSide;
  marks: ReturnType<typeof usePromptMarks>;
  onLeave: () => void;
};

export function TimelineMinimapCard({
  cardRef,
  railRef,
  activeTurn,
  activeIndex,
  cardX,
  cardCenter,
  viewportHeight,
  scroller,
  reply,
  railLeft,
  side,
  marks,
  onLeave,
}: MinimapHoverCardProps) {
  return (
    <PreviewCard
      ref={cardRef}
      id={`minimap-card-${activeTurn.key}`}
      x={cardX}
      center={cardCenter}
      viewportHeight={viewportHeight}
      scroller={scroller}
      prompt={activeTurn.prompt || undefined}
      pending={activeTurn.pending}
      row={activeIndex}
      from={activeTurn.from}
      reply={reply}
      more={() => replyMore(activeTurn)}
      metadata={activeTurn.metadata}
      railLeft={railLeft}
      side={side}
      bookmark={
        marks.can(activeTurn) ? { marked: marks.has(activeTurn), toggle: () => marks.toggle(activeTurn) } : undefined
      }
      onPointerLeave={(event) => {
        if (isRelatedTargetInside(railRef.current, event.relatedTarget)) return;
        onLeave();
      }}
    />
  );
}
