// The changes view's Commit and Push: reads `git.status` for the HEAD and ahead count, runs one
// write at a time, and keeps the outcome until the next write or a dismiss. A stale reply never
// shows: each status read and each write is numbered, and only the latest settles.
import { useCallback, useEffect, useRef, useState } from "react";
import { useAutoRetry } from "../autoRetry";
import { translate } from "../i18n";
import type { ChangesSource } from "./model";
import {
  canPush,
  commitParams,
  failureText,
  isNoRepository,
  pushParams,
  readCommitDone,
  readNewFiles,
  readPushDone,
  readWriteFailure,
  readWriteStatus,
  REFRESH_REASONS,
  shortCommit,
  WriteKeys,
  type CommitScope,
  type GitWriteOp,
  type NewFiles,
  type WriteFailure,
  type WriteStatus,
} from "./gitWrite";

export type GitWriteState =
  | { phase: "busy"; op: GitWriteOp }
  | { phase: "done"; op: GitWriteOp; text: string }
  | { phase: "failed"; op: GitWriteOp; text: string; failure: WriteFailure; canRetry: boolean; canRefresh: boolean };

export type GitWrite = {
  /// Commit and Push are offered only when the source can run them.
  available: boolean;
  status?: WriteStatus;
  statusFailed: boolean;
  /// The status read has kept failing past the house deadline while it is read again on its own
  /// (autoRetry.ts): the view says so in one quiet line, with no button.
  statusStillTrying?: boolean;
  state?: GitWriteState;
  commit: (message: string, scope: CommitScope, includeNew: boolean) => Promise<boolean>;
  /// The untracked files "Include new files" would commit, from the Uncommitted diff.
  listNewFiles: () => Promise<NewFiles>;
  push: () => Promise<boolean>;
  /// Runs the failed write again with its params and key.
  retry: () => void;
  /// Reads the status again, reloads the scope and drops the outcome (a stale view after a failed
  /// write). A status read that failed alone is read again on its own, never by a click.
  refresh: () => void;
  /// Reads the status again only while the folder was found outside a repository, so a `git init`
  /// made while the view is open brings Commit and Push back (the view calls it on each scope load).
  recheck: () => void;
  dismiss: () => void;
};

/// `onChanged` runs after each write that succeeds (and after Refresh, with no op), so the view
/// reloads its scope. The status is read when the view opens, after each write and on Refresh;
/// not on a scope reload, so Commit and Push keep the HEAD the reader saw and a view that went
/// stale refuses with `head_moved` instead of acting on a state nobody looked at.
/// `keys` is the session's key ring, kept by the page across a close and reopen of the view, so
/// a retry after an uncertain write still sends its key.
export function useGitWrite(
  source: ChangesSource | undefined,
  onChanged: (op?: GitWriteOp) => void,
  keys?: WriteKeys,
): GitWrite {
  const capable = !!(source?.status && source.commit && source.push);
  // A folder outside a repository has no branch to read: no Commit or Push, and no error either.
  const [noRepository, setNoRepository] = useState(false);
  const noRepositoryRef = useRef(false);
  const available = capable && !noRepository;
  const [status, setStatus] = useState<WriteStatus>();
  const [statusFailed, setStatusFailed] = useState(false);
  const [state, setState] = useState<GitWriteState>();
  const statusRef = useRef<WriteStatus | undefined>(undefined);
  const reads = useRef(0);
  const writes = useRef(0);
  const busy = useRef(false);
  const last = useRef<{ op: GitWriteOp; params: Record<string, unknown> } | undefined>(undefined);
  const [ownKeys] = useState(() => new WriteKeys());
  const keyRing = keys ?? ownKeys;

  const readStatus = useCallback(async (): Promise<WriteStatus | undefined> => {
    if (!source?.status) return undefined;
    const read = ++reads.current;
    try {
      const next = readWriteStatus(await source.status());
      if (read === reads.current) {
        statusRef.current = next;
        setStatus(next);
        setStatusFailed(!next);
        noRepositoryRef.current = false;
        setNoRepository(false);
      }
      return next;
    } catch (error) {
      if (read === reads.current) {
        const outside = isNoRepository(error);
        statusRef.current = undefined;
        setStatus(undefined);
        setStatusFailed(!outside);
        noRepositoryRef.current = outside;
        setNoRepository(outside);
      }
      return undefined;
    }
  }, [source]);

  // The status is read when the view opens.
  useEffect(() => {
    if (capable) void readStatus();
  }, [capable, readStatus]);
  // A status read that failed is read again on its own (a re-read is no decision: Leo, 2026-11-22, "vacuous
  // decisions like that should be just done"); only one that keeps failing is said, with no button.
  const { stillTrying: statusStillTrying } = useAutoRetry(capable && statusFailed, () => void readStatus());

  const run = useCallback(
    async (op: GitWriteOp, params: Record<string, unknown>): Promise<boolean> => {
      const send = op === "commit" ? source?.commit : source?.push;
      if (!send || busy.current) return false;
      busy.current = true;
      const write = ++writes.current;
      last.current = { op, params };
      setState({ phase: "busy", op });
      const idempotency_key = keyRing.keyFor(op, params);
      return await runGitWrite(
        async () => {
          const result = await send({ ...params, idempotency_key });
          keyRing.succeeded(op);
          if (write === writes.current) setState({ phase: "done", op, text: doneText(op, result) });
          await readStatus();
          onChanged(op);
          return true;
        },
        (error) => {
          const failure = readWriteFailure(error);
          // A merge or rebase began after the status was read: read it again, so Commit turns off.
          if (failure.reason === "merge_in_progress") void readStatus();
          if (write === writes.current)
            setState({
              phase: "failed",
              op,
              failure,
              text: failureText(op, failure),
              canRetry: failure.kind === "uncertain" || RETRYABLE.has(failure.reason ?? ""),
              canRefresh: REFRESH_REASONS.has(failure.reason ?? ""),
            });
          return false;
        },
        () => {
          busy.current = false;
        },
      );
    },
    [source, readStatus, onChanged, keyRing],
  );

  const commit = useCallback(
    async (message: string, scope: CommitScope, includeNew: boolean) => {
      const current = statusRef.current ?? (await readStatus());
      return run("commit", commitParams(message, scope, current?.head, includeNew, current?.sessionId));
    },
    [run, readStatus],
  );

  const push = useCallback(async () => {
    let current = statusRef.current ?? (await readStatus());
    // A status that says nothing to push may be stale: read it once more before refusing.
    // `expected_head` still guards the push against a branch that moves after this read.
    if (!canPush(current)) current = await readStatus();
    if (!canPush(current)) {
      const failure: WriteFailure = {
        kind: "refused",
        reason: current?.detached ? "detached_head" : "nothing_to_push",
      };
      setState({
        phase: "failed",
        op: "push",
        failure,
        text: current?.detached
          ? translate("git.push.detachedHead")
          : current
            ? translate("git.push.nothing")
            : // retry-prompt-ok: a push refused on an unread status; Refresh then Push is the person's write.
              translate("git.statusFailed"),
        canRetry: false,
        canRefresh: !current,
      });
      return false;
    }
    return run("push", pushParams(current?.head, current?.sessionId));
  }, [run, readStatus]);

  const retry = useCallback(() => {
    if (last.current) void run(last.current.op, last.current.params);
  }, [run]);
  const refresh = useCallback(() => {
    setState(undefined);
    void readStatus();
    onChanged();
  }, [readStatus, onChanged]);
  const recheck = useCallback(() => {
    if (capable && noRepositoryRef.current) void readStatus();
  }, [capable, readStatus]);
  const dismiss = useCallback(() => setState(undefined), []);
  const listNewFiles = useCallback(async () => {
    const files = source ? readNewFiles(await source.diff("uncommitted")) : undefined;
    // l10n-allow: an internal error; NewFileList shows git.commit.newFilesFailed instead.
    if (!files) throw new Error("No new file list");
    return files;
  }, [source]);

  return {
    available,
    status,
    statusFailed,
    statusStillTrying,
    state,
    commit,
    listNewFiles,
    push,
    retry,
    refresh,
    recheck,
    dismiss,
  };
}

function doneText(op: GitWriteOp, result: unknown): string {
  if (op === "commit") {
    const done = readCommitDone(result);
    return done
      ? translate("git.commit.done", { commit: shortCommit(done.commit), summary: done.summary })
      : translate("git.commit.doneBare");
  }
  const done = readPushDone(result);
  if (!done) return translate("git.push.doneBare");
  return translate(done.upToDate ? "git.push.upToDate" : "git.push.done", { upstream: done.upstream });
}

/// Refusals that can pass on their own, so Retry is offered: a timeout, the network, a lock,
/// cmux failing to record a result it may have reached.
const RETRYABLE = new Set(["timed_out", "network_failed", "index_locked", "store_failed"]);

async function runGitWrite<T>(
  work: () => Promise<T>,
  onError: (error: unknown) => T,
  onFinally: () => void,
): Promise<T> {
  try {
    return await work();
  } catch (error) {
    return onError(error);
  } finally {
    onFinally();
  }
}
