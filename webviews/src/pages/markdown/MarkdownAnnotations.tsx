// Annotations in the markdown viewer (Lucas, 2026-12-03: every surface behaves and looks as a reply's
// annotations do): select words, "Add to chat", comment. The annotation joins the draft of the chat
// that opened the file (the host's `cmux.markdown.annotate`), and the chat's draft comes back as the
// `annotations` page command, so this page's markers are always the chat's: sent or removed there,
// they leave here. The shared overlay (annotations/AnnotationOverlay.tsx) draws it all.
import { useState } from "react";
import { AnnotationOverlay, type AnnotationLabels, type AnnotationSurface } from "../../annotations/AnnotationOverlay";
import {
  annotationElementOf,
  annotationOffset,
  annotationRange,
  annotationText,
  unionOf,
  visibleRects,
} from "../../annotations/annotationAnchor";
import type { Strings } from "../shared/i18n";
import { newViewerAnnotationId, useViewerOverlayStore } from "../../annotations/viewerAnnotationStore";
import { type FileAnnotation, fileAnnotations } from "./fileAnnotationStore";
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

/** The annotation's words now: at its offsets when they still read the same, else the same words
 *  nearest those offsets (an edit above moved them), else nothing. Whitespace does not count: a
 *  selection over two paragraphs reads "git.\n\ncmux", while the document's text nodes join them
 *  as "git.cmux" (Lucas, 2026-12-06: "Add to chat" on such a selection opened nothing). */
export function findRange(root: Element, annotation: Pick<FileAnnotation, "text" | "source">): Range | undefined {
  const { startOffset, endOffset } = annotation.source;
  const wanted = bare(annotation.text);
  if (!wanted) return undefined;
  const at = annotationRange(root, SKIP, startOffset, endOffset);
  if (at && bare(at.toString()) === wanted) return at;
  // The document's text without whitespace, and where each of its characters is in the full text.
  const text = annotationText(root, SKIP);
  const places: number[] = [];
  let flat = "";
  for (let index = 0; index < text.length; index++) {
    if (/\s/.test(text[index]!)) continue;
    places.push(index);
    flat += text[index];
  }
  let best: [number, number] | undefined;
  for (let index = flat.indexOf(wanted); index !== -1; index = flat.indexOf(wanted, index + 1)) {
    const start = places[index]!;
    if (!best || Math.abs(start - startOffset) < Math.abs(best[0] - startOffset))
      best = [start, places[index + wanted.length - 1]! + 1];
  }
  return best ? annotationRange(root, SKIP, best[0], best[1]) : undefined;
}

const bare = (text: string) => text.replace(/\s+/g, "");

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
  return <AnnotationOverlay enabled surface={surface} store={store} labels={labels} />;
}
