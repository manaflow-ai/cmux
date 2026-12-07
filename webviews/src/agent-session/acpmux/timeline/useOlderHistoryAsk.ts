// Bidirectional history pagination controller for ChatTimeline.
// Handles initial short-viewport immediate fill, post-first-frame prefetch when filled,
// upward scroll/wheel-at-top asks, 500 ms retry on empty/failed settles, and generation
// isolation across session switches or disconnects.
import { useEffect, useLayoutEffect, useRef } from "react";
import type { ChatVirtualizerHandle } from "../../../ui/chat/useChatVirtualizer";
import type { AcpmuxRow } from "../model";

const OLDER_LOOKAHEAD_MS = 800;
const OLDER_VELOCITY_RESET_MS = 250;
const OLDER_RETRY_MS = 500;
const INITIAL_PREFETCH_VIEWPORTS = 6;

export type OlderHistoryAskParams = {
  virtualizer: ChatVirtualizerHandle;
  rows: readonly AcpmuxRow[];
  totalSize: number;
  sessionId?: string;
  canLoadOlder: boolean;
  historyFrom?: number;
  onLoadOlder?: (fill: boolean, rising: boolean, near: boolean) => Promise<void>;
  canLoadNewer: boolean;
  onLoadNewer?: () => Promise<void>;
};

export type OlderHistoryAskHandle = {
  checkOnScroll: (node: HTMLDivElement, rising: boolean) => void;
  askOnWheelUpAtTop: () => void;
};

type AskLiveState = {
  virtualizer: ChatVirtualizerHandle;
  rows: readonly AcpmuxRow[];
  totalSize: number;
  canLoadOlder: boolean;
  historyFrom?: number;
  onLoadOlder?: (fill: boolean, rising: boolean, near: boolean) => Promise<void>;
  canLoadNewer: boolean;
  onLoadNewer?: () => Promise<void>;
};

type AskMutableState = {
  gen: number;
  inFlight: boolean;
  retryTimer: ReturnType<typeof setTimeout> | undefined;
  deferredCancel: (() => void) | undefined;
  openAsked: boolean;
  lastAskKey: string | null;
  askSeq: number;
  newerInFlight: boolean;
  lastScrollTop: number | null;
  lastScrollAt: number;
  upwardSpeedPxPerMs: number;
  live: AskLiveState;
};

function scheduleAfterPaint(run: () => void): () => void {
  let cancelled = false;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let raf: number | undefined;
  const finish = () => {
    if (!cancelled) run();
  };
  if (typeof requestAnimationFrame === "function") {
    raf = requestAnimationFrame(() => {
      raf = undefined;
      timer = setTimeout(finish, 0);
    });
  } else {
    timer = setTimeout(finish, 0);
  }
  return () => {
    cancelled = true;
    if (raf !== undefined && typeof cancelAnimationFrame === "function") cancelAnimationFrame(raf);
    if (timer !== undefined) clearTimeout(timer);
  };
}

function clearAskTimers(state: AskMutableState): void {
  if (state.retryTimer !== undefined) {
    clearTimeout(state.retryTimer);
    state.retryTimer = undefined;
  }
  if (state.deferredCancel) {
    state.deferredCancel();
    state.deferredCancel = undefined;
  }
}

function edgeKeyOf(live: AskLiveState): string {
  return `${live.historyFrom ?? ""}:${live.rows[0]?.id ?? ""}:${live.rows.length}`;
}

function triggerOlderAsk(state: AskMutableState, fill: boolean, rising: boolean, near: boolean): void {
  const cur = state.live;
  if (!cur.canLoadOlder || !cur.onLoadOlder || state.inFlight) return;
  clearAskTimers(state);
  state.openAsked = true;
  state.inFlight = true;
  const gen = state.gen;
  const beforeKey = edgeKeyOf(cur);
  state.lastAskKey = beforeKey;
  const ask = ++state.askSeq;
  window.__cmuxOlderTrace?.("ask", performance.now(), ask);
  Promise.resolve()
    .then(() => cur.onLoadOlder!(fill, rising, near))
    .catch(() => undefined)
    .finally(() => {
      window.__cmuxOlderTrace?.("settled", performance.now(), ask);
      if (gen !== state.gen) return;
      state.inFlight = false;
      const after = state.live;
      if (!after.canLoadOlder || !after.onLoadOlder) return;
      const node = after.virtualizer.getScrollElement();
      if (!node || node.clientHeight <= 0) return;
      const contentHeight = Math.max(after.totalSize, node.scrollHeight);
      const stillShort = contentHeight <= node.clientHeight;
      const stillNearTop = node.scrollTop <= node.clientHeight || stillShort;
      if (!stillNearTop) return;
      if (edgeKeyOf(after) !== beforeKey) {
        triggerOlderAsk(state, stillShort, false, true);
        return;
      }
      if (state.retryTimer === undefined) {
        state.retryTimer = setTimeout(() => {
          state.retryTimer = undefined;
          if (gen !== state.gen) return;
          const retryNode = state.live.virtualizer.getScrollElement();
          if (!retryNode || retryNode.clientHeight <= 0) return;
          const retryShort = Math.max(state.live.totalSize, retryNode.scrollHeight) <= retryNode.clientHeight;
          if (retryNode.scrollTop <= retryNode.clientHeight || retryShort) {
            triggerOlderAsk(state, retryShort, false, true);
          }
        }, OLDER_RETRY_MS);
      }
    });
}

export function useOlderHistoryAsk({
  virtualizer,
  rows,
  totalSize,
  sessionId,
  canLoadOlder,
  historyFrom,
  onLoadOlder,
  canLoadNewer,
  onLoadNewer,
}: OlderHistoryAskParams): OlderHistoryAskHandle {
  const stateRef = useRef<AskMutableState>({
    gen: 0,
    inFlight: false,
    retryTimer: undefined,
    deferredCancel: undefined,
    openAsked: false,
    lastAskKey: null,
    askSeq: 0,
    newerInFlight: false,
    lastScrollTop: null,
    lastScrollAt: 0,
    upwardSpeedPxPerMs: 0,
    live: { virtualizer, rows, totalSize, canLoadOlder, historyFrom, onLoadOlder, canLoadNewer, onLoadNewer },
  });

  useLayoutEffect(() => {
    stateRef.current.live = {
      virtualizer,
      rows,
      totalSize,
      canLoadOlder,
      historyFrom,
      onLoadOlder,
      canLoadNewer,
      onLoadNewer,
    };
  }, [virtualizer, rows, totalSize, canLoadOlder, historyFrom, onLoadOlder, canLoadNewer, onLoadNewer]);

  useLayoutEffect(() => {
    const state = stateRef.current;
    state.gen += 1;
    state.inFlight = false;
    state.openAsked = false;
    state.lastAskKey = null;
    state.lastScrollTop = null;
    state.lastScrollAt = 0;
    state.upwardSpeedPxPerMs = 0;
    clearAskTimers(state);
  }, [sessionId]);

  useLayoutEffect(() => {
    const state = stateRef.current;
    if (!canLoadOlder || !onLoadOlder) {
      state.gen += 1;
      state.inFlight = false;
      state.lastAskKey = null;
      clearAskTimers(state);
      return;
    }
    const node = virtualizer.getScrollElement();
    if (!node || node.clientHeight <= 0 || rows.length === 0) return;
    if (Math.abs(virtualizer.getSnapshot().totalSize - totalSize) > 0.5) return;
    const clientHeight = node.clientHeight;
    const contentHeight = Math.max(totalSize, node.scrollHeight);
    const fill = contentHeight <= clientHeight;
    if (fill) {
      if (!state.inFlight && state.retryTimer === undefined) {
        triggerOlderAsk(state, true, false, true);
      }
      return;
    }
    if (!state.openAsked) {
      const withinInitialPrefetch =
        contentHeight <= clientHeight * INITIAL_PREFETCH_VIEWPORTS ||
        node.scrollTop <= clientHeight * INITIAL_PREFETCH_VIEWPORTS;
      if (withinInitialPrefetch && !state.deferredCancel) {
        const gen = state.gen;
        state.deferredCancel = scheduleAfterPaint(() => {
          state.deferredCancel = undefined;
          if (gen !== state.gen) return;
          const liveNode = state.live.virtualizer.getScrollElement();
          if (!liveNode || liveNode.clientHeight <= 0) return;
          triggerOlderAsk(state, false, false, liveNode.scrollTop <= liveNode.clientHeight);
        });
      }
      return;
    }
    const edgeKey = `${historyFrom ?? ""}:${rows[0]?.id ?? ""}:${rows.length}`;
    if (
      node.scrollTop <= clientHeight &&
      !state.inFlight &&
      state.retryTimer === undefined &&
      edgeKey !== state.lastAskKey
    ) {
      triggerOlderAsk(state, false, false, true);
    }
  }, [virtualizer, rows, totalSize, canLoadOlder, historyFrom, onLoadOlder]);

  useEffect(
    () => () => {
      stateRef.current.gen += 1;
      clearAskTimers(stateRef.current);
    },
    [],
  );

  const checkOnScroll = (node: HTMLDivElement, rising: boolean) => {
    const clientHeight = node.clientHeight;
    if (clientHeight <= 0) return;
    const scrollTop = node.scrollTop;
    const state = stateRef.current;
    const cur = state.live;
    if (cur.canLoadOlder && cur.onLoadOlder) {
      const now = performance.now();
      const dt = state.lastScrollTop !== null ? now - state.lastScrollAt : 0;
      const dy = state.lastScrollTop !== null ? state.lastScrollTop - scrollTop : 0;
      if (dy > 0 && dt > 0 && dt < OLDER_VELOCITY_RESET_MS) {
        const instant = dy / dt;
        state.upwardSpeedPxPerMs =
          state.upwardSpeedPxPerMs > 0 ? state.upwardSpeedPxPerMs * 0.6 + instant * 0.4 : instant;
      } else if (dy <= 0 || dt >= OLDER_VELOCITY_RESET_MS) {
        state.upwardSpeedPxPerMs = 0;
      }
      state.lastScrollTop = scrollTop;
      state.lastScrollAt = now;
      const contentHeight = Math.max(cur.totalSize, node.scrollHeight);
      const threshold = Math.max(
        clientHeight * INITIAL_PREFETCH_VIEWPORTS,
        state.upwardSpeedPxPerMs * OLDER_LOOKAHEAD_MS,
      );
      const near = scrollTop <= clientHeight;
      const fill = contentHeight <= clientHeight * 1.25;
      if ((scrollTop <= threshold || fill) && !state.inFlight) {
        triggerOlderAsk(state, fill, rising, near);
      }
    }
    if (cur.canLoadNewer && cur.onLoadNewer) {
      const remainingBelow = node.scrollHeight - clientHeight - scrollTop;
      if (remainingBelow <= clientHeight * 2 && !state.newerInFlight) {
        state.newerInFlight = true;
        Promise.resolve()
          .then(() => cur.onLoadNewer!())
          .catch(() => undefined)
          .finally(() => {
            state.newerInFlight = false;
          });
      }
    }
  };

  const askOnWheelUpAtTop = () => {
    const state = stateRef.current;
    const cur = state.live;
    if (!cur.canLoadOlder || !cur.onLoadOlder || state.inFlight) return;
    const node = cur.virtualizer.getScrollElement();
    if (!node || node.clientHeight <= 0 || node.scrollTop > 0) return;
    triggerOlderAsk(state, false, true, true);
  };

  return { checkOnScroll, askOnWheelUpAtTop };
}
