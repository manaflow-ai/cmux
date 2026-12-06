// Annotations in the markdown viewer (Lucas, 2026-12-03: every surface behaves and looks as a reply's
// annotations do): select words, "Add to chat", comment. The annotation joins the draft of the chat
// that opened the file (the host's `cmux.markdown.annotate`), and the chat's draft comes back as the
// `annotations` page command, so this page's markers are always the chat's: sent or removed there,
// they leave here. The shared overlay (annotations/AnnotationOverlay.tsx) draws it all.
import { useCallback, useEffect, useRef, useState } from "react";
import { AnnotationOverlay, type AnnotationLabels, type AnnotationSurface } from "../../annotations/AnnotationOverlay";
import { annotationElementOf, annotationOffset, unionOf, visibleRects } from "../../annotations/annotationAnchor";
import type { Strings } from "../shared/i18n";
import { newViewerAnnotationId, useViewerOverlayStore } from "../../annotations/viewerAnnotationStore";
import { ViewerSendDock } from "../../annotations/ViewerSendDock";
import type { SendTargets } from "../../annotations/sendTargets";
import { changeFileAnnotation, type FileAnnotation, fileAnnotations } from "./fileAnnotationStore";
import { L } from "./strings";
import { SKIP, findRange } from "./markdownAnchor";
import "../../annotations/viewerAnnotations.css";

/** The dock's distance from the first annotation's words. */
const DOCK_GAP = 12;

type Candidate = { rect: DOMRect; text: string; startOffset: number; endOffset: number; lines?: [number, number] };

/** What the page lends the annotations: the editor's document and the host. */
export type MarkdownAnnotationHost = {
  /** The rich editor's document element, null in source mode or before it loads. */
  root(): HTMLElement | null;
  /** The page's scroll box. */
  scroller(): HTMLElement | null;
  /** The open file's path. */
  path(): string | undefined;
  /** The selection's source lines (the source map's), when the editor can tell. */
  lines(): { startLine?: number; endLine?: number } | null;
  /** Sends a change to the chat; false when no chat can take it. */
  annotate(
    change:
      | { op: "put"; annotation: FileAnnotation }
      | { op: "remove"; id: string }
      | { op: "send"; annotation: FileAnnotation },
  ): void;
  /** The send dock's targets; null with no host. */
  sendTargets(): Promise<SendTargets | null>;
  /** Sends `annotations` to target `id` (undefined: the routing's) as one message; true when it went. */
  sendAll(id: string | undefined, annotations: readonly FileAnnotation[]): Promise<boolean>;
};

function markdownSurface(host: MarkdownAnnotationHost): AnnotationSurface<FileAnnotation, Candidate> {
  return {
    candidate: (doc) => {
      const root = host.root();
      const path = host.path();
      const selection = doc.getSelection();
      if (!root || !path || !selection || selection.isCollapsed || selection.rangeCount === 0) return undefined;
      for (const node of [selection.anchorNode, selection.focusNode]) {
        const element = annotationElementOf(node);
        if (!element || !root.contains(element) || element.closest(SKIP)) return undefined;
      }
      const range = selection.getRangeAt(0);
      const text = selection.toString().trim();
      if (!text) return undefined;
      const startOffset = annotationOffset(root, SKIP, range.startContainer, range.startOffset);
      const endOffset = annotationOffset(root, SKIP, range.endContainer, range.endOffset);
      if (endOffset <= startOffset) return undefined;
      const rects = visibleRects(range);
      if (!rects.length) return undefined;
      return { rect: unionOf(rects), text, startOffset, endOffset };
    },
    range: (_doc, annotation) => {
      const root = host.root();
      return root ? findRange(root, annotation) : undefined;
    },
    clip: (doc) => {
      const box = host.scroller()?.getBoundingClientRect();
      return { top: box?.top ?? 0, bottom: box?.bottom ?? doc.defaultView?.innerHeight ?? 0 };
    },
    bounds: (doc) => {
      const box = host.scroller()?.getBoundingClientRect();
      return { left: box?.left ?? 0, right: box?.right ?? doc.defaultView?.innerWidth ?? 0 };
    },
    watched: () => ({ root: host.root() }),
    keeps: (target) => Boolean(host.root()?.contains(target)),
  };
}

export function MarkdownAnnotations({ host, strings }: { host: MarkdownAnnotationHost; strings: Strings }) {
  // One surface for the page's life: the overlay places markers again when it changes.
  const [surface] = useState(() => markdownSurface(host));
  const store = useViewerOverlayStore<FileAnnotation, Candidate, string>(
    fileAnnotations,
    host.annotate,
    (candidate) => {
      const path = host.path();
      if (!path) return undefined;
      const lines = host.lines();
      return {
        id: newViewerAnnotationId(),
        text: candidate.text,
        source: { messageId: `file:${path}`, startOffset: candidate.startOffset, endOffset: candidate.endOffset },
        where: {
          kind: "file",
          path,
          ...(lines?.startLine ? { startLine: lines.startLine } : {}),
          ...(lines?.endLine ? { endLine: lines.endLine } : {}),
        },
      };
    },
  );

  const labels: AnnotationLabels = {
    addToChat: strings.t(L.annotationAddToChat),
    marker: (number) => strings.format(L.annotationMarker, String(number)),
    note: strings.t(L.annotationNote),
    placeholder: strings.t(L.annotationPlaceholder),
    send: strings.t(L.annotationSend),
    comment: strings.t(L.annotationComment),
    add: strings.t(L.annotationAdd),
    delete: strings.t(L.annotationDelete),
    cancel: strings.t(L.annotationCancel),
    save: strings.t(L.annotationSave),
  };
  const annotations = store.draft.annotations;
  // One annotation's Send (the editor's button and ⌘Return) goes where the dock's Send goes.
  const target = useRef<string | undefined>(undefined);
  const onTarget = useCallback((id: string | undefined) => void (target.current = id), []);
  const [failedTick, setFailedTick] = useState(0);
  // The dock first shows when the first annotation's editor closes, under that annotation, so the
  // person sees the Send it waits for (Lucas, 2026-12-06: "spawn this a bit closer to where the user's
  // first annotation is"); then it stays while any annotation is left.
  const editing = store.draft.editing !== undefined;
  const [docked, setDocked] = useState(false);
  useEffect(() => {
    if (!annotations.length) setDocked(false);
    else if (!editing) setDocked(true);
  }, [annotations.length, editing]);
  const spawn = (size: { width: number; height: number }) => {
    const first = annotations[0];
    const range = first && surface.range(document, first);
    const rects = range ? visibleRects(range) : [];
    if (!rects.length) return null;
    const words = unionOf(rects);
    const box = host.scroller()?.getBoundingClientRect();
    const roomBelow = words.bottom + DOCK_GAP + size.height <= (box?.bottom ?? window.innerHeight) - DOCK_GAP;
    return { left: words.left, top: roomBelow ? words.bottom + DOCK_GAP : words.top - DOCK_GAP - size.height };
  };
  const overlayStore: typeof store = {
    ...store,
    send: (annotation, comment) => {
      const { annotation: _, number: __, ...rest } = annotation;
      const item = (comment ? { ...rest, annotation: comment } : rest) as FileAnnotation;
      void host.sendAll(target.current, [item]).then((ok) => {
        if (ok) changeFileAnnotation(annotation.id, null);
        else setFailedTick((tick) => tick + 1);
      });
    },
  };
  return (
    <>
      <AnnotationOverlay enabled surface={surface} store={overlayStore} labels={labels} />
      <ViewerSendDock
        count={docked ? annotations.length : 0}
        spawn={spawn}
        labels={{
          send: strings.t(L.annotationSend),
          sendTo: strings.t(L.annotationSendTo),
          count: (count) => strings.format(L.annotationCount, String(count)),
          move: strings.t(L.annotationMove),
          failed: strings.t(L.annotationSendFailed),
        }}
        loadTargets={host.sendTargets}
        onTarget={onTarget}
        failedTick={failedTick}
        send={async (id) => {
          const sent = [...annotations];
          if (!(await host.sendAll(id, sent))) return false;
          // Gone from this page at once; the chats' echo agrees.
          for (const item of sent) changeFileAnnotation(item.id, null);
          return true;
        }}
      />
    </>
  );
}
