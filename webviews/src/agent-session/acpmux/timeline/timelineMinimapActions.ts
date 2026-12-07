// Pure action, style, and view-derivation helpers for TimelineMinimap (zero useEffect/useLayoutEffect).
import type React from "react";
import type { ChatVirtualizerHandle } from "../../../ui/chat/useChatVirtualizer";
import { LANDING_OFFSET, ROW_PITCH, replyPreview, type MinimapTurn, type ReplyBlock } from "../threadMinimap/model";
import type { RailShow } from "../threadMinimap/railShow";
import { railEdge, type RailSide } from "../threadMinimap/railSide";
import { reducedMotion } from "../threadMinimap/scrollMotion";
import {
  jumpToVirtualTurn,
  resolveCardReply,
  slotIndexForTurn,
  turnSeqFromId,
  type MinimapModelResult,
  type MinimapPhase,
  type readMinimapExperiments,
} from "./timelineMinimapHelpers";

export {
  commitMinimapScrub,
  computeScrubScrollOffset,
  createRemoteScrubState,
  handleMinimapLostCapture,
  handleMinimapPointerCancel,
  handleMinimapPointerDown,
  handleMinimapPointerLeave,
  handleMinimapPointerMove,
  handleMinimapPointerUp,
  handleMinimapTickKeyDown,
  type MinimapRailHandlerContext,
  type MinimapScrubSession,
  type RemoteScrubState,
} from "./timelineMinimapScrub";

export function commitMinimapJump(args: {
  turnIndex: number;
  entries: MinimapModelResult["entries"];
  virtualizer: ChatVirtualizerHandle;
  topInset: number;
  warmIndexOnce: () => void;
  loadThrough?: (seq: number) => Promise<unknown>;
  allowRemoteLoad: boolean;
  lastJumpedIdRef?: { current: string | null };
}): void {
  const { turnIndex, entries, virtualizer, topInset, warmIndexOnce, loadThrough, allowRemoteLoad, lastJumpedIdRef } =
    args;
  const turn = entries.at(turnIndex);
  if (!turn) return;
  if (turn.index >= 0) {
    if (lastJumpedIdRef && lastJumpedIdRef.current === turn.id && !allowRemoteLoad) return;
    if (lastJumpedIdRef) lastJumpedIdRef.current = turn.id;
    jumpToVirtualTurn({ virtualizer, turn, topInset });
    return;
  }
  if (!allowRemoteLoad) return;
  if (lastJumpedIdRef) lastJumpedIdRef.current = turn.id;
  if (turn.pending) {
    warmIndexOnce();
    return;
  }
  const seq = turnSeqFromId(turn.id);
  if (seq !== undefined && loadThrough) {
    virtualizer.jumpToRow(turn.id, topInset + LANDING_OFFSET);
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

export function buildMinimapNavDataAttrs(args: { side: RailSide; phase: MinimapPhase; show: RailShow }) {
  return {
    "data-side": args.side,
    "data-hovering": args.phase.kind === "hover" || args.phase.kind === "scrub" || undefined,
    "data-scrubbing": args.phase.kind === "scrub" || undefined,
    "data-reduce": reducedMotion() || undefined,
    "data-show": args.show === "prompts" ? undefined : args.show,
  };
}

export function deriveMinimapCardState(args: {
  entries: MinimapModelResult["entries"];
  phase: MinimapPhase;
  slotCount: number;
  previews: Readonly<Record<string, readonly ReplyBlock[]>>;
  boxTop: number;
  foot: number;
  viewportHeight: number;
}) {
  const count = args.entries.length;
  const activeTurnIndex =
    args.phase.kind === "idle" || count <= 0 ? undefined : Math.max(0, Math.min(count - 1, args.phase.turnIndex));
  const activeSlotIndex =
    activeTurnIndex !== undefined ? slotIndexForTurn(activeTurnIndex, args.slotCount, count) : undefined;
  const activeTurn = activeTurnIndex !== undefined ? args.entries.at(activeTurnIndex) : undefined;
  const cardCenter = activeSlotIndex !== undefined ? args.boxTop + (activeSlotIndex + 0.5) * ROW_PITCH : args.boxTop;
  const cardReply = resolveCardReply(activeTurn, args.previews);
  const positionLabel =
    activeTurnIndex !== undefined && count > 1
      ? `${(activeTurnIndex + 1).toLocaleString()} / ${count.toLocaleString()}`
      : undefined;
  const visibleCard =
    activeTurn && activeTurnIndex !== undefined && activeSlotIndex !== undefined
      ? { activeTurn, activeTurnIndex, activeSlotIndex, scrubbing: args.phase.kind === "scrub" }
      : null;
  return {
    activeTurnIndex,
    activeSlotIndex,
    cardCenter,
    cardReply,
    positionLabel,
    cardViewportHeight: args.foot || args.viewportHeight,
    visibleCard,
  };
}

export function requestPromptIndexOnce(
  loadPromptIndex: (() => Promise<boolean>) | undefined,
  pendingCount: number,
  askedSessionRef: { current: string | undefined },
  sessionId: string,
): void {
  if (!loadPromptIndex || pendingCount <= 0 || askedSessionRef.current === sessionId) return;
  askedSessionRef.current = sessionId;
  void loadPromptIndex();
}
