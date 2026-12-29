import type { DiffLineAnnotation } from "@pierre/diffs";
import { fileName, type DiffItem } from "../diff-stream";
import { anchorComment } from "./anchor";
import type { AnchorResult, CommentAnnotationMetadata, CommentDraft, DiffCommentRecord } from "./types";

export type CommentAnnotation = DiffLineAnnotation<CommentAnnotationMetadata>;

const EMPTY_ANNOTATIONS: CommentAnnotation[] = [];

function annotationsForItemWithBucket(
  item: DiffItem,
  bucket: readonly DiffCommentRecord[] | undefined,
  draft: CommentDraft | null,
): CommentAnnotation[] {
  const hasDraft = draft != null && draft.itemId === item.id;
  if ((!bucket || bucket.length === 0) && !hasDraft) {
    return EMPTY_ANNOTATIONS;
  }
  const annotations: CommentAnnotation[] = [];
  if (bucket && item.fileDiff != null) {
    for (let i = 0; i < bucket.length; i += 1) {
      const comment = bucket[i]!;
      const anchor = anchorComment(item.fileDiff, comment);
      if (anchor.state === "outdated") continue;
      annotations.push({
        side: comment.side,
        lineNumber: anchor.line,
        metadata: { kind: "comment", comment, anchor },
      });
    }
  }
  if (hasDraft) {
    annotations.push({
      side: draft.side,
      lineNumber: draft.endLine,
      metadata: { kind: "draft" },
    });
  }
  return annotations.length === 0 ? EMPTY_ANNOTATIONS : annotations;
}

/**
 * Derives the inline annotations for one diff item from the saved comments
 * and the in-progress draft. Comments anchor against the item's fileDiff;
 * outdated comments get no inline annotation (they stay sidebar-only).
 */
export function annotationsForItem(
  item: DiffItem,
  comments: readonly DiffCommentRecord[],
  draft: CommentDraft | null,
): CommentAnnotation[] {
  const hasDraft = draft != null && draft.itemId === item.id;
  if (comments.length === 0 && !hasDraft) {
    return EMPTY_ANNOTATIONS;
  }
  const annotations: CommentAnnotation[] = [];
  const path = item.fileDiff != null ? fileName(item.fileDiff, "") : "";
  if (path !== "") {
    for (let i = 0; i < comments.length; i += 1) {
      const comment = comments[i]!;
      if (comment.filePath !== path) continue;
      const anchor = anchorComment(item.fileDiff, comment);
      if (anchor.state === "outdated") continue;
      annotations.push({
        side: comment.side,
        lineNumber: anchor.line,
        metadata: { kind: "comment", comment, anchor },
      });
    }
  }
  if (hasDraft) {
    annotations.push({
      side: draft.side,
      lineNumber: draft.endLine,
      metadata: { kind: "draft" },
    });
  }
  return annotations.length === 0 ? EMPTY_ANNOTATIONS : annotations;
}

function sameAnchor(previous: AnchorResult, next: AnchorResult): boolean {
  if (previous.state !== next.state) {
    return false;
  }
  if (previous.state === "outdated" || next.state === "outdated") {
    return true;
  }
  return previous.line === next.line;
}

function sameCommentAnnotation(previous: CommentAnnotation, next: CommentAnnotation): boolean {
  if (previous.side !== next.side || previous.lineNumber !== next.lineNumber) {
    return false;
  }
  const previousMetadata = previous.metadata;
  const nextMetadata = next.metadata;
  if (previousMetadata.kind === "draft" || nextMetadata.kind === "draft") {
    return previousMetadata.kind === nextMetadata.kind;
  }
  return previousMetadata.comment === nextMetadata.comment && sameAnchor(previousMetadata.anchor, nextMetadata.anchor);
}

export function sameCommentAnnotations(
  previous: readonly CommentAnnotation[] | undefined,
  next: readonly CommentAnnotation[],
): boolean {
  const previousList = previous ?? [];
  if (previousList.length !== next.length) {
    return false;
  }
  for (let index = 0; index < next.length; index += 1) {
    if (!sameCommentAnnotation(previousList[index], next[index])) {
      return false;
    }
  }
  return true;
}

/**
 * Attaches derived annotations to a freshly streamed item (no version bump;
 * the item has never been handed to the CodeView yet).
 */
export function withCommentAnnotations(
  item: DiffItem,
  comments: readonly DiffCommentRecord[],
  draft: CommentDraft | null,
): DiffItem {
  const annotations = annotationsForItem(item, comments, draft);
  if (annotations.length === 0 && (item.annotations == null || item.annotations.length === 0)) {
    return item;
  }
  return { ...item, annotations };
}

/**
 * Recomputes annotations across all items, preserving item identity (and
 * version) for items whose annotations did not change so the controlled
 * CodeView only re-renders affected files.
 */
export function applyCommentAnnotations(
  items: readonly DiffItem[],
  comments: readonly DiffCommentRecord[],
  draft: CommentDraft | null,
): DiffItem[] {
  let commentsByPath: Map<string, DiffCommentRecord[]> | null = null;
  if (comments.length > 0 && items.length > 1) {
    commentsByPath = new Map();
    for (let i = 0; i < comments.length; i += 1) {
      const comment = comments[i]!;
      let list = commentsByPath.get(comment.filePath);
      if (!list) {
        list = [];
        commentsByPath.set(comment.filePath, list);
      }
      list.push(comment);
    }
  }
  let next: DiffItem[] | null = null;
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    let annotations: CommentAnnotation[];
    if (commentsByPath) {
      const path = item.fileDiff != null ? fileName(item.fileDiff, "") : "";
      annotations = annotationsForItemWithBucket(item, path !== "" ? commentsByPath.get(path) : undefined, draft);
    } else {
      annotations = annotationsForItem(item, comments, draft);
    }
    // Diff viewer items are always type "diff", so their annotations are
    // DiffLineAnnotation values even though CodeViewItem unions in file items.
    if (sameCommentAnnotations(item.annotations as CommentAnnotation[] | undefined, annotations)) {
      if (next) next.push(item);
      continue;
    }
    if (!next) next = items.slice(0, i);
    next.push({ ...item, annotations, version: (item.version ?? 0) + 1 });
  }
  return next ?? (items as DiffItem[]);
}

export type SidebarCommentEntry = {
  comment: DiffCommentRecord;
  itemId: string | null;
  anchor: AnchorResult;
  /** True while the diff is still streaming and this comment's file has not
   * arrived yet; render as loading instead of prematurely calling it
   * outdated. */
  pending: boolean;
};

/**
 * Builds the sidebar list: every comment (including outdated ones) resolved
 * to the first item whose fileDiff anchors it, falling back to the first item
 * with a matching path for outdated comments.
 */
export function sidebarCommentEntries(
  items: readonly DiffItem[],
  comments: readonly DiffCommentRecord[],
  streamComplete = true,
): SidebarCommentEntry[] {
  if (comments.length === 0) return [];
  const itemsByPath = new Map<string, DiffItem[]>();
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    if (item.fileDiff == null) continue;
    const path = fileName(item.fileDiff, "");
    let bucket = itemsByPath.get(path);
    if (!bucket) {
      bucket = [];
      itemsByPath.set(path, bucket);
    }
    bucket.push(item);
  }
  const out: SidebarCommentEntry[] = [];
  for (let i = 0; i < comments.length; i += 1) {
    const comment = comments[i]!;
    const candidates = itemsByPath.get(comment.filePath);
    let fallback: { itemId: string; anchor: AnchorResult } | null = null;
    let matched: SidebarCommentEntry | null = null;
    if (candidates) {
      for (let j = 0; j < candidates.length; j += 1) {
        const item = candidates[j]!;
        const anchor = anchorComment(item.fileDiff, comment);
        if (anchor.state !== "outdated") {
          matched = { comment, itemId: item.id, anchor, pending: false };
          break;
        }
        if (fallback === null) fallback = { itemId: item.id, anchor };
      }
    }
    out.push(
      matched ?? {
        comment,
        itemId: fallback?.itemId ?? null,
        anchor: fallback?.anchor ?? { state: "outdated" },
        pending: fallback == null && !streamComplete,
      },
    );
  }
  return out;
}
