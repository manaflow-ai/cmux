// The anchored list's part in the layouts a page keeps (conversation/keptLayouts.ts): it records what
// its estimate laid out after each commit, measures the chats offered ahead (App.tsx `shapeAheadFrom`)
// one per idle slot, and reads the page's cache of finished turns from disk for the rows it holds
// (conversation/turnRenderCache.ts). The estimator (listEstimate.ts) takes the heights back at a show.
//
// The same steps as the shipped list's (VirtualTranscript.tsx, "Record what this chat laid out"), so a
// chat's return and its first show measure only the rows that changed.

import { useEffect, useLayoutEffect, useRef } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { turnRenderCache } from "../conversation/turnRenderCache";
import { type AcpmuxRow, type ConversationLayout, type RowHeights, layoutConversation } from "../model";
import { gridScale } from "../transcriptGrid";
import { keptLayouts } from "../transcriptKeptLayouts";
import { rowKind } from "../virtualTranscriptModel";
import { type EstimateSource, type ListEstimator, heightLook } from "./listEstimate";

/// Delay after width stops changing before persisting row heights or hydrating L1 from IndexedDB.
/// Keeps live resize drags and short mid-drag pauses free of O(N) IDB read/write storms while
/// preserving immediate cold-open, session-switch, and streaming-row cache calls.
const WIDTH_SETTLE_CACHE_MS = 350;

function scheduleVisiblePerfTimeout(delayMs: number, onFire: () => void): () => void {
  const start = performance.now();
  // timeout: width-settle cache debounce deadline (hibernates while hidden)
  const dueAt = start + delayMs;
  let done = false;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let unsubscribe = () => {};
  const finish = () => {
    if (done) return;
    done = true;
    timer = undefined;
    unsubscribe();
    onFire();
  };
  const arm = (now = performance.now()) => {
    if (done || timer !== undefined || isPageHidden()) return;
    const remaining = Math.max(0, Math.ceil(dueAt - now));
    if (remaining === 0) {
      finish();
      return;
    }
    // timeout: debounce list height persistence/hydration until resize settles (hibernates while hidden)
    timer = setTimeout(() => {
      timer = undefined;
      if (done || isPageHidden()) return;
      finish();
    }, remaining);
  };
  arm(start);
  if (!done) {
    unsubscribe = onPageVisibilityChange((hidden) => {
      if (hidden) {
        if (timer !== undefined) {
          clearTimeout(timer);
          timer = undefined;
        }
        return;
      }
      arm();
    });
  }
  return () => {
    done = true;
    unsubscribe();
    if (timer !== undefined) {
      clearTimeout(timer);
      timer = undefined;
    }
  };
}

export function useListKeptLayouts(
  estimator: ListEstimator,
  view: EstimateSource & { rows: readonly AcpmuxRow[]; width: number; estimate: ConversationLayout },
) {
  const { rows, width, estimate, sessionId, look, attachments, registry, view: transcriptView } = view;
  const lastRecordRef = useRef<{ sessionId: string | undefined; width: number } | undefined>(undefined);
  const putCoolingUntilRef = useRef(0);
  const putCancelRef = useRef<(() => void) | undefined>(undefined);
  // `estimate` is the dependency: each one is recorded once, after the commit that drew it.
  // In-memory `keptLayouts.record` is O(1) and runs synchronously; `putRowHeights` is debounced while
  // width is actively changing so live resize drags never scan or enqueue thousands of IDB writes per pixel.
  useLayoutEffect(() => {
    void estimate;
    const prev = lastRecordRef.current;
    const sameSession = prev !== undefined && prev.sessionId === sessionId;
    const widthMoved = sameSession && prev.width > 0 && width > 0 && prev.width !== width;
    lastRecordRef.current = { sessionId, width };
    if (!sameSession) putCoolingUntilRef.current = 0;
    const now = performance.now();
    if (widthMoved) putCoolingUntilRef.current = now + WIDTH_SETTLE_CACHE_MS;
    putCancelRef.current?.();
    putCancelRef.current = undefined;
    const cooling = widthMoved || now < putCoolingUntilRef.current;
    if (cooling || estimator.isPartial()) {
      estimator.record({ persist: false });
      const remaining = Math.max(0, Math.ceil(putCoolingUntilRef.current - now));
      const delay = estimator.isPartial() ? Math.max(WIDTH_SETTLE_CACHE_MS, remaining) : remaining;
      putCancelRef.current = scheduleVisiblePerfTimeout(delay, () => {
        putCancelRef.current = undefined;
        putCoolingUntilRef.current = 0;
        estimator.persistHeights();
      });
      return;
    }
    estimator.record();
  }, [estimator, estimate, sessionId, width]);
  useEffect(
    () => () => {
      putCancelRef.current?.();
      putCancelRef.current = undefined;
    },
    [],
  );
  // Finished turns' parsed text and heights come from disk at a chat's open and at each older page.
  // When only `width` changes for the active session (e.g. pane divider drag), debounce hydration until
  // width settles so each drag pixel does not launch an O(N) IndexedDB read transaction.
  const lastHydrateRef = useRef<{ sessionId: string | undefined; width: number } | undefined>(undefined);
  const hydrateCoolingUntilRef = useRef(0);
  useEffect(() => {
    if (width <= 0 || rows.length === 0) return;
    const prev = lastHydrateRef.current;
    const sameSession = prev !== undefined && prev.sessionId === sessionId;
    const widthMoved = sameSession && prev.width > 0 && prev.width !== width;
    lastHydrateRef.current = { sessionId, width };
    if (!sameSession) hydrateCoolingUntilRef.current = 0;
    const now = performance.now();
    if (widthMoved) hydrateCoolingUntilRef.current = now + WIDTH_SETTLE_CACHE_MS;
    const lookKey = heightLook({ look, attachments, view: transcriptView });
    if (!widthMoved && now >= hydrateCoolingUntilRef.current) {
      void turnRenderCache.hydrateRows(rows, width, gridScale(), lookKey);
      return;
    }
    const delay = Math.max(0, Math.ceil(hydrateCoolingUntilRef.current - now));
    return scheduleVisiblePerfTimeout(delay, () => {
      hydrateCoolingUntilRef.current = 0;
      void turnRenderCache.hydrateRows(rows, width, gridScale(), lookKey);
    });
  }, [sessionId, rows, width, look, attachments, transcriptView]);
  // Chats offered ahead are measured with the look drawn now, so a first show measures none of the
  // rows that did not change since.
  const drawnWith = useRef({ sessionId, look, attachments, registry, width });
  useLayoutEffect(() => {
    drawnWith.current = { sessionId, look, attachments, registry, width };
  }, [sessionId, look, attachments, registry, width]);
  useEffect(() => {
    let idle: number | undefined;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const clearPending = () => {
      if (idle !== undefined && typeof cancelIdleCallback === "function") cancelIdleCallback(idle);
      if (timer !== undefined) clearTimeout(timer);
      idle = undefined;
      timer = undefined;
    };
    const measure = () => {
      idle = timer = undefined;
      if (isPageHidden()) return;
      const now = drawnWith.current;
      if (now.width <= 0) return;
      const next = keptLayouts.takeAhead(now.sessionId);
      if (!next) return;
      const heights: RowHeights = new WeakMap();
      layoutConversation(
        next.rows,
        now.width,
        new Map(),
        (row, measureWidth) => now.registry[rowKind(row)]?.measure?.(row, measureWidth),
        heights,
        undefined,
        next.sessionId,
      );
      keptLayouts.recordAhead(next.sessionId, {
        rows: next.rows,
        heights,
        look: now.look,
        view: now.attachments,
        registry: now.registry,
      });
      schedule();
    };
    const schedule = () => {
      if (idle !== undefined || timer !== undefined || isPageHidden()) return;
      if (typeof requestIdleCallback === "function") idle = requestIdleCallback(measure, { timeout: 2000 });
      // timeout: no idle callback in this host; the next task measures.
      else timer = setTimeout(measure, 0);
    };
    const stop = keptLayouts.onAhead(schedule);
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) clearPending();
      else schedule();
    });
    schedule();
    return () => {
      stop();
      stopVisibility();
      clearPending();
    };
  }, []);
}
