// Continuous loaded-window scrubbing, single-flight remote scrubbing, and pointer/keyboard rail handlers.
import type React from "react";
import type { ChatVirtualizerHandle } from "../../../ui/chat/useChatVirtualizer";
import { LANDING_OFFSET, type MinimapTurn } from "../threadMinimap/model";
import { commitMinimapJump } from "./timelineMinimapActions";
import {
  isPointInsideElement,
  isRelatedTargetInside,
  jumpToVirtualTurn,
  scrubTargetAtClientY,
  turnSeqFromId,
  type MinimapModelResult,
  type MinimapPhase,
  type MinimapUiAction,
  type ScrubTarget,
} from "./timelineMinimapHelpers";

export type RemoteScrubState = {
  inFlight: boolean;
  lastRequestedSeq: number | null;
  queued: { seq: number; rowId: string; topOffset: number } | null;
  sessionId: string;
};

export type MinimapScrubSession = {
  active: boolean;
  pointerId: number | null;
  startY: number;
  moved: boolean;
};

export type MinimapRailHandlerContext = {
  entries: MinimapModelResult["entries"];
  virtualizer: ChatVirtualizerHandle;
  topInset: number;
  sessionId: string;
  phase: MinimapPhase;
  cardRef: React.RefObject<HTMLDivElement | null>;
  scrubRef: React.RefObject<MinimapScrubSession | null>;
  remoteScrubRef: React.RefObject<RemoteScrubState | null>;
  warmIndexOnce: () => void;
  maybeLoadPreview: (turn: MinimapTurn | undefined) => void;
  loadThrough?: (seq: number) => Promise<unknown>;
  dispatch: React.Dispatch<MinimapUiAction>;
};

export function createRemoteScrubState(): RemoteScrubState {
  return { inFlight: false, lastRequestedSeq: null, queued: null, sessionId: "" };
}

/** Computes a smooth continuous scroll offset inside the currently loaded window for live pointer scrubbing. */
export function computeScrubScrollOffset(args: {
  entries: MinimapModelResult["entries"];
  target: ScrubTarget;
  virtualizer: ChatVirtualizerHandle;
  topInset: number;
}): number | undefined {
  const { entries, target, virtualizer, topInset } = args;
  const count = entries.length;
  if (count <= 0) return undefined;
  const turnLo = entries.at(target.loTurnIndex);
  if (!turnLo || turnLo.index < 0) return undefined;
  const snap = virtualizer.getSnapshot();
  const maxScroll = Math.max(0, snap.totalSize - snap.viewportHeight);
  if (target.ratio <= 0.001 && entries.heldStart === 0) return 0;
  const startLo = virtualizer.getItemStart(turnLo.index);
  if (startLo === undefined) return undefined;
  const offset = topInset + LANDING_OFFSET;
  const topLo = Math.max(0, startLo - offset);
  if (target.fraction <= 0) return Math.min(maxScroll, topLo);
  let topHi = topLo;
  if (target.loTurnIndex + 1 < count) {
    const turnHi = entries.at(target.loTurnIndex + 1);
    if (turnHi && turnHi.index >= 0) {
      const startHi = virtualizer.getItemStart(turnHi.index);
      if (startHi !== undefined) topHi = Math.max(topLo, startHi - offset);
    } else {
      topHi = maxScroll;
    }
  } else {
    topHi = maxScroll;
  }
  return Math.min(maxScroll, Math.max(0, topLo + (topHi - topLo) * target.fraction));
}

function pumpRemoteScrub(
  state: RemoteScrubState,
  loadThrough: (seq: number) => Promise<unknown>,
  virtualizer: ChatVirtualizerHandle,
): void {
  if (state.inFlight || !state.queued) return;
  const next = state.queued;
  state.queued = null;
  if (next.seq === state.lastRequestedSeq) return;
  state.inFlight = true;
  state.lastRequestedSeq = next.seq;
  const sid = state.sessionId;
  virtualizer.jumpToRow(next.rowId, next.topOffset);
  void loadThrough(next.seq)
    .catch(() => false)
    .finally(() => {
      state.inFlight = false;
      if (state.sessionId !== sid) return;
      if (state.queued) pumpRemoteScrub(state, loadThrough, virtualizer);
    });
}

/** Live scrubber handler for mousedown/pointerdown + mousemove/pointermove:
 *  - Loaded turns scrub continuously at 60 fps (or snap cleanly on click/release).
 *  - Unloaded turns run single-flight coalesced loadThrough(seq) live while dragging so the
 *    transcript tracks the pointer across 10k+ turn histories without RPC storms. */
export function commitMinimapScrub(args: {
  target: ScrubTarget;
  entries: MinimapModelResult["entries"];
  virtualizer: ChatVirtualizerHandle;
  topInset: number;
  sessionId: string;
  warmIndexOnce: () => void;
  loadThrough?: (seq: number) => Promise<unknown>;
  remoteState: RemoteScrubState;
  snapToTurn: boolean;
}): void {
  const { target, entries, virtualizer, topInset, sessionId, warmIndexOnce, loadThrough, remoteState, snapToTurn } =
    args;
  if (remoteState.sessionId !== sessionId) {
    remoteState.sessionId = sessionId;
    remoteState.queued = null;
    remoteState.lastRequestedSeq = null;
  }
  const turn = entries.at(snapToTurn ? target.turnIndex : target.loTurnIndex) ?? entries.at(target.turnIndex);
  if (!turn) return;
  if (turn.index >= 0) {
    remoteState.queued = null;
    remoteState.lastRequestedSeq = null;
    if (!snapToTurn) {
      const continuous = computeScrubScrollOffset({ entries, target, virtualizer, topInset });
      if (continuous !== undefined) {
        virtualizer.scrollToOffset(continuous);
        return;
      }
    }
    jumpToVirtualTurn({ virtualizer, turn, topInset });
    return;
  }
  if (turn.pending) {
    warmIndexOnce();
    return;
  }
  const seq = turnSeqFromId(turn.id);
  if (seq === undefined || !loadThrough) return;
  const topOffset = topInset + LANDING_OFFSET;
  remoteState.queued = { seq, rowId: turn.id, topOffset };
  pumpRemoteScrub(remoteState, loadThrough, virtualizer);
}

function setPointerCaptureSafely(el: HTMLElement, pointerId: number | null): void {
  if (pointerId === null || typeof el.setPointerCapture !== "function") return;
  try {
    el.setPointerCapture(pointerId);
  } catch {
    // Synthetic or non-capturable pointers still scrub cleanly over the rail.
  }
}

function releasePointerCaptureSafely(el: HTMLElement, pointerId: number | null | undefined): void {
  if (pointerId === null || pointerId === undefined || typeof el.hasPointerCapture !== "function") return;
  if (!el.hasPointerCapture(pointerId)) return;
  try {
    el.releasePointerCapture(pointerId);
  } catch {
    // Ignore already-released capture.
  }
}

function scrubAt(ctx: MinimapRailHandlerContext, railEl: HTMLElement, clientY: number, snapToTurn: boolean) {
  const target = scrubTargetAtClientY(railEl, ctx.entries.length, clientY);
  if (!target) return undefined;
  ctx.maybeLoadPreview(ctx.entries.at(target.turnIndex));
  if (!ctx.remoteScrubRef.current) ctx.remoteScrubRef.current = createRemoteScrubState();
  commitMinimapScrub({
    target,
    entries: ctx.entries,
    virtualizer: ctx.virtualizer,
    topInset: ctx.topInset,
    sessionId: ctx.sessionId,
    warmIndexOnce: ctx.warmIndexOnce,
    loadThrough: ctx.loadThrough,
    remoteState: ctx.remoteScrubRef.current,
    snapToTurn,
  });
  return target;
}

function beginScrub(ctx: MinimapRailHandlerContext, railEl: HTMLElement, clientY: number, pointerId: number | null) {
  const target = scrubTargetAtClientY(railEl, ctx.entries.length, clientY);
  if (!target) return;
  ctx.warmIndexOnce();
  if (ctx.remoteScrubRef.current) ctx.remoteScrubRef.current.lastRequestedSeq = null;
  ctx.scrubRef.current = { active: true, pointerId, startY: clientY, moved: false };
  setPointerCaptureSafely(railEl, pointerId);
  ctx.dispatch({ type: "scrubStart", turnIndex: target.turnIndex });
  scrubAt(ctx, railEl, clientY, true);
}

function endScrub(ctx: MinimapRailHandlerContext, railEl: HTMLElement, clientY: number, insideRail: boolean) {
  const active = ctx.scrubRef.current;
  if (!active?.active && ctx.phase.kind !== "scrub") return;
  ctx.scrubRef.current = null;
  releasePointerCaptureSafely(railEl, active?.pointerId);
  const target = scrubTargetAtClientY(railEl, ctx.entries.length, clientY);
  const finalTurn = target?.turnIndex ?? (ctx.phase.kind === "scrub" ? ctx.phase.turnIndex : 0);
  ctx.dispatch({ type: "scrubEnd", insideRail, turnIndex: finalTurn });
  if (target) {
    scrubAt(ctx, railEl, clientY, !active?.moved);
  } else {
    commitMinimapJump({
      turnIndex: finalTurn,
      entries: ctx.entries,
      virtualizer: ctx.virtualizer,
      topInset: ctx.topInset,
      warmIndexOnce: ctx.warmIndexOnce,
      loadThrough: ctx.loadThrough,
      allowRemoteLoad: true,
    });
  }
}

export function handleMinimapPointerDown(event: React.PointerEvent<HTMLElement>, ctx: MinimapRailHandlerContext): void {
  if (event.button !== 0) return;
  if (event.target instanceof Element && event.target.closest(".acpmux-minimap__show")) return;
  event.preventDefault();
  beginScrub(ctx, event.currentTarget, event.clientY, event.pointerId);
}

export function handleMinimapPointerMove(event: React.PointerEvent<HTMLElement>, ctx: MinimapRailHandlerContext): void {
  const active = ctx.scrubRef.current;
  if (active?.active) {
    if (event.buttons === 0) {
      endScrub(ctx, event.currentTarget, event.clientY, false);
      return;
    }
    if (Math.abs(event.clientY - active.startY) >= 2) active.moved = true;
    const target = scrubAt(ctx, event.currentTarget, event.clientY, !active.moved);
    if (target) ctx.dispatch({ type: "scrubMove", turnIndex: target.turnIndex });
    return;
  }
  if (event.target instanceof Element && event.target.closest(".acpmux-minimap__show")) return;
  if ((event.buttons & 1) === 1 && window.getSelection()?.isCollapsed !== false) {
    beginScrub(ctx, event.currentTarget, event.clientY, event.pointerId);
    return;
  }
  const target = scrubTargetAtClientY(event.currentTarget, ctx.entries.length, event.clientY);
  if (!target) return;
  ctx.maybeLoadPreview(ctx.entries.at(target.turnIndex));
  ctx.dispatch({ type: "hover", turnIndex: target.turnIndex });
}

export function handleMinimapPointerUp(event: React.PointerEvent<HTMLElement>, ctx: MinimapRailHandlerContext): void {
  if (!ctx.scrubRef.current?.active && ctx.phase.kind !== "scrub") return;
  endScrub(
    ctx,
    event.currentTarget,
    event.clientY,
    isPointInsideElement(event.currentTarget, event.clientX, event.clientY),
  );
}

export function handleMinimapPointerCancel(
  event: React.PointerEvent<HTMLElement>,
  ctx: MinimapRailHandlerContext,
): void {
  if (!ctx.scrubRef.current?.active && ctx.phase.kind !== "scrub") return;
  endScrub(ctx, event.currentTarget, event.clientY, false);
}

export function handleMinimapLostCapture(ctx: MinimapRailHandlerContext): void {
  if (!ctx.scrubRef.current?.active && ctx.phase.kind !== "scrub") return;
  ctx.scrubRef.current = null;
  ctx.dispatch({
    type: "scrubEnd",
    insideRail: false,
    turnIndex: ctx.phase.kind === "scrub" ? ctx.phase.turnIndex : 0,
  });
}

export function handleMinimapPointerLeave(
  event: React.PointerEvent<HTMLElement>,
  ctx: MinimapRailHandlerContext,
): void {
  if (ctx.scrubRef.current?.active || ctx.phase.kind === "scrub") return;
  if (isRelatedTargetInside(ctx.cardRef.current, event.relatedTarget)) return;
  ctx.dispatch({ type: "leave" });
}

export function handleMinimapTickKeyDown(
  event: React.KeyboardEvent<HTMLButtonElement>,
  currentTurnIndex: number,
  ctx: MinimapRailHandlerContext,
): void {
  const jump = (turnIndex: number) =>
    commitMinimapJump({
      turnIndex,
      entries: ctx.entries,
      virtualizer: ctx.virtualizer,
      topInset: ctx.topInset,
      warmIndexOnce: ctx.warmIndexOnce,
      loadThrough: ctx.loadThrough,
      allowRemoteLoad: true,
    });
  if (event.key === "Enter" || event.key === " ") {
    event.preventDefault();
    jump(currentTurnIndex);
    return;
  }
  const count = ctx.entries.length;
  let next: number | undefined;
  if (event.key === "ArrowUp") next = Math.max(0, currentTurnIndex - 1);
  else if (event.key === "ArrowDown") next = Math.min(count - 1, currentTurnIndex + 1);
  else if (event.key === "Home") next = 0;
  else if (event.key === "End") next = count - 1;
  if (next === undefined || next === currentTurnIndex) return;
  event.preventDefault();
  ctx.dispatch({ type: "focus", turnIndex: next });
  ctx.maybeLoadPreview(ctx.entries.at(next));
  jump(next);
}
