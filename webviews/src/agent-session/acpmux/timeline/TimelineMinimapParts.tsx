// Presentational subcomponents for TimelineMinimap: bounded proportional tick rail and glass preview card.
import type React from "react";
import { Button } from "../../../ui/Button";
import { ROW_PITCH, replyMore, type MinimapTurn, type ReplyBlock } from "../threadMinimap/model";
import { PreviewCard } from "../threadMinimap/PreviewCard";
import type { usePromptMarks } from "../threadMinimap/promptMarks";
import type { RailSide } from "../threadMinimap/railSide";
import { isRelatedTargetInside, type MinimapSlot } from "./timelineMinimapHelpers";

export type MinimapListViewProps = {
  slots: readonly MinimapSlot[];
  height: number;
  fallbackLabel: string;
  onFocusTick: (turnIndex: number) => void;
  onKeyDownTick: (event: React.KeyboardEvent<HTMLButtonElement>, turnIndex: number) => void;
};

export function TimelineMinimapList({
  slots,
  height,
  fallbackLabel,
  onFocusTick,
  onKeyDownTick,
}: MinimapListViewProps) {
  return (
    <ol
      className="acpmux-minimap__list"
      style={
        {
          "--acpmux-minimap-pitch": `${ROW_PITCH}px`,
          "--acpmux-minimap-rows": Math.max(1, Math.ceil(height / ROW_PITCH)),
        } as React.CSSProperties
      }
    >
      {slots.map((slot) => (
        <li key={slot.key} className="acpmux-minimap__entry">
          <Button
            bare
            type="button"
            className="acpmux-minimap__tick"
            data-tick={slot.slotIndex}
            data-turn-index={slot.turnIndex}
            data-tone={slot.tone}
            data-bookmarked={slot.bookmarked || undefined}
            data-focus-ring="tick"
            aria-label={slot.turn.prompt || fallbackLabel}
            onFocus={() => onFocusTick(slot.turnIndex)}
            onKeyDown={(event) => onKeyDownTick(event, slot.turnIndex)}
          >
            <span className="acpmux-minimap__bar" style={{ transform: `scaleX(${slot.scaleX.toFixed(4)})` }} />
            <span className="acpmux-minimap__dot" style={{ transform: `translateX(${slot.lengthPx.toFixed(2)}px)` }} />
          </Button>
        </li>
      ))}
    </ol>
  );
}

export type MinimapHoverCardProps = {
  cardRef: React.RefObject<HTMLDivElement | null>;
  railRef: React.RefObject<HTMLElement | null>;
  activeTurn: MinimapTurn;
  activeTurnIndex: number;
  cardX: number;
  cardCenter: number;
  viewportHeight: number;
  scroller: HTMLDivElement | null;
  reply: readonly ReplyBlock[];
  positionLabel?: string;
  scrubbing: boolean;
  railLeft: number;
  side: RailSide;
  marks: ReturnType<typeof usePromptMarks>;
  onLeave: () => void;
};

export function TimelineMinimapCard({
  cardRef,
  railRef,
  activeTurn,
  activeTurnIndex,
  cardX,
  cardCenter,
  viewportHeight,
  scroller,
  reply,
  positionLabel,
  scrubbing,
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
      row={activeTurnIndex}
      from={activeTurn.from}
      reply={reply}
      more={() => replyMore(activeTurn)}
      metadata={activeTurn.metadata}
      positionLabel={positionLabel}
      scrubbing={scrubbing}
      railLeft={railLeft}
      side={side}
      bookmark={
        marks.can(activeTurn) ? { marked: marks.has(activeTurn), toggle: () => marks.toggle(activeTurn) } : undefined
      }
      onPointerLeave={(event) => {
        if (scrubbing || isRelatedTargetInside(railRef.current, event.relatedTarget)) return;
        onLeave();
      }}
    />
  );
}
