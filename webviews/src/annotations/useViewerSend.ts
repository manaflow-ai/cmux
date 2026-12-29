// A viewer's send (the markdown and diff pages, Lucas, 2026-12-06: "for markdown we don't show them in
// the chat, we only send them"; "diff viewer should follow the same heuristic"): the page keeps its
// annotations until they are sent, and the send dock (ViewerSendDock.tsx) or one annotation's Send hands
// them to a pane as one message. The dock first shows when the first annotation's editor closes, under
// that annotation, so the person sees the Send it waits for; then it stays while any annotation is left.
import { useCallback, useEffect, useRef, useState } from "react";
import type {
  AnnotationOverlayStore,
  AnnotationSurface,
  OverlayAnnotation,
  OverlayCandidate,
} from "./AnnotationOverlay";
import { isPageHidden } from "../ui/visibleInterval";
import { unionOf, visibleRects } from "./annotationAnchor";

/** The dock's distance from the first annotation's words. */
const DOCK_GAP = 12;

export function useViewerSend<A extends OverlayAnnotation, C extends OverlayCandidate>({
  store,
  surface,
  scroller,
  sendAll,
}: {
  store: AnnotationOverlayStore<A, C>;
  surface: AnnotationSurface<A, C>;
  /** The page's scroll box: the dock spawns inside it. */
  scroller(): HTMLElement | null;
  /** Sends `items` to target `id` (undefined: the host's default) as one message and drops them from
   *  the page; true when it went. */
  sendAll(id: string | undefined, items: A[]): Promise<boolean>;
}) {
  const annotations = store.draft.annotations;
  // One annotation's Send (the editor's button and ⌘Return) goes where the dock's Send goes.
  const target = useRef<string | undefined>(undefined);
  const onTarget = useCallback((id: string | undefined) => void (target.current = id), []);
  const [failedTick, setFailedTick] = useState(0);
  const editing = store.draft.editing !== undefined;
  const [docked, setDocked] = useState(false);
  useEffect(() => {
    if (!annotations.length) setDocked(false);
    else if (!editing) setDocked(true);
  }, [annotations.length, editing]);

  const spawn = (size: { width: number; height: number }) => {
    const scrollerEl = scroller();
    const doc = scrollerEl?.ownerDocument ?? (typeof document === "undefined" ? undefined : document);
    if (!doc || isPageHidden(doc)) return null;
    const first = annotations[0];
    const range = first && surface.range(doc, first);
    const rects = range ? visibleRects(range) : [];
    if (!rects.length) return null;
    const words = unionOf(rects);
    const box = scrollerEl?.getBoundingClientRect();
    const viewportHeight = doc.defaultView?.innerHeight ?? window.innerHeight;
    const roomBelow = words.bottom + DOCK_GAP + size.height <= (box?.bottom ?? viewportHeight) - DOCK_GAP;
    return { left: words.left, top: roomBelow ? words.bottom + DOCK_GAP : words.top - DOCK_GAP - size.height };
  };

  const overlayStore: AnnotationOverlayStore<A, C> = {
    ...store,
    send: (annotation, comment) => {
      const { annotation: _, number: __, ...rest } = annotation;
      const item = (comment ? { ...rest, annotation: comment } : rest) as A;
      void sendAll(target.current, [item]).then((ok) => {
        if (!ok) setFailedTick((tick) => tick + 1);
      });
    },
  };

  return {
    overlayStore,
    dock: {
      count: docked ? annotations.length : 0,
      spawn,
      onTarget,
      failedTick,
      send: (id: string | undefined) => sendAll(id, [...annotations]),
    },
  };
}
