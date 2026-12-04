// Annotations in the markdown viewer (Lucas, 2026-12-03: every surface behaves and looks as a reply's
// annotations do): select words, "Add to chat", comment. The annotation joins the draft of the chat
// that opened the file (the host's `cmux.markdown.annotate`), and the chat's draft comes back as the
// `annotations` page command, so this page's markers are always the chat's: sent or removed there,
// they leave here. The shared overlay (annotations/AnnotationOverlay.tsx) draws it all.
import { useEffect, useState, useSyncExternalStore } from "react";
import {
  AnnotationOverlay,
  type AnnotationLabels,
  type AnnotationOverlayStore,
  type AnnotationSurface,
  type OverlayEditing,
} from "../../annotations/AnnotationOverlay";
import {
  annotationElementOf,
  annotationOffset,
  annotationRange,
  annotationText,
  unionOf,
  visibleRects,
} from "../../annotations/annotationAnchor";
import type { Strings } from "../shared/i18n";
import {
  changeFileAnnotation,
  fileAnnotationsNow,
  sameAnnotation,
  settleFileAnnotation,
  subscribeFileAnnotations,
  type FileAnnotation,
} from "./fileAnnotationStore";
import { L } from "./strings";
import "../../annotations/viewerAnnotations.css";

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
};

/** Text inside the document that is the viewer's chrome, never counted. */
const SKIP = '[contenteditable="false"], button, .cmux-comment-marker';

function useFileAnnotations(): readonly FileAnnotation[] {
  return useSyncExternalStore(subscribeFileAnnotations, fileAnnotationsNow, fileAnnotationsNow);
}

let made = 0;
const newId = () =>
  globalThis.crypto?.randomUUID?.() ?? `file-annotation-${Date.now().toString(36)}-${(made++).toString(36)}`;

/** The annotation's words now: at its offsets when they still read the same, else the same words
 *  nearest those offsets (an edit above moved them), else nothing. */
function findRange(root: Element, annotation: FileAnnotation): Range | undefined {
  const { startOffset, endOffset } = annotation.source;
  const at = annotationRange(root, SKIP, startOffset, endOffset);
  const same = (range: Range | undefined) => range && squash(range.toString()) === squash(annotation.text);
  if (same(at)) return at;
  const text = annotationText(root, SKIP);
  const wanted = annotation.text;
  let best = -1;
  for (let index = text.indexOf(wanted); index !== -1; index = text.indexOf(wanted, index + 1))
    if (best === -1 || Math.abs(index - startOffset) < Math.abs(best - startOffset)) best = index;
  return best === -1 ? undefined : annotationRange(root, SKIP, best, best + wanted.length);
}

const squash = (text: string) => text.replace(/\s+/g, " ").trim();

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
  const annotations = useFileAnnotations();
  const [editing, setEditing] = useState<OverlayEditing>();
  const [focusTick, setFocusTick] = useState(0);
  // An annotation that left (sent or removed in the chat) closes its editor.
  useEffect(() => {
    if (editing && !annotations.some((item) => item.id === editing.id)) setEditing(undefined);
  }, [annotations, editing]);

  // One surface for the page's life: the overlay places markers again when it changes.
  const [surface] = useState(() => markdownSurface(host));

  const put = (annotation: FileAnnotation) => {
    changeFileAnnotation(annotation.id, annotation);
    host.annotate({ op: "put", annotation });
  };
  const store: AnnotationOverlayStore<FileAnnotation, Candidate> = {
    draft: { annotations, editing, focusTick },
    add: (candidate) => {
      const path = host.path();
      if (!path) return;
      const lines = host.lines();
      const annotation: FileAnnotation = {
        id: newId(),
        text: candidate.text,
        source: { messageId: `file:${path}`, startOffset: candidate.startOffset, endOffset: candidate.endOffset },
        where: {
          kind: "file",
          path,
          ...(lines?.startLine ? { startLine: lines.startLine } : {}),
          ...(lines?.endLine ? { endLine: lines.endLine } : {}),
        },
      };
      put(annotation);
      setEditing({ id: annotation.id, mode: "create" });
    },
    setComment: (id, comment) => {
      const item = annotations.find((one) => one.id === id);
      if (!item) return;
      const { annotation: _, ...rest } = item;
      const trimmed = comment.trim();
      const next = trimmed ? { ...rest, annotation: trimmed } : rest;
      if (!sameAnnotation(next, item)) put(next);
    },
    remove: (id) => {
      changeFileAnnotation(id, null);
      host.annotate({ op: "remove", id });
      if (editing?.id === id) setEditing(undefined);
    },
    open: setEditing,
    focus: () => setFocusTick((tick) => tick + 1),
    send: (annotation, comment) => {
      const { annotation: _, number: __, ...rest } = annotation;
      // The chat's echo decides now: it drops the annotation once sent, and keeps it if refused.
      settleFileAnnotation(annotation.id);
      host.annotate({ op: "send", annotation: comment ? { ...rest, annotation: comment } : rest });
    },
  };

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
  return <AnnotationOverlay enabled surface={surface} store={store} labels={labels} />;
}
