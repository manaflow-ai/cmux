// The anchored list's part in the layouts a page keeps (conversation/keptLayouts.ts): it records what
// its estimate laid out after each commit, measures the chats offered ahead (App.tsx `shapeAheadFrom`)
// one per idle slot, and reads the page's cache of finished turns from disk for the rows it holds
// (conversation/turnRenderCache.ts). The estimator (listEstimate.ts) takes the heights back at a show.
//
// The same steps as the shipped list's (VirtualTranscript.tsx, "Record what this chat laid out"), so a
// chat's return and its first show measure only the rows that changed.

import { useEffect, useLayoutEffect, useRef } from "react";
import { turnRenderCache } from "../conversation/turnRenderCache";
import { type AcpmuxRow, type ConversationLayout, type RowHeights, layoutConversation } from "../model";
import { gridScale } from "../transcriptGrid";
import { keptLayouts } from "../transcriptKeptLayouts";
import { rowKind } from "../virtualTranscriptModel";
import { type EstimateSource, type ListEstimator, heightLook } from "./listEstimate";

export function useListKeptLayouts(
  estimator: ListEstimator,
  view: EstimateSource & { rows: readonly AcpmuxRow[]; width: number; estimate: ConversationLayout },
) {
  const { rows, width, estimate, sessionId, look, attachments, registry, view: transcriptView } = view;
  // `estimate` is the dependency: each one is recorded once, after the commit that drew it.
  useLayoutEffect(() => {
    void estimate;
    estimator.record();
  }, [estimator, estimate]);
  // Finished turns' parsed text and heights come from disk at a chat's open and at each older page.
  useEffect(() => {
    if (width <= 0 || rows.length === 0) return;
    void turnRenderCache.hydrateRows(rows, width, gridScale(), heightLook({ look, attachments, view: transcriptView }));
  }, [sessionId, rows, width, look, attachments, transcriptView]);
  // Chats offered ahead are measured with the look drawn now, so a first show measures none of the
  // rows that did not change since.
  const drawnWith = useRef({ sessionId, look, attachments, registry, width, transcriptView });
  useLayoutEffect(() => {
    drawnWith.current = { sessionId, look, attachments, registry, width, transcriptView };
  }, [sessionId, look, attachments, registry, width, transcriptView]);
  useEffect(() => {
    let idle: number | undefined;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const measure = () => {
      idle = timer = undefined;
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
      if (idle !== undefined || timer !== undefined) return;
      if (typeof requestIdleCallback === "function") idle = requestIdleCallback(measure, { timeout: 2000 });
      // timeout: no idle callback in this host; the next task measures.
      else timer = setTimeout(measure, 0);
    };
    const stop = keptLayouts.onAhead(schedule);
    schedule();
    return () => {
      stop();
      if (idle !== undefined && typeof cancelIdleCallback === "function") cancelIdleCallback(idle);
      if (timer !== undefined) clearTimeout(timer);
    };
  }, []);
}
