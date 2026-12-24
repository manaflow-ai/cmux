// The mock daemon's git: what `git.diff` and `git.status` answer for the seeded sessions, in
// the shapes of cmux-tui's resource catalog. The worked session's branch holds the worked turn's edits, half staged, on top of
// one earlier commit; the dotfiles sessions sit outside a repository and fail to load.
import { diffHunks, diffLines, editPatch, type TurnFile } from "./diff";
import type { ChangedFile, ChangeScope } from "./changes/model";
import { mockSessions, WORKED_SESSION, workedSources } from "./mockFixture";

const manifestBefore = `export type Manifest = { name: string; files: string[] };

export function manifestFor(name: string, files: string[]): Manifest {
  return { name, files };
}
`;
const manifestAfter = `export type Manifest = { name: string; files: string[]; uploadedAt: string };

export function manifestFor(name: string, files: string[]): Manifest {
  return { name, files: [...files].sort(), uploadedAt: new Date().toISOString() };
}
`;

/// A file's change as git reports it: counts and the patch from its first `@@` on, with
/// `context` unchanged lines around each change (`git diff --unified`).
function changed(
  path: string,
  status: ChangedFile["status"],
  before: string | undefined,
  after: string,
  context?: number,
): ChangedFile & { before?: string; after: string } {
  const hunks = diffHunks(diffLines(before, after), 1, context);
  const file: TurnFile = { path, displayPath: path, edits: [], additions: 0, deletions: 0, created: before == null };
  const patch = editPatch(file, { toolId: "git", hunks, numbered: true }).split("\n").slice(3).join("\n");
  const lines = hunks.flatMap((hunk) => hunk.lines);
  return {
    path,
    status,
    additions: lines.filter((line) => line.type === "add").length,
    deletions: lines.filter((line) => line.type === "del").length,
    patch,
    before,
    after,
  };
}

const { upload, retry, test } = workedSources;
const staged = [changed(retry.path, "added", undefined, retry.after)];
const unstaged = [
  changed(upload.path, "modified", upload.before, upload.after),
  changed(test.path, "modified", test.before, test.after),
];
const committed = [changed("Sources/Fleet/manifest.ts", "modified", manifestBefore, manifestAfter)];
const workedScopes: Record<Exclude<ChangeScope, "lastTurn">, ReturnType<typeof changed>[]> = {
  uncommitted: [...staged, ...unstaged],
  unstaged,
  staged,
  committed,
  branch: [...committed, ...staged, ...unstaged],
};

/// The sessions whose folder is not a git repository.
const outsideGit = new Set(mockSessions.filter((session) => session.cwd === "~/code/dotfiles").map((s) => s.sessionId));

const rootOf = (sessionId: string) =>
  mockSessions.find((session) => session.sessionId === sessionId)?.cwd ?? workedSources.root;

/// A GitDiffResult: patches only when asked for, as the session host does; `narrow` keeps only
/// `paths` and reads them with `context` unchanged lines (Show more lines, changes/wholeFile.ts).
export function mockGitDiff(
  sessionId: string,
  scope: ChangeScope,
  includePatch: boolean,
  narrow: { paths?: string[]; context?: number } = {},
) {
  if (outsideGit.has(sessionId)) throw new Error("Not a git repository");
  if (!Object.hasOwn(workedScopes, scope)) throw new Error(`Unknown scope ${scope}`);
  const { paths, context } = narrow;
  const files = (sessionId === WORKED_SESSION ? workedScopes[scope as keyof typeof workedScopes] : [])
    .filter((file) => !paths || paths.includes(file.path))
    .map((file) => (context === undefined ? file : changed(file.path, file.status, file.before, file.after, context)));
  // The compared commit: the merge base for branch, HEAD's first parent for committed.
  const base = scope === "branch" ? "origin/main" : scope === "committed" ? "4be1c2e~1" : undefined;
  return {
    scope,
    root: rootOf(sessionId),
    head: "4be1c2e",
    ...(base ? { base } : {}),
    files: files.map((file) => ({
      path: file.path,
      ...(file.previousPath ? { previous_path: file.previousPath } : {}),
      status: file.status,
      additions: file.additions,
      deletions: file.deletions,
      ...(file.binary ? { binary: true } : {}),
      ...(includePatch && file.patch !== undefined ? { patch: file.patch } : {}),
      ...(includePatch && file.patchTruncated ? { patch_truncated: true } : {}),
    })),
    additions: files.reduce((sum, file) => sum + file.additions, 0),
    deletions: files.reduce((sum, file) => sum + file.deletions, 0),
    total_files: files.length,
    files_omitted: 0,
  };
}

/// A GitStatusResult.
export function mockGitStatus(sessionId: string) {
  if (outsideGit.has(sessionId)) throw new Error("Not a git repository");
  const session = mockSessions.find((entry) => entry.sessionId === sessionId);
  const branch = session?.branch ?? "main";
  const state = repo(sessionId);
  return {
    root: rootOf(sessionId),
    detached: false,
    branch,
    head: state.head,
    upstream: "origin/main",
    base: "origin/main",
    ahead: state.ahead,
    behind: 0,
  };
}

export const MAX_MOCK_GIT_REPOS = 64;
export const MAX_MOCK_GIT_REPLIES = 256;
/// Each session's HEAD and how far it is ahead of origin/main, as the mock's commits and pushes
/// leave them; and each key's first result, so a retry replays it as the session host does.
const repos = new Map<string, { head: string; ahead: number; made: number }>();
const replies = new Map<string, unknown>();

export function mockGitCacheSizesForTest(): { repos: number; replies: number } {
  return { repos: repos.size, replies: replies.size };
}

export function resetMockGitCachesForTest(): void {
  repos.clear();
  replies.clear();
}

const repo = (sessionId: string) => {
  const existing = repos.get(sessionId);
  if (existing) {
    repos.delete(sessionId);
    repos.set(sessionId, existing);
    return existing;
  }
  if (repos.size >= MAX_MOCK_GIT_REPOS) {
    const oldest = repos.keys().next().value;
    if (oldest !== undefined) repos.delete(oldest);
  }
  const state = { head: "4be1c2e9a0f1b2c3d4e5f60718293a4b5c6d7e8f", ahead: 1, made: 0 };
  repos.set(sessionId, state);
  return state;
};

/// A refusal as the session host words it: `operation.failed` with the machine reason.
function refused(operation: string, reason: string, output?: string) {
  return Object.assign(new Error(reason), {
    code: "operation.failed",
    details: { operation, reason, extra: { message: reason, ...(output ? { output } : {}) } },
  });
}

function keyed(sessionId: string, key: unknown, run: () => unknown) {
  const id = `${sessionId}\u0000${String(key)}`;
  const first = replies.get(id);
  if (first) {
    replies.delete(id);
    replies.set(id, first);
    return { ...(first as object), replayed: true };
  }
  const result = run();
  if (replies.size >= MAX_MOCK_GIT_REPLIES) {
    const oldest = replies.keys().next().value;
    if (oldest !== undefined) replies.delete(oldest);
  }
  replies.set(id, result);
  return result;
}

/// `git.commit`: a message `fail:<reason>` is refused with that reason, so every failure state
/// can be shown in mock mode; anything else commits and puts the branch one more commit ahead.
export function mockGitCommit(sessionId: string, params: Record<string, unknown>) {
  if (outsideGit.has(sessionId)) throw refused("git.commit", "not_a_repository");
  return keyed(sessionId, params.idempotency_key, () => {
    const state = repo(sessionId);
    const message = typeof params.message === "string" ? params.message : "";
    const failure = /^fail:(\w+)/.exec(message)?.[1];
    if (failure) throw refused("git.commit", failure, "hook output\nline 2");
    if (typeof params.expected_head === "string" && params.expected_head !== state.head)
      throw refused("git.commit", "head_moved");
    const parent = state.head;
    state.made += 1;
    state.head = `${state.made.toString(16).padStart(8, "0")}${parent.slice(8)}`;
    state.ahead += 1;
    const files = params.all === true ? workedScopes.uncommitted : workedScopes.staged;
    return {
      value: {
        root: rootOf(sessionId),
        commit: state.head,
        branch: mockSessions.find((entry) => entry.sessionId === sessionId)?.branch ?? "main",
        parent,
        summary: message.split("\n")[0] ?? "",
        files_changed: files.length,
        additions: files.reduce((sum, file) => sum + file.additions, 0),
        deletions: files.reduce((sum, file) => sum + file.deletions, 0),
      },
      generation: "mock",
      revision: state.made,
      replayed: false,
    };
  });
}

/// `git.push`: sends the branch to origin/main; a branch already there is up to date.
export function mockGitPush(sessionId: string, params: Record<string, unknown>) {
  if (outsideGit.has(sessionId)) throw refused("git.push", "not_a_repository");
  return keyed(sessionId, params.idempotency_key, () => {
    const state = repo(sessionId);
    if (typeof params.expected_head === "string" && params.expected_head !== state.head)
      throw refused("git.push", "head_moved");
    const upToDate = state.ahead === 0;
    state.ahead = 0;
    return {
      value: {
        root: rootOf(sessionId),
        remote: "origin",
        branch: mockSessions.find((entry) => entry.sessionId === sessionId)?.branch ?? "main",
        upstream: "origin/main",
        pushed_commit: state.head,
        created_upstream: false,
        up_to_date: upToDate,
      },
      generation: "mock",
      revision: state.made,
      replayed: false,
    };
  });
}
