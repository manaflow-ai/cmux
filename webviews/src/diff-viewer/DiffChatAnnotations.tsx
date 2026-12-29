// Annotations in the diff viewer (Lucas, 2026-12-03: every surface behaves and looks as a reply's
// annotations do): select code, "Add to chat", comment. The page keeps them until they are sent, as the
// markdown viewer does (Lucas, 2026-12-06: "diff viewer should follow the same heuristic"): the send
// dock, which spawns under the first one, or one annotation's Send hands them to a pane as one message.
// The shared overlay (annotations/AnnotationOverlay.tsx) draws it all; this file only finds code in the
// diff's rows, which Pierre draws in open shadow roots.
import { useCallback, useEffect, useMemo, useState } from "react";
import { AnnotationOverlay, type AnnotationLabels, type AnnotationSurface } from "../annotations/AnnotationOverlay";
import { annotationOffset, annotationTextNodes, unionOf, visibleRects } from "../annotations/annotationAnchor";
import {
  newViewerAnnotationId,
  useViewerOverlayStore,
  type ViewerAnnotationChange,
} from "../annotations/viewerAnnotationStore";
import { fileName, type DiffItem } from "../diff-stream";
import type { PageClient } from "../pages/shared/pageClient";
import type { DiffViewerLabelKey, DiffViewerLabelResolver } from "../labels";
import { diffViewerLanguage } from "../labels";
import { intl } from "../ui/intl";
import {
  diffAnnotations,
  diffSendTargets,
  sendDiffAnnotations,
  showDiffAnnotations,
  type DiffAnnotation,
  type DiffSide,
} from "./diffAnnotationStore";
import { ViewerSendDock } from "../annotations/ViewerSendDock";
import { useViewerSend } from "../annotations/useViewerSend";
import "../annotations/viewerAnnotations.css";
import { followSolidAnnotationFills } from "./solidAnnotationFills";

type Candidate = {
  rect: DOMRect;
  text: string;
  path: string;
  side: DiffSide;
  startLine: number;
  endLine: number;
  startOffset: number;
  endOffset: number;
};

/** A drawn file: Pierre's host element and the diff item it shows. */
export type RenderedDiffFile = { element: HTMLElement; item: DiffItem };

/** The side a code line belongs to, as Pierre decides it for its own line annotations. */
function lineSide(line: Element): DiffSide {
  const type = line.getAttribute("data-line-type");
  if (type === "change-deletion") return "deletions";
  if (type === "change-addition") return "additions";
  return line.closest("[data-deletions]") ? "deletions" : "additions";
}

const lineOf = (node: Node | null): HTMLElement | null => {
  const element = node ? (node.nodeType === 1 ? (node as Element) : node.parentElement) : null;
  return element?.closest<HTMLElement>("[data-line][data-line-type]") ?? null;
};

/** The line's number on its side (a context line drawn once in the unified view carries the old
 *  side's number as its other number). */
function lineNumber(line: Element, side: DiffSide): number | undefined {
  const own = Number(line.getAttribute("data-line"));
  if (lineSide(line) === side) return Number.isInteger(own) && own > 0 ? own : undefined;
  const other = Number(line.getAttribute("data-alt-line"));
  return Number.isInteger(other) && other > 0 ? other : undefined;
}

/** The selection as a range, also when it lies in a shadow root (`getComposedRanges`, else the
 *  root's own `getSelection`). */
function selectedRange(doc: Document, roots: ShadowRoot[]): Range | undefined {
  const selection = doc.getSelection();
  if (!selection) return undefined;
  const composed = (selection as Selection & { getComposedRanges?: (...args: unknown[]) => StaticRange[] })
    .getComposedRanges;
  if (typeof composed === "function") {
    let ranges: StaticRange[] | undefined;
    try {
      ranges = composed.call(selection, { shadowRoots: roots });
    } catch {
      try {
        ranges = composed.call(selection, ...roots);
      } catch {
        ranges = undefined;
      }
    }
    const first = ranges?.[0];
    if (first && !first.collapsed) {
      const range = doc.createRange();
      range.setStart(first.startContainer, first.startOffset);
      range.setEnd(first.endContainer, first.endOffset);
      return range;
    }
  }
  for (const root of roots) {
    const own = (root as ShadowRoot & { getSelection?: () => Selection | null }).getSelection?.();
    if (own && !own.isCollapsed && own.rangeCount) return own.getRangeAt(0);
  }
  return undefined;
}

/** What the page lends the annotations: the drawn files, the scroll box and the host. */
export type DiffAnnotationHost = {
  root(): string | null;
  files(): RenderedDiffFile[];
  scroller(): HTMLElement | null;
  annotate(change: ViewerAnnotationChange<DiffAnnotation>): void;
};

/** The open shadow root Pierre draws a file's rows in: the item's own, or its `diffs-container`'s. */
function shadowOf(element: HTMLElement): ShadowRoot | null {
  return element.shadowRoot ?? element.querySelector("diffs-container")?.shadowRoot ?? null;
}

const WS_RUN_RE = /\s+/g;

function shadowRoots(host: DiffAnnotationHost): ShadowRoot[] {
  const files = host.files();
  const roots: ShadowRoot[] = [];
  for (let i = 0; i < files.length; i += 1) {
    const shadow = shadowOf(files[i]!.element);
    if (shadow) roots.push(shadow);
  }
  return roots;
}

/** The file whose rows hold `node`. */
function fileOf(host: DiffAnnotationHost, node: Node): RenderedDiffFile | undefined {
  const shadow = node.getRootNode();
  const files = host.files();
  for (let i = 0; i < files.length; i += 1) {
    const file = files[i]!;
    if (shadowOf(file.element) === shadow) return file;
  }
  return undefined;
}

/** The drawn line of `path` with number `line` on `side`. */
function findLine(host: DiffAnnotationHost, path: string, side: DiffSide, line: number): HTMLElement | undefined {
  const files = host.files();
  let file: RenderedDiffFile | undefined;
  for (let i = 0; i < files.length; i += 1) {
    if (fileName(files[i]!.item.fileDiff) === path) {
      file = files[i]!;
      break;
    }
  }
  const rows = (file ? shadowOf(file.element) : null)?.querySelectorAll<HTMLElement>(
    `[data-line-type][data-line="${line}"], [data-line-type][data-alt-line="${line}"]`,
  );
  if (!rows) return undefined;
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (lineNumber(row, side) === line && !row.hasAttribute("data-column-number")) return row;
  }
  return undefined;
}

function diffSurface(host: DiffAnnotationHost): AnnotationSurface<DiffAnnotation, Candidate> {
  return {
    candidate: (doc) => {
      const range = selectedRange(doc, shadowRoots(host));
      if (!range) return undefined;
      const start = lineOf(range.startContainer);
      const end = lineOf(range.endContainer);
      // One file, one column of code (a split view's sides are two columns).
      if (!start || !end || start.closest("[data-code]") !== end.closest("[data-code]")) return undefined;
      const file = fileOf(host, start);
      if (!file) return undefined;
      const side = lineSide(start);
      const startLine = lineNumber(start, side);
      const endLine = lineNumber(end, side) ?? startLine;
      const text = range.toString().trim();
      if (!startLine || !endLine || !text) return undefined;
      const rects = visibleRects(range);
      if (!rects.length) return undefined;
      return {
        rect: unionOf(rects),
        text,
        path: fileName(file.item.fileDiff),
        side,
        startLine,
        endLine: Math.max(startLine, endLine),
        startOffset: annotationOffset(start, "", range.startContainer, range.startOffset),
        endOffset: annotationOffset(end, "", range.endContainer, range.endOffset),
      };
    },
    range: (doc, annotation) => {
      const { where, source } = annotation;
      const relative = where.path.startsWith(where.root + "/") ? where.path.slice(where.root.length + 1) : where.path;
      const start = findLine(host, relative, where.side, where.startLine);
      const end = findLine(host, relative, where.side, where.endLine) ?? start;
      if (!start || !end) return undefined;
      const range = doc.createRange();
      // At its offsets when they still read the same words, else the whole lines.
      const at = (line: HTMLElement, offset: number, edge: "start" | "end") => {
        let left = offset;
        for (const node of annotationTextNodes(line, "")) {
          if (left <= node.length) return edge === "start" ? range.setStart(node, left) : range.setEnd(node, left);
          left -= node.length;
        }
        return edge === "start" ? range.setStart(line, 0) : range.setEnd(line, line.childNodes.length);
      };
      at(start, source.startOffset, "start");
      at(end, source.endOffset, "end");
      if (range.toString().replace(WS_RUN_RE, " ").trim() === annotation.text.replace(WS_RUN_RE, " ").trim())
        return range;
      range.setStart(start, 0);
      range.setEnd(end, end.childNodes.length);
      return range;
    },
    clip: (doc) => {
      const box = host.scroller()?.getBoundingClientRect();
      return { top: box?.top ?? 0, bottom: box?.bottom ?? doc.defaultView?.innerHeight ?? 0 };
    },
    bounds: (doc) => {
      const box = host.scroller()?.getBoundingClientRect();
      return { left: box?.left ?? 0, right: box?.right ?? doc.defaultView?.innerWidth ?? 0 };
    },
    watched: () => ({ root: host.scroller() }),
    keeps: (target) => Boolean(host.scroller()?.contains(target)),
    scroller: () => host.scroller(),
  };
}

export function DiffChatAnnotations({
  page,
  root,
  host,
  label,
}: {
  page: PageClient | null;
  /** The tab's repository root while a chat owns the tab, else null (no annotations). */
  root: string | null;
  host: DiffAnnotationHost;
  label: DiffViewerLabelResolver;
}) {
  useEffect(() => showDiffAnnotations(root), [root]);
  // The selection and the wash as one even fill over Pierre's changed-word tint.
  useEffect(() => followSolidAnnotationFills(document), []);
  // One surface for the page's life: the overlay places markers again when it changes.
  const [surface] = useState(() => diffSurface(host));
  const store = useViewerOverlayStore<DiffAnnotation, Candidate, string>(
    diffAnnotations,
    host.annotate,
    (candidate) => {
      const repository = host.root();
      if (!repository) return undefined;
      const path = `${repository}/${candidate.path}`;
      return {
        id: newViewerAnnotationId(),
        text: candidate.text,
        source: { messageId: `diff:${path}`, startOffset: candidate.startOffset, endOffset: candidate.endOffset },
        where: {
          kind: "diff",
          root: repository,
          path,
          side: candidate.side,
          startLine: candidate.startLine,
          endLine: candidate.endLine,
        },
      };
    },
  );
  const labels = useMemo<AnnotationLabels>(
    () => ({
      addToChat: label("annotationAddToChat"),
      marker: (number) => label("annotationMarker").replace("%@", String(number)),
      note: label("annotationNote"),
      placeholder: label("annotationPlaceholder"),
      send: label("annotationSend"),
      comment: label("annotationComment"),
      add: label("annotationAdd"),
      delete: label("annotationDelete"),
      cancel: label("annotationCancel"),
      save: label("annotationSave"),
    }),
    [label],
  );
  const { overlayStore, dock } = useViewerSend({
    store,
    surface,
    scroller: host.scroller,
    sendAll: (target, items) => sendDiffAnnotations(page, target, items),
  });
  const language = diffViewerLanguage();
  const rules = useMemo(() => intl.PluralRules(language), [language]);
  const dockLabels = useMemo(
    () => ({
      send: label("annotationSend"),
      sendTo: label("annotationSendTo"),
      count: (count: number) =>
        label(`annotationCount#${rules.select(count)}` as DiffViewerLabelKey).replace("%lld", String(count)),
      move: label("annotationMove"),
      failed: label("annotationSendFailed"),
    }),
    [label, rules],
  );
  const loadTargets = useCallback(() => diffSendTargets(page), [page]);
  return (
    <>
      <AnnotationOverlay enabled={root != null} surface={surface} store={overlayStore} labels={labels} />
      <ViewerSendDock {...dock} labels={dockLabels} loadTargets={loadTargets} />
    </>
  );
}
