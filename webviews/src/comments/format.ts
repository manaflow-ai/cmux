import { compareLocale } from "../ui/compareLocale";
import { diffExcerptFor, excerptFor, type CommentFileDiff } from "./anchor";
import type { DiffCommentRecord } from "./types";

export function commentBasename(filePath: string): string {
  const slash = filePath.lastIndexOf("/");
  return slash >= 0 && slash + 1 < filePath.length ? filePath.slice(slash + 1) : filePath;
}

export function commentDisplayName(comment: Pick<DiffCommentRecord, "filePath" | "startLine" | "endLine">): string {
  const base = `${commentBasename(comment.filePath)}:${comment.startLine}`;
  return comment.endLine > comment.startLine ? `${base}-${comment.endLine}` : base;
}

/**
 * Builds the precomputed submission text stored with a saved comment. Native
 * code submits this block verbatim when the workspace pending pool is consumed.
 */
export function commentSubmissionText(
  comment: Pick<DiffCommentRecord, "filePath" | "side" | "startLine" | "endLine" | "message">,
  fileDiff: CommentFileDiff | null | undefined,
): string {
  const lineRef =
    comment.endLine > comment.startLine ? `lines ${comment.startLine}-${comment.endLine}` : `line ${comment.startLine}`;
  const version = comment.side === "deletions" ? "old" : "new";
  const sections = [`Review comment on ${comment.filePath} ${lineRef} (${version} version):`];
  const diffExcerpt = diffExcerptFor(fileDiff, comment.side, comment.startLine, comment.endLine);
  if (diffExcerpt !== "") {
    sections.push(`\`\`\`diff\n${diffExcerpt}\n\`\`\``);
  } else {
    const excerpt = excerptFor(fileDiff, comment.side, comment.startLine, comment.endLine);
    if (excerpt !== "") {
      sections.push(excerpt);
    }
  }
  sections.push(comment.message);
  return `${sections.join("\n\n")}\n`;
}

/**
 * The one prompt "Send to agent" delivers: every comment's submission block, by file and line, so
 * the agent reads the review top to bottom.
 */
export function commentsPromptText(comments: readonly DiffCommentRecord[]): string {
  if (comments.length === 0) return "\n";
  const ordered =
    comments.length > 1
      ? comments
          .slice()
          .sort((a, b) => compareLocale(a.filePath, b.filePath) || a.startLine - b.startLine || a.endLine - b.endLine)
      : comments;
  let out = "";
  for (let i = 0; i < ordered.length; i += 1) {
    const comment = ordered[i]!;
    if (i > 0) out += "\n\n";
    out += (comment.submissionText ?? commentSubmissionText(comment, null)).trimEnd();
  }
  return `${out}\n`;
}
