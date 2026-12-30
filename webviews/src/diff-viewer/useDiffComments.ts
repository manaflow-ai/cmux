// Owns the diff viewer's review comments: saving, deleting and submitting them through the host
// bridge or locally, and posting a review worktree's drafts to its pull request.
import type { SelectedLineRange } from "@pierre/diffs";
import { useCallback, useEffect, useLayoutEffect, useRef, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../ui/visibleInterval";
import { lineTextFor, type CommentFileDiff } from "../comments/anchor";
import {
  DiffCommentsBridgeError,
  deleteComment as bridgeDeleteComment,
  postComments as bridgePostComments,
  saveComment as bridgeSaveComment,
  sendComments as bridgeSendComments,
  sendThreadedComments as bridgeSendThreadedComments,
  threadComment as bridgeThreadComment,
  listCommentsAndReview,
} from "../comments/bridge";
import { commentSubmissionText, commentsPromptText } from "../comments/format";
import type {
  CommentsPostState,
  CommentsSendState,
  DiffCommentRecord,
  DiffCommentSide,
  DiffReviewPosted,
  DiffReviewTarget,
} from "../comments/types";
import { fileName, type DiffItem } from "../diff-stream";
import { type AppAction, type AppState } from "./state";
import { useSyncedRef } from "./useSyncedRef";

/**
 * Bundles the diff comment handlers: loading persisted comments, opening a
 * draft from the gutter utility, and saving/editing/deleting. Saved comments
 * carry a precomputed `submissionText`; native code pools them per workspace
 * and consumes the pool on TextBox submit. A host that sends to the diff's
 * chat (`canSend`) takes every saved comment as one prompt (`send`) and clears
 * them once the chat took it. A review worktree's (`review`, from the host's list) posts them to
 * its pull request as one GitHub review (`post`) and clears them once GitHub took it.
 */
/** One Send as it went out: the comments, their versions, the prompt and its id. */
type SendBatch = { ids: string[]; versions: Record<string, string>; text: string; opid: string };
/** One Post as it went out: the comments, their versions and its id. */
type PostBatch = { ids: string[]; versions: Record<string, string>; opid: string };

/**
 * The batch a press sends: the repository's unfinished one while every comment in it is listed
 * unchanged (its id then makes the host apply it once), else a fresh one of every listed comment.
 */
function nextBatch<Batch extends { ids: string[]; versions: Record<string, string> }>(
  pending: Batch | undefined,
  comments: readonly DiffCommentRecord[],
  fresh: (ids: string[], versions: Record<string, string>) => Batch,
): Batch {
  if (pending != null) {
    const listed = new Map<string, string>();
    for (let i = 0; i < comments.length; i += 1) {
      const comment = comments[i]!;
      listed.set(comment.id, comment.updatedAt);
    }
    let allMatch = true;
    for (let i = 0; i < pending.ids.length; i += 1) {
      const id = pending.ids[i]!;
      if (listed.get(id) !== pending.versions[id]) {
        allMatch = false;
        break;
      }
    }
    if (allMatch) return pending;
  }
  const ids: string[] = [];
  const versions: Record<string, string> = Object.create(null) as Record<string, string>;
  for (let i = 0; i < comments.length; i += 1) {
    const comment = comments[i]!;
    ids.push(comment.id);
    versions[comment.id] = comment.updatedAt;
  }
  return fresh(ids, versions);
}

export function useDiffComments({
  bridgeAvailable,
  canSend,
  comments,
  dispatch,
  latestState,
  repoRoot,
  commentsThreads = false,
}: {
  bridgeAvailable: boolean;
  canSend: boolean;
  comments?: readonly DiffCommentRecord[];
  dispatch: React.Dispatch<AppAction>;
  latestState: React.MutableRefObject<AppState>;
  repoRoot: string | null;
  commentsThreads?: boolean;
}) {
  const activeRepoRoot = useSyncedRef(repoRoot);
  const [sendState, setSendState] = useState<CommentsSendState>("idle");
  // The pull request this worktree reviews (absent for an ordinary one), and its last post.
  const [review, setReview] = useState<DiffReviewTarget | undefined>(undefined);
  const [postState, setPostState] = useState<CommentsPostState>("idle");
  const [posted, setPosted] = useState<DiffReviewPosted | undefined>(undefined);
  const [postError, setPostError] = useState<string | undefined>(undefined);
  // Each repository's last send that did not finish, as sent: the chat may have taken it before
  // the host failed to clear its comments, so the next Send there sends that same batch under the
  // same prompt id (acpmux answers a repeated id with its first delivery) while its comments are
  // listed unchanged; one added or edited since waits for the press after. The original request
  // payload is retained because the daemon binds the full request fingerprint to the idempotency
  // key; its versioned clear still leaves edits and deletions in the store.
  const pendingSends = useRef(new Map<string, { items: (SendBatch | undefined)[]; head: number }>());
  // The same for Post: a post GitHub took whose reply was lost is posted again under its opid, which
  // the host answers with the first post's review instead of a second review on the pull request.
  // A reopened page has no batch, but makes the same opid from the same drafts (`postOpid`).
  const pendingPosts = useRef(new Map<string, PostBatch>());
  // The draft save on its way, by draft and message: pressing Comment again on the same text reuses
  // its opid, so the host stores the comment once.
  const draftSave = useRef<{ draft: unknown; message: string; opid: string } | null>(null);
  // Invalidates stale in-flight comment refreshes across repo switches, bootstraps, mutations, or newer refreshes.
  const loadGeneration = useRef(0);
  const latestRefreshGeneration = useRef(0);
  // Set after a threaded send succeeds so a required post-send refresh (which loads `sentIn` for
  // polling) is re-issued if an overlapping local mutation invalidates it while in flight.
  const needsRefresh = useRef(false);
  // Another repository: its Send, Post, review target, and draft save start clean synchronously on frame 0.
  const [trackedRepoRoot, setTrackedRepoRoot] = useState(repoRoot);
  if (trackedRepoRoot !== repoRoot) {
    setTrackedRepoRoot(repoRoot);
    if (sendState !== "idle") setSendState("idle");
    if (review !== undefined) setReview(undefined);
    if (postState !== "idle") setPostState("idle");
    if (posted !== undefined) setPosted(undefined);
    if (postError !== undefined) setPostError(undefined);
  }
  useLayoutEffect(() => {
    loadGeneration.current += 1;
    latestRefreshGeneration.current = 0;
    needsRefresh.current = false;
    draftSave.current = null;
  }, [repoRoot]);
  const onLoaded = useCallback(
    (comments: DiffCommentRecord[], loadedReview?: DiffReviewTarget) => {
      loadGeneration.current += 1;
      needsRefresh.current = false;
      dispatch({ type: "replace-comments", comments });
      setReview(loadedReview);
    },
    [dispatch],
  );

  const refreshComments = useCallback(async () => {
    if (!commentsThreads || !bridgeAvailable || repoRoot == null) {
      return;
    }
    const generation = ++loadGeneration.current;
    latestRefreshGeneration.current = generation;
    try {
      const loaded = await listCommentsAndReview(repoRoot);
      if (activeRepoRoot.current !== repoRoot) {
        return;
      }
      if (loadGeneration.current === generation) {
        needsRefresh.current = false;
        dispatch({ type: "replace-comments", comments: loaded.comments, preserveDraft: true });
        setReview(loaded.review);
      } else if (needsRefresh.current && latestRefreshGeneration.current === generation) {
        void refreshComments();
      }
    } catch (error) {
      console.warn("cmux diff comments refresh failed", error);
    }
  }, [activeRepoRoot, bridgeAvailable, commentsThreads, dispatch, repoRoot]);

  const hasAwaiting =
    comments != null ? comments.some((comment) => comment.sentIn != null && comment.resolved !== true) : undefined;

  useEffect(() => {
    if (!commentsThreads || !bridgeAvailable || repoRoot == null) {
      return;
    }
    // Only a thread sent to the agent and still open can gain an answer the page has not written.
    const awaitingAgent = () =>
      latestState.current.comments.some((comment) => comment.sentIn != null && comment.resolved !== true);
    const shouldPoll = () => !isPageHidden() && (hasAwaiting ?? awaitingAgent());
    let interval: number | undefined;
    const syncPolling = () => {
      window.clearInterval(interval);
      interval = undefined;
      if (!shouldPoll()) return;
      interval = window.setInterval(() => {
        if (shouldPoll()) {
          void refreshComments();
        } else {
          window.clearInterval(interval);
          interval = undefined;
        }
      }, 4000);
    };
    const refresh = () => {
      syncPolling();
      if (shouldPoll()) {
        void refreshComments();
      }
    };
    const onFocus = () => refresh();
    window.addEventListener("focus", onFocus);
    const stopVisibility = onPageVisibilityChange(() => refresh());
    syncPolling();
    return () => {
      window.removeEventListener("focus", onFocus);
      stopVisibility();
      window.clearInterval(interval);
    };
  }, [bridgeAvailable, commentsThreads, hasAwaiting, latestState, refreshComments, repoRoot]);

  const onGutterUtilityClick = (range: SelectedLineRange, context: { item: DiffItem }) => {
    const side: DiffCommentSide = range.side === "deletions" ? "deletions" : "additions";
    dispatch({
      type: "set-draft",
      draft: {
        itemId: context.item.id,
        side,
        startLine: Math.min(range.start, range.end),
        endLine: Math.max(range.start, range.end),
      },
    });
  };

  const saveDraft = (item: DiffItem, message: string) => {
    const draft = latestState.current.draft;
    if (draft == null || draft.itemId !== item.id || message.trim() === "") {
      return;
    }
    const input = {
      filePath: fileName(item.fileDiff, ""),
      side: draft.side,
      startLine: draft.startLine,
      endLine: draft.endLine,
      lineText: lineTextFor(item.fileDiff, draft.side, draft.endLine) ?? "",
      message,
    };
    const record = { ...input, submissionText: commentSubmissionText(input, item.fileDiff) };
    const prior = draftSave.current;
    const opid =
      prior?.draft === draft && prior.message === message ? prior.opid : `diff-comment-${crypto.randomUUID()}`;
    draftSave.current = { draft, message, opid };
    loadGeneration.current += 1;
    const save =
      bridgeAvailable && repoRoot != null
        ? bridgeSaveComment(repoRoot, record, opid)
        : Promise.resolve(localCommentRecord(record));
    save
      .then((saved) => {
        if (activeRepoRoot.current !== repoRoot) {
          return;
        }
        loadGeneration.current += 1;
        dispatch({ type: "upsert-comment", comment: saved });
        if (latestState.current.draft === draft) {
          dispatch({ type: "set-draft", draft: null });
        }
        if (draftSave.current?.draft === draft && draftSave.current.opid === opid) {
          draftSave.current = null;
        }
      })
      .catch((error) => console.warn("cmux diff comment save failed", error));
  };

  const editMessage = (comment: DiffCommentRecord, message: string, fileDiff: CommentFileDiff | null | undefined) => {
    if (message.trim() === "") {
      return;
    }
    const edited = { ...comment, message, updatedAt: new Date().toISOString() };
    const updated = { ...edited, submissionText: commentSubmissionText(edited, fileDiff) };
    loadGeneration.current += 1;
    const save = bridgeAvailable && repoRoot != null ? bridgeSaveComment(repoRoot, updated) : Promise.resolve(updated);
    save
      .then((saved) => {
        if (activeRepoRoot.current === repoRoot) {
          loadGeneration.current += 1;
          dispatch({ type: "upsert-comment", comment: saved });
        }
      })
      .catch((error) => console.warn("cmux diff comment edit failed", error));
  };

  const remove = (comment: DiffCommentRecord) => {
    const targetRepoRoot = repoRoot;
    if (bridgeAvailable && repoRoot != null) {
      // The comment leaves the page at once; if the host could not delete it, it comes back: it is
      // still stored (and still goes to the agent with the next submit), so the page must not say
      // it is gone.
      bridgeDeleteComment(repoRoot, comment.id).catch((error) => {
        console.warn("cmux diff comment delete failed", error);
        if (activeRepoRoot.current === targetRepoRoot) {
          loadGeneration.current += 1;
          dispatch({ type: "upsert-comment", comment });
        }
      });
    }
    if (activeRepoRoot.current === targetRepoRoot) {
      loadGeneration.current += 1;
      dispatch({ type: "remove-comment", id: comment.id });
    }
  };

  const send = () => {
    const comments = latestState.current.comments;
    if (!canSend || !bridgeAvailable || repoRoot == null || comments.length === 0 || sendState === "sending") {
      return;
    }
    const targetRepoRoot = repoRoot;
    const pending = pendingSends.current.get(targetRepoRoot) ?? { items: [], head: 0 };
    let batch: SendBatch | undefined;
    while (pending.head < pending.items.length && batch == null) {
      const original = pending.items[pending.head]!;
      let unchanged = false;
      for (let i = 0; i < comments.length; i += 1) {
        const comment = comments[i]!;
        if (
          Object.prototype.hasOwnProperty.call(original.versions, comment.id) &&
          original.versions[comment.id] === comment.updatedAt
        ) {
          unchanged = true;
          break;
        }
      }
      if (!unchanged) {
        pending.items[pending.head] = undefined;
        pending.head += 1;
        if (pending.head === pending.items.length) {
          pending.items.length = 0;
          pending.head = 0;
        }
        continue;
      }
      batch = original;
    }
    if (batch == null) {
      const ids: string[] = [];
      const versions: Record<string, string> = Object.create(null) as Record<string, string>;
      for (let i = 0; i < comments.length; i += 1) {
        const comment = comments[i]!;
        ids.push(comment.id);
        versions[comment.id] = comment.updatedAt;
      }
      batch = {
        ids,
        versions,
        text: commentsPromptText(comments),
        opid: `diff-comments-${crypto.randomUUID()}`,
      };
      pending.items.push(batch);
    }
    if (pending.head < pending.items.length) pendingSends.current.set(targetRepoRoot, pending);
    else pendingSends.current.delete(targetRepoRoot);
    loadGeneration.current += 1;
    setSendState("sending");
    const sendRequest: Promise<string[] | undefined> = commentsThreads
      ? bridgeSendThreadedComments(targetRepoRoot, batch.ids, batch.opid).then(() => undefined)
      : bridgeSendComments(targetRepoRoot, batch.ids, batch.versions, batch.text, batch.opid);
    sendRequest
      .then((cleared) => {
        const outstanding = pendingSends.current.get(targetRepoRoot);
        if (outstanding && outstanding.head < outstanding.items.length) {
          if (outstanding.items[outstanding.head]?.opid === batch.opid) {
            outstanding.items[outstanding.head] = undefined;
            outstanding.head += 1;
            if (outstanding.head === outstanding.items.length) {
              outstanding.items.length = 0;
              outstanding.head = 0;
            }
          }
        }
        if (outstanding && outstanding.head < outstanding.items.length) {
          pendingSends.current.set(targetRepoRoot, outstanding);
        } else {
          pendingSends.current.delete(targetRepoRoot);
        }
        // Another repository is shown now: its button is idle; the sent one lists what the host kept
        // when it is shown again.
        if (activeRepoRoot.current !== targetRepoRoot) return setSendState("idle");
        loadGeneration.current += 1;
        if (commentsThreads) {
          needsRefresh.current = true;
          void refreshComments();
          setSendState("idle");
          return;
        }
        // Only the comments sent and unchanged since leave, together; one saved or edited while the
        // send was on its way stays for the next send.
        removeUnchanged(cleared ?? [], batch.versions);
        setSendState("idle");
      })
      .catch((error) => {
        console.warn("cmux diff comments send failed", error);
        setSendState(activeRepoRoot.current === targetRepoRoot ? "failed" : "idle");
      });
  };

  const reply = useCallback(
    (comment: DiffCommentRecord, message: string) => {
      if (!commentsThreads || !bridgeAvailable || repoRoot == null || message.trim() === "") return;
      const targetRepoRoot = repoRoot;
      loadGeneration.current += 1;
      bridgeThreadComment(targetRepoRoot, comment.id, { reply: message }, `diff-comment-reply-${crypto.randomUUID()}`)
        .then((updated) => {
          if (activeRepoRoot.current === targetRepoRoot) {
            loadGeneration.current += 1;
            dispatch({ type: "upsert-comment", comment: updated });
          }
        })
        .catch((error) => console.warn("cmux diff comment reply failed", error));
    },
    [activeRepoRoot, bridgeAvailable, commentsThreads, dispatch, repoRoot],
  );

  const resolve = useCallback(
    (comment: DiffCommentRecord, resolved: boolean) => {
      if (!commentsThreads || !bridgeAvailable || repoRoot == null) return;
      const targetRepoRoot = repoRoot;
      loadGeneration.current += 1;
      bridgeThreadComment(targetRepoRoot, comment.id, { resolved }, `diff-comment-resolve-${crypto.randomUUID()}`)
        .then((updated) => {
          if (activeRepoRoot.current === targetRepoRoot) {
            loadGeneration.current += 1;
            dispatch({ type: "upsert-comment", comment: updated });
          }
        })
        .catch((error) => console.warn("cmux diff comment resolve failed", error));
    },
    [activeRepoRoot, bridgeAvailable, commentsThreads, dispatch, repoRoot],
  );

  const removeUnchanged = (cleared: readonly string[], versions: Record<string, string>) => {
    if (cleared.length === 0) return;
    const current = new Map<string, string>();
    const list = latestState.current.comments;
    for (let i = 0; i < list.length; i += 1) {
      const comment = list[i]!;
      current.set(comment.id, comment.updatedAt);
    }
    const ids: string[] = [];
    for (let i = 0; i < cleared.length; i += 1) {
      const id = cleared[i]!;
      if (current.get(id) === versions[id]) ids.push(id);
    }
    if (ids.length > 0) dispatch({ type: "remove-comments", ids });
  };

  /** Posts every saved comment to the worktree's pull request as one review, as `send` sends. */
  const post = () => postBatch(false);

  /** `post`; `fresh` skips the unfinished batch, which the host said never reached GitHub. */
  const postBatch = (fresh: boolean): void => {
    const comments = latestState.current.comments;
    if (review == null || !bridgeAvailable || repoRoot == null || comments.length === 0 || postState === "posting") {
      return;
    }
    const targetRepoRoot = repoRoot;
    // A post that may have reached GitHub is retried under its own opid while any of its drafts is
    // still listed, edited or not: the host finds the review that opid posted (its marker) instead of
    // posting the same drafts again under a new one; a draft edited since stays for the next post.
    const pending = fresh ? undefined : pendingPosts.current.get(targetRepoRoot);
    let reusePending = false;
    if (pending != null) {
      const listed = new Set<string>();
      for (let i = 0; i < comments.length; i += 1) listed.add(comments[i]!.id);
      for (let i = 0; i < pending.ids.length; i += 1) {
        if (listed.has(pending.ids[i]!)) {
          reusePending = true;
          break;
        }
      }
    }
    const batch = reusePending
      ? pending!
      : nextBatch(undefined, comments, (ids, versions) => ({
          ids,
          versions,
          opid: postOpid(targetRepoRoot, ids, versions),
        }));
    pendingPosts.current.set(targetRepoRoot, batch);
    loadGeneration.current += 1;
    setPostState("posting");
    setPostError(undefined);
    bridgePostComments(targetRepoRoot, batch.ids, batch.versions, batch.opid)
      .then(({ cleared, ...result }) => {
        pendingPosts.current.delete(targetRepoRoot);
        if (activeRepoRoot.current !== targetRepoRoot) return setPostState("idle");
        loadGeneration.current += 1;
        // As with a send: a draft edited while the review was on its way stays, with its edit.
        removeUnchanged(cleared, batch.versions);
        setPosted(result);
        setPostState("posted");
      })
      .catch((error: unknown) => {
        console.warn("cmux diff review post failed", error);
        if (activeRepoRoot.current !== targetRepoRoot) return setPostState("idle");
        // The host found no review under this opid and none of its drafts unchanged: nothing of it
        // reached GitHub, so the drafts as they are now go as a new review.
        if (
          !fresh &&
          batch === pending &&
          error instanceof DiffCommentsBridgeError &&
          error.reason === "nothing_to_post"
        ) {
          pendingPosts.current.delete(targetRepoRoot);
          setPostState("idle");
          postBatch(true);
          return;
        }
        // gh's own words say what to fix (a login, a moved head); the drafts stay for the retry.
        setPostError(error instanceof Error && error.message !== "" ? error.message : undefined);
        setPostState("failed");
      });
  };

  return {
    canPost: review != null && bridgeAvailable,
    canSend: canSend && bridgeAvailable,
    threaded: commentsThreads && bridgeAvailable,
    editMessage,
    onGutterUtilityClick,
    onLoaded,
    post,
    postError,
    posted,
    postState,
    remove,
    refreshComments,
    reply,
    resolve,
    review,
    saveDraft,
    send,
    sendState,
  };
}

/**
 * A post's opid, from what it posts: the same drafts at the same versions get the same one, so a
 * page reopened after a post whose reply was lost retries under its key, and the host finds the
 * review it may have posted instead of posting it again. Drafts posted are cleared, so the same
 * drafts never go out as a second review on purpose.
 */
function postOpid(repoRoot: string, ids: readonly string[], versions: Record<string, string>): string {
  const sorted = ids.slice();
  if (sorted.length > 1) sorted.sort();
  // Two FNV-1a hashes streamed across `repoRoot + "\n" + sorted "id@version" lines`, 64 bits together.
  let h1 = 2166136261;
  let h2 = 84696351;
  const feed = (str: string) => {
    for (let i = 0; i < str.length; i += 1) {
      const c = str.charCodeAt(i);
      h1 = Math.imul(h1 ^ c, 16777619) >>> 0;
      h2 = Math.imul(h2 ^ c, 16777619) >>> 0;
    }
  };
  feed(repoRoot);
  for (let i = 0; i < sorted.length; i += 1) {
    const id = sorted[i]!;
    h1 = Math.imul(h1 ^ 10, 16777619) >>> 0;
    h2 = Math.imul(h2 ^ 10, 16777619) >>> 0;
    feed(id);
    h1 = Math.imul(h1 ^ 64, 16777619) >>> 0;
    h2 = Math.imul(h2 ^ 64, 16777619) >>> 0;
    const version = versions[id];
    if (version) feed(version);
  }
  return `diff-review-${h1.toString(16).padStart(8, "0")}${h2.toString(16).padStart(8, "0")}`;
}

function localCommentRecord(input: Omit<DiffCommentRecord, "id" | "createdAt" | "updatedAt">): DiffCommentRecord {
  const now = new Date().toISOString();
  return { ...input, id: crypto.randomUUID(), createdAt: now, updatedAt: now };
}
