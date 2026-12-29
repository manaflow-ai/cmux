import type { AnnotationSurface } from "../../annotations/AnnotationOverlay";
import { annotationElementOf, annotationOffset, unionOf, visibleRects } from "../../annotations/annotationAnchor";
import type { SendTargets } from "../../annotations/sendTargets";
import { isPageHidden } from "../../ui/visibleInterval";
import type { FileAnnotation } from "./fileAnnotationStore";
import { SKIP, findRange } from "./markdownAnchor";

export type MarkdownAnnotationCandidate = {
  rect: DOMRect;
  text: string;
  startOffset: number;
  endOffset: number;
  lines?: [number, number];
};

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

export function markdownSurface(
  host: MarkdownAnnotationHost,
): AnnotationSurface<FileAnnotation, MarkdownAnnotationCandidate> {
  return {
    candidate: (doc) => {
      if (isPageHidden(doc)) return undefined;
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
      if (isPageHidden(doc)) return { top: 0, bottom: doc.defaultView?.innerHeight ?? 0 };
      const box = host.scroller()?.getBoundingClientRect();
      return { top: box?.top ?? 0, bottom: box?.bottom ?? doc.defaultView?.innerHeight ?? 0 };
    },
    bounds: (doc) => {
      if (isPageHidden(doc)) return { left: 0, right: doc.defaultView?.innerWidth ?? 0 };
      const box = host.scroller()?.getBoundingClientRect();
      return { left: box?.left ?? 0, right: box?.right ?? doc.defaultView?.innerWidth ?? 0 };
    },
    watched: () => ({ root: host.root() }),
    keeps: (target) => Boolean(host.root()?.contains(target)),
    scroller: () => host.scroller(),
  };
}
