// Pure action, style, and view-derivation helpers for TimelineMinimap (kept in .ts for Fast Refresh cleanliness).
import type React from "react";
import { useCallback, useLayoutEffect, useRef } from "react";
import type { ChatVirtualizerHandle } from "../../../ui/chat/useChatVirtualizer";
import { ROW_PITCH, replyPreview, type MinimapTurn, type ReplyBlock } from "../threadMinimap/model";
import type { RailShow } from "../threadMinimap/railShow";
import { railEdge, type RailSide } from "../threadMinimap/railSide";
import { reducedMotion } from "../threadMinimap/scrollMotion";
import {
  MinimapController,
  isRelatedTargetInside,
  jumpToVirtualTurn,
  resolveCardReply,
  rowIndexAtClientY,
  turnSeqFromId,
  type MinimapModelResult,
  type MinimapUiAction,
  type MinimapUiState,
  type readMinimapExperiments,
} from "./timelineMinimapHelpers";

export function ensureMinimapController(ref: React.MutableRefObject<MinimapController | null>): MinimapController {
  if (ref.current === null) ref.current = new MinimapController();
  return ref.current;
}

export function jumpToMinimapEntry(args: {
  index: number;
  entries: MinimapModelResult["entries"];
  controller: MinimapController;
  virtualizer: ChatVirtualizerHandle;
  sessionId: string;
  topInset: number;
  warmIndexOnce: () => void;
  loadThrough?: (seq: number) => Promise<unknown>;
}): void {
  const { index, entries, controller, virtualizer, sessionId, topInset, warmIndexOnce, loadThrough } = args;
  const turn = entries.at(index);
  if (!turn) return;
  if (turn.index >= 0) {
    controller.clearPendingJump();
    jumpToVirtualTurn({ virtualizer, turn, topInset });
    return;
  }
  if (turn.pending) {
    controller.setPendingJump(sessionId, turn.id);
    warmIndexOnce();
    return;
  }
  const seq = turnSeqFromId(turn.id);
  if (seq !== undefined && loadThrough) {
    controller.setPendingJump(sessionId, turn.id);
    void loadThrough(seq);
  }
}

export function prefetchMinimapPreview(args: {
  turn: MinimapTurn;
  previews: Readonly<Record<string, readonly ReplyBlock[]>>;
  loadTurnPreview?: (seq: number) => Promise<string | null | undefined>;
  onLoaded: (key: string, blocks: readonly ReplyBlock[]) => void;
}): void {
  const { turn, previews, loadTurnPreview, onLoaded } = args;
  if (turn.pending || turn.reply.length > 0 || !loadTurnPreview || previews[turn.key]) return;
  const seq = turnSeqFromId(turn.id);
  if (seq === undefined) return;
  void loadTurnPreview(seq).then((text) => {
    if (text) onLoaded(turn.key, replyPreview(text));
  });
}

export function buildMinimapRailStyle(args: {
  side: RailSide;
  left: number;
  boxTop: number;
  railWidth: number;
  height: number;
  exp: ReturnType<typeof readMinimapExperiments>;
}): React.CSSProperties {
  return {
    ...railEdge(args.side, args.left),
    top: args.boxTop,
    width: args.railWidth,
    height: args.height,
    "--acpmux-minimap-lit": args.exp.lit,
    "--acpmux-minimap-mark": args.exp.mark.bar,
    "--acpmux-minimap-mark-dot": args.exp.mark.dot,
  } as React.CSSProperties;
}

export function buildMinimapNavDataAttrs(args: {
  side: RailSide;
  hovered: number | undefined;
  scrubbing: boolean;
  show: RailShow;
}) {
  return {
    "data-side": args.side,
    "data-hovering": args.hovered !== undefined || undefined,
    "data-scrubbing": args.scrubbing || undefined,
    "data-reduce": reducedMotion() || undefined,
    "data-show": args.show === "prompts" ? undefined : args.show,
  };
}

export function deriveMinimapCardState(args: {
  entries: MinimapModelResult["entries"];
  ui: MinimapUiState;
  previews: Readonly<Record<string, readonly ReplyBlock[]>>;
  boxTop: number;
  foot: number;
  viewportHeight: number;
}) {
  const activeIndex = args.ui.hovered ?? args.ui.focused;
  const activeTurn = activeIndex !== undefined ? args.entries.at(activeIndex) : undefined;
  const cardCenter =
    activeIndex !== undefined ? args.boxTop + (activeIndex + 0.5) * ROW_PITCH - args.ui.listScrollTop : args.boxTop;
  const cardReply = resolveCardReply(activeTurn, args.previews);
  const visibleCard =
    activeTurn && activeIndex !== undefined && !args.ui.scrubbing ? { activeTurn, activeIndex } : null;
  return {
    activeIndex,
    cardCenter,
    cardReply,
    cardViewportHeight: args.foot || args.viewportHeight,
    visibleCard,
  };
}

export function requestPromptIndexOnce(
  loadPromptIndex: (() => Promise<boolean>) | undefined,
  pendingCount: number,
  controller: MinimapController,
  sessionId: string,
): void {
  if (!loadPromptIndex || pendingCount <= 0 || !controller.shouldAskIndex(sessionId)) return;
  void loadPromptIndex();
}

export function useMinimapPointerHandlers(args: {
  count: number;
  entries: MinimapModelResult["entries"];
  scrubbing: boolean;
  railRef: React.MutableRefObject<HTMLElement | null>;
  listRef: React.MutableRefObject<HTMLOListElement | null>;
  cardRef: React.MutableRefObject<HTMLDivElement | null>;
  controllerRef: React.MutableRefObject<MinimapController | null>;
  dispatch: (action: MinimapUiAction) => void;
  warmIndexOnce: () => void;
  jumpToTick: (index: number) => void;
  maybeLoadPreview: (turn: MinimapTurn) => void;
}) {
  const liveRef = useRef(args);
  useLayoutEffect(() => {
    liveRef.current = args;
  });

  const endScrub = useCallback((event: React.PointerEvent<HTMLElement>) => {
    const cur = liveRef.current;
    if (!cur.scrubbing) return;
    if (event.currentTarget.hasPointerCapture(event.pointerId)) {
      event.currentTarget.releasePointerCapture(event.pointerId);
    }
    cur.dispatch({ type: "scrubEnd" });
  }, []);

  const onPointerEnter = useCallback(() => {
    liveRef.current.warmIndexOnce();
  }, []);

  const onPointerMove = useCallback((event: React.PointerEvent<HTMLElement>) => {
    const cur = liveRef.current;
    const idx = rowIndexAtClientY(cur.listRef.current, cur.count, event.clientY);
    if (idx === undefined) return;
    cur.dispatch({ type: "hover", index: idx });
    const turn = cur.entries.at(idx);
    if (turn) cur.maybeLoadPreview(turn);
    if (cur.scrubbing) cur.jumpToTick(idx);
    else
      ensureMinimapController(cur.controllerRef).aimWave(
        () => cur.railRef.current,
        () => cur.listRef.current,
        () => cur.count,
        event.clientY,
      );
  }, []);

  const onPointerDown = useCallback((event: React.PointerEvent<HTMLElement>) => {
    if (event.button !== 0) return;
    const cur = liveRef.current;
    const idx = rowIndexAtClientY(cur.listRef.current, cur.count, event.clientY);
    if (idx === undefined) return;
    event.currentTarget.setPointerCapture(event.pointerId);
    cur.dispatch({ type: "scrubStart", index: idx });
    ensureMinimapController(cur.controllerRef).leaveWave();
    cur.jumpToTick(idx);
  }, []);

  const onLostPointerCapture = useCallback(() => {
    const cur = liveRef.current;
    if (cur.scrubbing) cur.dispatch({ type: "scrubEnd" });
  }, []);

  const onPointerLeave = useCallback((event: React.PointerEvent<HTMLElement>) => {
    const cur = liveRef.current;
    if (cur.scrubbing || isRelatedTargetInside(cur.cardRef.current, event.relatedTarget)) return;
    ensureMinimapController(cur.controllerRef).releaseWave();
    cur.dispatch({ type: "hover", index: undefined });
  }, []);

  return {
    onPointerEnter,
    onPointerMove,
    onPointerDown,
    onPointerUp: endScrub,
    onPointerCancel: endScrub,
    onLostPointerCapture,
    onPointerLeave,
  };
}
