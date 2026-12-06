// Pure geometry, turn-index, and placement helpers for the pretext-free TimelineMinimap rail.
// Reads row offsets directly from @tanstack/virtual-core — zero pretext, zero PlacedLayout.
import type React from "react";
import { experimentArm } from "../../../experiments/experiment";
import type { ChatVirtualizerHandle } from "../../../ui/chat/useChatVirtualizer";
import type { ChatDisplay } from "../chatDisplay";
import { chatColumnOf } from "../chatWidth";
import { transcriptColumn, type AcpmuxRow } from "../model";
import { PromptHeads } from "../promptHeads";
import { threadMinimapHeight } from "../threadMinimap/height.experiment";
import { threadMinimapLayout } from "../threadMinimap/layout.experiment";
import { LIT_OPACITY, threadMinimapLit } from "../threadMinimap/lit.experiment";
import { MARK_OPACITY, threadMinimapMark } from "../threadMinimap/mark.experiment";
import {
  LANDING_OFFSET,
  ROW_PITCH,
  TICK_BOX,
  keepsIndexed,
  minimapTurns,
  railEntries,
  railPlacement,
  tickLength,
  tickProgress,
  type MinimapTurn,
  type MinimapTurns,
  type ReplyBlock,
  type RowTops,
  type TurnBand,
} from "../threadMinimap/model";
import { seededPromptCount } from "../threadMinimap/railCountSeed";
import { RailRows, turnRows } from "../threadMinimap/railRows";
import type { RailShow } from "../threadMinimap/railShow";
import type { RailSide } from "../threadMinimap/railSide";
import { ZipperWave } from "../threadMinimap/hoverWave";

export type MinimapModelResult = {
  snapshot: MinimapTurns;
  entries: RailRows<MinimapTurn>;
  loadedTurns: readonly MinimapTurn[];
  loadedTicks: MinimapTurns["ticks"];
};

const PREVIOUS_SNAPSHOT_LIMIT = 8;
const previousBySession = new Map<string, MinimapTurns>();

export function buildMinimapModel(args: {
  rows: readonly AcpmuxRow[];
  sessionId: string;
  earlier?: PromptHeads;
  later?: PromptHeads;
  promptCount?: number;
  show: RailShow;
}): MinimapModelResult {
  const { rows, sessionId, earlier, later, promptCount, show } = args;
  const cacheKey = sessionId || "__default__";
  const previous = previousBySession.get(cacheKey);
  const seeded = seededPromptCount(sessionId || undefined, promptCount);
  const snapshot = minimapTurns(
    rows,
    sessionId,
    previous,
    undefined,
    earlier ?? PromptHeads.EMPTY,
    seeded ?? 0,
    later ?? PromptHeads.EMPTY,
  );
  previousBySession.delete(cacheKey);
  previousBySession.set(cacheKey, snapshot);
  if (previousBySession.size > PREVIOUS_SNAPSHOT_LIMIT) {
    const oldest = previousBySession.keys().next().value;
    if (oldest !== undefined) previousBySession.delete(oldest);
  }
  const keepHistory = keepsIndexed(show);
  const personsEarlier = PromptHeads.persons(snapshot.earlier ?? PromptHeads.EMPTY);
  const personsLater = PromptHeads.persons(snapshot.later ?? PromptHeads.EMPTY);
  const filtered = railEntries(snapshot.turns, snapshot.ticks, 0, show);
  const keptEarlier = keepHistory ? personsEarlier : PromptHeads.EMPTY;
  const keptLater = keepHistory ? personsLater : PromptHeads.EMPTY;
  const pendingCount = show === "prompts" ? (snapshot.pendingCount ?? 0) : 0;
  // Fall back to all loaded turns when a chat has only non-user/agent prompts so automated/Chief threads remain scrubbable.
  const hasPersonEntries =
    filtered.turns.length > 0 || keptEarlier.length > 0 || keptLater.length > 0 || pendingCount > 0;
  const activeTurns = hasPersonEntries || show !== "prompts" ? filtered.turns : snapshot.turns;
  const activeEarlier = hasPersonEntries || show !== "prompts" ? keptEarlier : (snapshot.earlier ?? PromptHeads.EMPTY);
  const activeLater = hasPersonEntries || show !== "prompts" ? keptLater : (snapshot.later ?? PromptHeads.EMPTY);
  const entries = turnRows(activeTurns, pendingCount, sessionId, activeEarlier, activeLater);
  return {
    snapshot,
    entries,
    loadedTurns: snapshot.turns,
    loadedTicks: snapshot.ticks,
  };
}

export function buildVirtualRowTops(virtualizer: ChatVirtualizerHandle, count: number): RowTops {
  const tops: RowTops = (index) => (index >= 0 && index < count ? virtualizer.getItemStart(index) : undefined);
  tops.end = (index) => (index >= 0 && index < count ? virtualizer.getItemEnd(index) : undefined);
  return tops;
}

export function resolveMinimapPlacement(args: {
  paneWidth: number;
  display: ChatDisplay;
  scale: number;
  side: RailSide;
}): ReturnType<typeof railPlacement> {
  const { paneWidth, display, scale } = args;
  if (paneWidth <= 0) return railPlacement(0);
  const column = chatColumnOf(display, scale);
  const { inset } = transcriptColumn(paneWidth, column);
  return railPlacement(paneWidth, inset);
}

export function turnSeqFromId(id: string): number | undefined {
  const match = /^user-(\d+)$/.exec(id);
  return match ? Number(match[1]) : undefined;
}

export function rowIndexAtClientY(listNode: HTMLElement | null, count: number, clientY: number): number | undefined {
  if (!listNode || count <= 0) return undefined;
  const rect = listNode.getBoundingClientRect();
  const raw = Math.floor((clientY - rect.top + listNode.scrollTop) / ROW_PITCH);
  return Math.max(0, Math.min(count - 1, raw));
}

export function isRelatedTargetInside(container: HTMLElement | null, relatedTarget: EventTarget | null): boolean {
  return container !== null && relatedTarget instanceof Node && container.contains(relatedTarget);
}

export class MinimapController {
  private indexAskedSession: string | undefined;
  private pendingJump: { sessionId: string; id: string } | undefined;
  private wave: ZipperWave | undefined;

  shouldAskIndex(sessionId: string): boolean {
    if (this.indexAskedSession === sessionId) return false;
    this.indexAskedSession = sessionId;
    return true;
  }

  setPendingJump(sessionId: string, id: string): void {
    this.pendingJump = { sessionId, id };
  }

  clearPendingJump(): void {
    this.pendingJump = undefined;
  }

  getPendingJump(sessionId: string): string | undefined {
    return this.pendingJump?.sessionId === sessionId ? this.pendingJump.id : undefined;
  }

  aimWave(rail: () => HTMLElement | null, list: () => HTMLElement | null, rows: () => number, clientY: number): void {
    this.wave ??= new ZipperWave(rail, list, rows, ROW_PITCH);
    this.wave.aim(clientY);
  }

  releaseWave(): void {
    this.wave?.release();
  }

  leaveWave(): void {
    this.wave?.leave();
  }

  dispose(): void {
    this.wave?.leave();
    this.wave = undefined;
  }
}

export type MinimapSlot =
  | { readonly kind: "gap"; readonly key: string; readonly height: number }
  | {
      readonly kind: "tick";
      readonly key: string;
      readonly index: number;
      readonly turn: MinimapTurn;
      readonly tone: "active" | "current" | "rest";
      readonly scaleX: number;
      readonly lengthPx: number;
    };

export function buildMinimapSlots(args: {
  entries: RailRows<MinimapTurn>;
  ranges: ReadonlyArray<readonly [number, number]>;
  band: TurnBand;
  activeIndex: number | undefined;
}): readonly MinimapSlot[] {
  const { entries, ranges, band, activeIndex } = args;
  const count = entries.length;
  const slots: MinimapSlot[] = [];
  let cursor = 0;
  for (const [start, end] of ranges) {
    if (start > cursor) {
      slots.push({ kind: "gap", key: `sp-${cursor}`, height: (start - cursor) * ROW_PITCH });
    }
    for (let idx = start; idx < end; idx += 1) {
      const turn = entries.at(idx);
      if (!turn) continue;
      const isLit = idx >= band.lit && idx <= band.end;
      const tone = idx === activeIndex ? "active" : isLit ? "current" : "rest";
      const lengthPx = tickLength(tickProgress(activeIndex !== undefined ? Math.abs(idx - activeIndex) : undefined));
      slots.push({
        kind: "tick",
        key: turn.key,
        index: idx,
        turn,
        tone,
        scaleX: lengthPx / TICK_BOX,
        lengthPx,
      });
    }
    cursor = end;
  }
  if (cursor < count) {
    slots.push({ kind: "gap", key: `sp-tail-${cursor}`, height: (count - cursor) * ROW_PITCH });
  }
  return slots;
}

export type MinimapUiState = Readonly<{
  hovered: number | undefined;
  focused: number | undefined;
  scrubbing: boolean;
  listScrollTop: number;
}>;

export type MinimapUiAction =
  | { type: "hover"; index: number | undefined }
  | { type: "focus"; index: number }
  | { type: "blur"; index: number }
  | { type: "scrubStart"; index: number }
  | { type: "scrubEnd" }
  | { type: "scroll"; top: number };

export const INITIAL_MINIMAP_UI: MinimapUiState = Object.freeze({
  hovered: undefined,
  focused: undefined,
  scrubbing: false,
  listScrollTop: 0,
});

export function minimapUiReducer(state: MinimapUiState, action: MinimapUiAction): MinimapUiState {
  switch (action.type) {
    case "hover":
      return state.hovered === action.index ? state : { ...state, hovered: action.index };
    case "focus":
      return state.focused === action.index ? state : { ...state, focused: action.index };
    case "blur":
      return state.focused === action.index ? { ...state, focused: undefined } : state;
    case "scrubStart":
      return { ...state, scrubbing: true, hovered: action.index };
    case "scrubEnd":
      return state.scrubbing ? { ...state, scrubbing: false } : state;
    case "scroll":
      return state.listScrollTop === action.top ? state : { ...state, listScrollTop: action.top };
  }
}

export function readMinimapExperiments() {
  return {
    layoutArm: experimentArm(threadMinimapLayout),
    heightArm: experimentArm(threadMinimapHeight),
    lit: LIT_OPACITY[experimentArm(threadMinimapLit)],
    mark: MARK_OPACITY[experimentArm(threadMinimapMark)],
  };
}

export function jumpToVirtualTurn(args: {
  virtualizer: ChatVirtualizerHandle;
  turn: MinimapTurn;
  topInset: number;
}): void {
  const { virtualizer, turn, topInset } = args;
  if (turn.index < 0) return;
  const start = virtualizer.getItemStart(turn.index);
  if (start !== undefined) {
    virtualizer.scrollToOffset(Math.max(0, start - topInset - LANDING_OFFSET));
    return;
  }
  virtualizer.scrollToIndex(turn.index, { align: "start" });
}

export function shouldHideMinimap(args: {
  readOnly: boolean;
  arm: string;
  count: number;
  viewportHeight: number;
  height: number;
  minPrompts: number;
  rowPitch: number;
}): boolean {
  return (
    args.readOnly ||
    args.arm === "off" ||
    args.count < args.minPrompts ||
    args.viewportHeight <= 0 ||
    args.height < args.rowPitch
  );
}

export function resolveCardReply(
  activeTurn: MinimapTurn | undefined,
  previews: Readonly<Record<string, readonly ReplyBlock[]>>,
): readonly ReplyBlock[] {
  if (!activeTurn) return [];
  return activeTurn.reply.length > 0 ? activeTurn.reply : (previews[activeTurn.key] ?? []);
}

export function createMinimapPointerHandlers(args: {
  count: number;
  entries: ReturnType<typeof buildMinimapModel>["entries"];
  scrubbing: boolean;
  railRef: { current: HTMLElement | null };
  listRef: { current: HTMLOListElement | null };
  cardRef: { current: HTMLDivElement | null };
  getController: () => MinimapController;
  dispatch: (action: MinimapUiAction) => void;
  warmIndexOnce: () => void;
  jumpToTick: (index: number) => void;
  maybeLoadPreview: (turn: MinimapTurn) => void;
}) {
  const endScrub = (event: React.PointerEvent<HTMLElement>) => {
    if (!args.scrubbing) return;
    if (event.currentTarget.hasPointerCapture(event.pointerId)) {
      event.currentTarget.releasePointerCapture(event.pointerId);
    }
    args.dispatch({ type: "scrubEnd" });
  };
  return {
    onPointerEnter: args.warmIndexOnce,
    onPointerMove: (event: React.PointerEvent<HTMLElement>) => {
      const idx = rowIndexAtClientY(args.listRef.current, args.count, event.clientY);
      if (idx === undefined) return;
      args.dispatch({ type: "hover", index: idx });
      const turn = args.entries.at(idx);
      if (turn) args.maybeLoadPreview(turn);
      if (args.scrubbing) args.jumpToTick(idx);
      else
        args.getController().aimWave(
          () => args.railRef.current,
          () => args.listRef.current,
          () => args.count,
          event.clientY,
        );
    },
    onPointerDown: (event: React.PointerEvent<HTMLElement>) => {
      if (event.button !== 0) return;
      const idx = rowIndexAtClientY(args.listRef.current, args.count, event.clientY);
      if (idx === undefined) return;
      event.currentTarget.setPointerCapture(event.pointerId);
      args.dispatch({ type: "scrubStart", index: idx });
      args.getController().leaveWave();
      args.jumpToTick(idx);
    },
    onPointerUp: endScrub,
    onPointerCancel: endScrub,
    onLostPointerCapture: () => {
      if (args.scrubbing) args.dispatch({ type: "scrubEnd" });
    },
    onPointerLeave: (event: React.PointerEvent<HTMLElement>) => {
      if (args.scrubbing || isRelatedTargetInside(args.cardRef.current, event.relatedTarget)) return;
      args.getController().releaseWave();
      args.dispatch({ type: "hover", index: undefined });
    },
  };
}
