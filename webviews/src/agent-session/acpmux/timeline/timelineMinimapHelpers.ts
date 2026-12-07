// Pure geometry, full-thread proportional slot mapping, and phase reducer for TimelineMinimap.
// Single source of truth: every tick's tone, fisheye scale, and card position derive from one
// MinimapPhase enum and live @tanstack/virtual-core scroll coordinates — zero pretext, zero
// nested scroll container, zero listOrigin WeakMap, zero ZipperWave imperative DOM overrides.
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
} from "../threadMinimap/model";
import { seededPromptCount } from "../threadMinimap/railCountSeed";
import { RailRows, turnRows } from "../threadMinimap/railRows";
import type { RailShow } from "../threadMinimap/railShow";
import type { RailSide } from "../threadMinimap/railSide";

export const MAX_RAIL_SLOTS = 48;

export type MinimapModelResult = {
  snapshot: MinimapTurns;
  entries: RailRows<MinimapTurn>;
  loadedTurns: readonly MinimapTurn[];
  loadedTicks: MinimapTurns["ticks"];
};

export function buildMinimapModel(args: {
  rows: readonly AcpmuxRow[];
  sessionId: string;
  earlier?: PromptHeads;
  later?: PromptHeads;
  promptCount?: number;
  show: RailShow;
}): MinimapModelResult {
  const { rows, sessionId, earlier, later, promptCount, show } = args;
  const seeded = seededPromptCount(sessionId || undefined, promptCount);
  const snapshot = minimapTurns(
    rows,
    sessionId,
    undefined,
    undefined,
    earlier ?? PromptHeads.EMPTY,
    seeded ?? 0,
    later ?? PromptHeads.EMPTY,
  );
  const keepHistory = keepsIndexed(show);
  const personsEarlier = PromptHeads.persons(snapshot.earlier ?? PromptHeads.EMPTY);
  const personsLater = PromptHeads.persons(snapshot.later ?? PromptHeads.EMPTY);
  const filtered = railEntries(snapshot.turns, snapshot.ticks, 0, show);
  const keptEarlier = keepHistory ? personsEarlier : PromptHeads.EMPTY;
  const keptLater = keepHistory ? personsLater : PromptHeads.EMPTY;
  const pendingCount = show === "prompts" ? (snapshot.pendingCount ?? 0) : 0;
  // Fall back consistently to all turns when loaded turns contain only non-person/agent prompts
  // so automated or Chief threads stay scrubbable without flipping when the prompt index resolves.
  const hasPersonEntries =
    filtered.turns.length > 0 ||
    keptEarlier.length > 0 ||
    keptLater.length > 0 ||
    (snapshot.turns.length === 0 && pendingCount > 0);
  const activeTurns = hasPersonEntries || show !== "prompts" ? filtered.turns : snapshot.turns;
  const activeEarlier = hasPersonEntries || show !== "prompts" ? keptEarlier : (snapshot.earlier ?? PromptHeads.EMPTY);
  const activeLater = hasPersonEntries || show !== "prompts" ? keptLater : (snapshot.later ?? PromptHeads.EMPTY);
  const activePending = hasPersonEntries || show !== "prompts" ? pendingCount : Math.max(0, pendingCount);
  const entries = turnRows(activeTurns, activePending, sessionId, activeEarlier, activeLater);
  return {
    snapshot,
    entries,
    loadedTurns: snapshot.turns,
    loadedTicks: snapshot.ticks,
  };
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

/** Number of visual tick slots rendered on screen (1:1 up to 48 turns, proportional 0%..100% beyond). */
export function computeRailSlotCount(count: number, maxHeight: number): number {
  if (count <= 0 || maxHeight < ROW_PITCH) return 0;
  const maxSlots = Math.max(1, Math.min(MAX_RAIL_SLOTS, Math.floor(maxHeight / ROW_PITCH)));
  return Math.min(count, maxSlots);
}

/** Representative turn index [0 .. count-1] for visual slot [0 .. slotCount-1]. */
export function turnIndexForSlot(slot: number, slotCount: number, count: number): number {
  if (count <= 1 || slotCount <= 1) return 0;
  const clamped = Math.max(0, Math.min(slotCount - 1, slot));
  if (count <= slotCount) return clamped;
  return Math.round((clamped / (slotCount - 1)) * (count - 1));
}

/** Visual slot [0 .. slotCount-1] corresponding to any turn index [0 .. count-1]. */
export function slotIndexForTurn(turnIndex: number, slotCount: number, count: number): number {
  if (count <= 1 || slotCount <= 1) return 0;
  const clamped = Math.max(0, Math.min(count - 1, turnIndex));
  if (count <= slotCount) return clamped;
  return Math.round((clamped / (count - 1)) * (slotCount - 1));
}

export type ScrubTarget = Readonly<{
  turnIndex: number;
  loTurnIndex: number;
  fraction: number;
  ratio: number;
}>;

/** Maps a pointer's clientY against the rail's live DOMRect to both a discrete turn index and continuous sub-turn fraction. */
export function scrubTargetAtClientY(
  railNode: HTMLElement | null,
  count: number,
  clientY: number,
): ScrubTarget | undefined {
  if (!railNode || count <= 0) return undefined;
  const rect = railNode.getBoundingClientRect();
  if (rect.height <= 0) return undefined;
  const ratio = Math.max(0, Math.min(1, (clientY - rect.top) / rect.height));
  if (count === 1) return { turnIndex: 0, loTurnIndex: 0, fraction: ratio, ratio };
  const pos = ratio * count;
  const loTurnIndex = Math.max(0, Math.min(count - 1, Math.floor(pos)));
  const fraction = Math.max(0, Math.min(1, pos - loTurnIndex));
  const turnIndex =
    Math.abs(rect.height - count * ROW_PITCH) < 1
      ? loTurnIndex
      : Math.max(0, Math.min(count - 1, Math.round(ratio * (count - 1))));
  return { turnIndex, loTurnIndex, fraction, ratio };
}

/** Maps a pointer's clientY against the rail's live DOMRect to a turn index across the full thread. */
export function turnIndexAtClientY(railNode: HTMLElement | null, count: number, clientY: number): number | undefined {
  return scrubTargetAtClientY(railNode, count, clientY)?.turnIndex;
}

export function isRelatedTargetInside(container: HTMLElement | null, relatedTarget: EventTarget | null): boolean {
  return container !== null && relatedTarget instanceof Node && container.contains(relatedTarget);
}

export function isPointInsideElement(node: HTMLElement | null, clientX: number, clientY: number): boolean {
  if (!node) return false;
  const rect = node.getBoundingClientRect();
  return clientX >= rect.left && clientX <= rect.right && clientY >= rect.top && clientY <= rect.bottom;
}

export type SlotBand = Readonly<{
  firstSlot: number;
  lastSlot: number;
}>;

/** Computes which rail slots correspond to currently visible turns directly in virtualizer scroll coordinates. */
export function visibleSlotBand(args: {
  entries: RailRows<MinimapTurn>;
  virtualizer: ChatVirtualizerHandle;
  rowCount: number;
  scrollOffset: number;
  viewportHeight: number;
  topInset: number;
  foot: number;
  slotCount: number;
}): SlotBand {
  const { entries, virtualizer, rowCount, scrollOffset, viewportHeight, topInset, foot, slotCount } = args;
  const count = entries.length;
  if (count <= 0 || slotCount <= 0 || viewportHeight <= 0 || entries.heldStart >= count) {
    return { firstSlot: 0, lastSlot: -1 };
  }
  const viewTop = scrollOffset + topInset;
  const viewBottom = scrollOffset + Math.max(topInset, foot || viewportHeight);
  let firstVisibleTurn = -1;
  let lastVisibleTurn = -1;
  let activeTurnAbove = -1;
  for (let i = entries.heldStart; i < entries.laterStart; i += 1) {
    const turn = entries.at(i);
    if (!turn || turn.index < 0 || turn.index >= rowCount) continue;
    const start = virtualizer.getItemStart(turn.index);
    if (start === undefined) continue;
    const end = virtualizer.getItemEnd(turn.index) ?? start + 1;
    if (start <= viewTop + LANDING_OFFSET) activeTurnAbove = i;
    if (end > viewTop && start < viewBottom) {
      if (firstVisibleTurn < 0) firstVisibleTurn = i;
      lastVisibleTurn = i;
    }
  }
  if (firstVisibleTurn < 0) {
    const fallback = activeTurnAbove >= 0 ? activeTurnAbove : entries.heldStart;
    const slot = slotIndexForTurn(fallback, slotCount, count);
    return { firstSlot: slot, lastSlot: slot };
  }
  return {
    firstSlot: slotIndexForTurn(firstVisibleTurn, slotCount, count),
    lastSlot: slotIndexForTurn(lastVisibleTurn, slotCount, count),
  };
}

export type MinimapSlot = Readonly<{
  key: string;
  slotIndex: number;
  turnIndex: number;
  turn: MinimapTurn;
  tone: "active" | "current" | "rest";
  scaleX: number;
  lengthPx: number;
  bookmarked: boolean;
}>;

export function buildMinimapSlots(args: {
  entries: RailRows<MinimapTurn>;
  slotCount: number;
  band: SlotBand;
  activeSlotIndex: number | undefined;
  isBookmarked?: (turn: MinimapTurn) => boolean;
}): readonly MinimapSlot[] {
  const { entries, slotCount, band, activeSlotIndex, isBookmarked } = args;
  const count = entries.length;
  if (count <= 0 || slotCount <= 0) return [];
  const slots: MinimapSlot[] = [];
  for (let slotIndex = 0; slotIndex < slotCount; slotIndex += 1) {
    const turnIndex = turnIndexForSlot(slotIndex, slotCount, count);
    const turn = entries.at(turnIndex);
    if (!turn) continue;
    const isCurrent = slotIndex >= band.firstSlot && slotIndex <= band.lastSlot;
    const tone = slotIndex === activeSlotIndex ? "active" : isCurrent ? "current" : "rest";
    const distance = activeSlotIndex !== undefined ? Math.abs(slotIndex - activeSlotIndex) : undefined;
    const lengthPx = tickLength(tickProgress(distance));
    let bookmarked = Boolean(isBookmarked?.(turn));
    if (!bookmarked && isBookmarked && count > slotCount) {
      const rangeStart = Math.floor((slotIndex / slotCount) * count);
      const rangeEnd = Math.min(count, Math.ceil(((slotIndex + 1) / slotCount) * count));
      for (let t = rangeStart; t < rangeEnd; t += 1) {
        const candidate = entries.at(t);
        if (candidate && isBookmarked(candidate)) {
          bookmarked = true;
          break;
        }
      }
    }
    slots.push({
      key: count <= slotCount ? turn.key : `slot-${slotIndex}`,
      slotIndex,
      turnIndex,
      turn,
      tone,
      scaleX: lengthPx / TICK_BOX,
      lengthPx,
      bookmarked,
    });
  }
  return slots;
}

export type MinimapPhase =
  | { readonly kind: "idle" }
  | { readonly kind: "hover"; readonly turnIndex: number }
  | { readonly kind: "focus"; readonly turnIndex: number }
  | { readonly kind: "scrub"; readonly turnIndex: number };

export type MinimapUiAction =
  | { readonly type: "hover"; readonly turnIndex: number }
  | { readonly type: "leave" }
  | { readonly type: "focus"; readonly turnIndex: number }
  | { readonly type: "blur" }
  | { readonly type: "scrubStart"; readonly turnIndex: number }
  | { readonly type: "scrubMove"; readonly turnIndex: number }
  | { readonly type: "scrubEnd"; readonly insideRail: boolean; readonly turnIndex: number };

export const INITIAL_MINIMAP_PHASE: MinimapPhase = Object.freeze({ kind: "idle" });

export function minimapPhaseReducer(state: MinimapPhase, action: MinimapUiAction): MinimapPhase {
  switch (action.type) {
    case "hover":
      if (state.kind === "scrub") return state;
      return state.kind === "hover" && state.turnIndex === action.turnIndex
        ? state
        : { kind: "hover", turnIndex: action.turnIndex };
    case "leave":
      if (state.kind === "scrub" || state.kind === "idle") return state;
      return INITIAL_MINIMAP_PHASE;
    case "focus":
      if (state.kind === "scrub") return state;
      return state.kind === "focus" && state.turnIndex === action.turnIndex
        ? state
        : { kind: "focus", turnIndex: action.turnIndex };
    case "blur":
      return state.kind === "focus" ? INITIAL_MINIMAP_PHASE : state;
    case "scrubStart":
      return { kind: "scrub", turnIndex: action.turnIndex };
    case "scrubMove":
      if (state.kind !== "scrub") return state;
      return state.turnIndex === action.turnIndex ? state : { kind: "scrub", turnIndex: action.turnIndex };
    case "scrubEnd":
      if (state.kind !== "scrub") return state;
      return action.insideRail ? { kind: "hover", turnIndex: action.turnIndex } : INITIAL_MINIMAP_PHASE;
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
}): boolean {
  const { virtualizer, turn, topInset } = args;
  if (turn.index < 0) return false;
  if (typeof virtualizer.jumpToRow === "function") {
    return virtualizer.jumpToRow(turn.id, topInset + LANDING_OFFSET);
  }
  const start = virtualizer.getItemStart(turn.index);
  if (start !== undefined) {
    virtualizer.scrollToOffset(Math.max(0, start - topInset - LANDING_OFFSET));
    return true;
  }
  virtualizer.scrollToIndex(turn.index, { align: "start" });
  return true;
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
