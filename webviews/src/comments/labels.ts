const DIFF_COMMENT_LABEL_FALLBACKS = {
  comments: "Comments",
  addComment: "Add comment",
  commentPlaceholder: "Leave a comment",
  saveComment: "Comment",
  cancelComment: "Cancel",
  deleteComment: "Delete",
  editComment: "Edit",
  outdatedComment: "Outdated",
  noComments: "No comments yet",
  sendComments: "Send to agent",
  sendingComments: "Sending…",
  sendCommentsFailed: "Not sent. Your comments are kept.",
  replyComment: "Reply",
  replyPlaceholder: "Reply to this thread",
  resolveComment: "Resolve",
  reopenComment: "Reopen",
  you: "You",
  agent: "Agent",
  // A review worktree's (`cmux git review start <url>`): its drafts go to the pull request as one review.
  postComments: "Post to GitHub",
  postingComments: "Posting…",
  postCommentsFailed: "Not posted. Your drafts are kept.",
  // `{pr}` is the pull request's reference, `owner/repo#123`.
  reviewingPullRequest: "Reviewing {pr}",
  postedComments: "Posted to {pr}",
} as const;

export type DiffCommentLabelKey = keyof typeof DIFF_COMMENT_LABEL_FALLBACKS;
export type DiffCommentLabels = Record<DiffCommentLabelKey, string>;

type LabelsPayload = { labels?: Record<string, string> } | null | undefined;

/**
 * Resolves a comments label from the payload with an inline fallback. These
 * keys are newer than the base diff viewer labels, so older payloads may not
 * carry them; unlike the main resolver this never asserts on missing keys.
 */
export function commentLabel(payload: LabelsPayload, key: DiffCommentLabelKey, fallback: string): string {
  return payload?.labels?.[key] ?? fallback;
}

const LABEL_KEYS = Object.keys(DIFF_COMMENT_LABEL_FALLBACKS) as DiffCommentLabelKey[];
const PLACEHOLDER_RE = /\{(\w+)\}/g;

export function resolveCommentLabels(payload: LabelsPayload): DiffCommentLabels {
  const labels = {} as DiffCommentLabels;
  for (let i = 0; i < LABEL_KEYS.length; i += 1) {
    const key = LABEL_KEYS[i]!;
    labels[key] = commentLabel(payload, key, DIFF_COMMENT_LABEL_FALLBACKS[key]);
  }
  return labels;
}

/** `label` with its `{name}` placeholders filled; an unknown one stays as written. */
export function fillCommentLabel(label: string, values: Record<string, string>): string {
  if (!label.includes("{")) return label;
  return label.replace(PLACEHOLDER_RE, (match, name: string) => values[name] ?? match);
}
