// Shared types and immutable snapshot builders/comparators for useChatVirtualizer.
import type { ScrollToOptions, VirtualItem, Virtualizer } from "@tanstack/react-virtual";

export type VirtualKey = string | number | bigint;
export type ScrollToIndexOptions = ScrollToOptions;

export type ChatVirtualSnapshot = Readonly<{
  virtualItems: readonly VirtualItem[];
  totalSize: number;
  isAtEnd: boolean;
  isFollowing: boolean;
  jumpShown: boolean;
  distanceFromEnd: number;
  scrollOffset: number;
  viewportWidth: number;
  viewportHeight: number;
}>;

export type ChatVirtualizerOptions = {
  count: number;
  /** Optional item array identity for syncing offscreen size estimates when content changes in place. */
  items?: readonly unknown[];
  getItemKey: (index: number) => VirtualKey;
  estimateSize: (index: number) => number;
  /** Optional index lookup by durable row/message id for atomic jumpToRow(id). */
  getIndexById?: (id: string) => number;
  /** Optional predicate distinguishing durable content rows from ephemeral boundary dividers (e.g. date headers). */
  isStableAnchorIndex?: (index: number) => boolean;
  overscan?: number;
  paddingStart?: number;
  paddingEnd?: number;
  scrollEndThreshold?: number;
  followOnAppend?: boolean | ScrollBehavior;
  /** Optional scroll writer hook so chat timelines can route all scroll writes through one owner. */
  onWriteScrollTop?: (element: HTMLElement, top: number) => void;
  /** Called synchronously whenever sticky follow mode changes (including explicit park or RAF reconcile). */
  onFollowingChange?: (following: boolean) => void;
  /** Called when direct user scroll/wheel input occurs so callers can cancel pending reveals. */
  onUserInput?: () => void;
  /** Called when the reader wheels upward while already at scrollTop <= 0. */
  onWheelUpAtTop?: () => void;
  /** Optional index + key of the newest user prompt so mid-turn tail shrinks hold bottom room (#66758). */
  tailAnchorIndex?: number;
  tailAnchorKey?: VirtualKey;
  /** True while the active turn is running (arms tail-hold floor against mid-turn collapses). */
  working?: boolean;
  /** When true (older history still loading), seat a short transcript at the viewport's foot (#51174). */
  seatAtBottomWhenShort?: boolean;
  /** Initial index + sub-row offset to align on mount instead of jumping straight to the end. */
  initialIndex?: number;
  initialOffsetInItem?: number;
};

export type ChatVirtualizerHandle = Readonly<{
  snapshot: ChatVirtualSnapshot;
  getSnapshot: () => ChatVirtualSnapshot;
  viewportRef: (node: HTMLDivElement | null) => (() => void) | void;
  measureElement: (node: HTMLElement | null) => (() => void) | void;
  remeasureElement: (node: HTMLElement | null) => void;
  scrollToEnd: (options?: { behavior?: ScrollBehavior }) => void;
  scrollToIndex: (index: number, options?: ScrollToIndexOptions) => void;
  scrollToOffset: (offset: number, options?: ScrollToOptions) => void;
  /** Jump to a durable row id positioned `topOffset` px below the viewport top; defers atomically until loaded if absent. */
  jumpToRow: (rowId: string, topOffset?: number) => boolean;
  /** Cancel any deferred row jump awaiting history load. */
  clearPendingJump: () => void;
  /** Explicitly leave follow mode without moving scrollTop (e.g. Find selected a visible match). */
  park: () => void;
  /** Returns true when item `index` is already fully inside the current viewport. */
  isIndexVisible: (index: number) => boolean;
  getScrollElement: () => HTMLDivElement | null;
  getVirtualItemForOffset: (offset: number) => VirtualItem | undefined;
  getItemStart: (index: number) => number | undefined;
  getItemEnd: (index: number) => number | undefined;
}>;

export type ParkedAnchor = {
  key: VirtualKey;
  index: number;
  start: number;
  offsetInViewport: number;
};

export const JUMP_HIDE_THRESHOLD = 24;

export const EMPTY_SNAPSHOT: ChatVirtualSnapshot = Object.freeze({
  virtualItems: Object.freeze([]),
  totalSize: 0,
  isAtEnd: true,
  isFollowing: true,
  jumpShown: false,
  distanceFromEnd: 0,
  scrollOffset: 0,
  viewportWidth: 0,
  viewportHeight: 0,
});

export function buildChatSnapshot(args: {
  virtualizer: Virtualizer<HTMLDivElement, HTMLElement>;
  scrollElement: HTMLDivElement | null;
  showThreshold: number;
  isFollowing: boolean;
  prevJumpShown: boolean;
}): { snapshot: ChatVirtualSnapshot; jumpShown: boolean } {
  const { virtualizer, scrollElement, showThreshold, isFollowing, prevJumpShown } = args;
  const items = virtualizer.getVirtualItems();
  const totalSize = virtualizer.getTotalSize();
  const scrollOffset = scrollElement ? scrollElement.scrollTop : (virtualizer.scrollOffset ?? 0);
  const viewportWidth = scrollElement?.clientWidth ?? virtualizer.scrollRect?.width ?? 0;
  const viewportHeight = scrollElement?.clientHeight ?? virtualizer.scrollRect?.height ?? 0;
  const distanceFromEnd = scrollElement
    ? Math.max(0, totalSize - viewportHeight - scrollOffset)
    : virtualizer.getDistanceFromEnd();
  const isAtEnd = scrollElement ? distanceFromEnd <= showThreshold : true;
  let jumpShown = prevJumpShown;
  if (!scrollElement || distanceFromEnd <= JUMP_HIDE_THRESHOLD) {
    jumpShown = false;
  } else if (distanceFromEnd > showThreshold) {
    jumpShown = true;
  }
  const snapshot: ChatVirtualSnapshot = Object.freeze({
    virtualItems: items.length === 0 ? EMPTY_SNAPSHOT.virtualItems : Object.freeze([...items]),
    totalSize,
    isAtEnd,
    isFollowing,
    jumpShown,
    distanceFromEnd,
    scrollOffset,
    viewportWidth,
    viewportHeight,
  });
  return { snapshot, jumpShown };
}

export function sameVirtualItems(a: readonly VirtualItem[], b: readonly VirtualItem[]): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    const left = a[i]!;
    const right = b[i]!;
    if (
      left.key !== right.key ||
      left.index !== right.index ||
      left.start !== right.start ||
      left.size !== right.size ||
      left.end !== right.end
    ) {
      return false;
    }
  }
  return true;
}

export function sameSnapshot(a: ChatVirtualSnapshot, b: ChatVirtualSnapshot): boolean {
  return (
    a.totalSize === b.totalSize &&
    a.isAtEnd === b.isAtEnd &&
    a.isFollowing === b.isFollowing &&
    a.jumpShown === b.jumpShown &&
    a.distanceFromEnd === b.distanceFromEnd &&
    a.scrollOffset === b.scrollOffset &&
    a.viewportWidth === b.viewportWidth &&
    a.viewportHeight === b.viewportHeight &&
    sameVirtualItems(a.virtualItems, b.virtualItems)
  );
}
