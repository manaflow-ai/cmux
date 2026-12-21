// What the changes view shows beyond one turn: a git scope of the session's repository, ported
// from the changes pane in the agent-pane reference prototype (src/changes/model.ts). The session
// host answers `git.diff {scope, include_patch}` and `git.status` in the shapes of cmux-tui's
// resource catalog (GitDiffResult, GitStatusResult); the mock daemon answers both from its
// fixture. The wire is snake_case; the view's types are not.
import type { DiffHunk, DiffLine, TurnFile } from "../diffTypes";
import type { StringKey } from "../i18n";

export type ChangeScope = "lastTurn" | "uncommitted" | "unstaged" | "staged" | "committed" | "branch";

export type ChangedFile = {
  /// Relative to the repository's top level.
  path: string;
  previousPath?: string;
  status: "added" | "modified" | "deleted" | "renamed" | "untracked";
  additions: number;
  deletions: number;
  /// The file's unified diff, from its `@@` hunks on; absent for a binary file.
  patch?: string;
  binary?: boolean;
  /// The patch stopped short of the whole diff.
  patchTruncated?: boolean;
  blobFingerprint?: string;
};

export type ChangeSet = {
  scope: ChangeScope;
  /// The repository's top level, so a file's path can be copied or opened.
  root?: string;
  head?: string;
  base?: string;
  files: ChangedFile[];
  additions?: number;
  deletions?: number;
  /// Untracked files left out to keep the view responsive.
  untrackedSkipped?: number;
  totalFiles?: number;
  filesOmitted?: number;
};

export type GitStatus = {
  root?: string;
  branch?: string;
  upstream?: string;
  base?: string;
  ahead: number;
  behind: number;
  detached?: boolean;
};

/// Where the view reads a scope from: the session host, or the mock daemon in mock mode.
/// `status` names the branch the Branch scope compares with its base.
/// `turn` reads a turn's checkpoint pair (turnCheckpoint.ts), when the host keeps them.
/// `commit` and `push` change the repository; `status` then also gives their HEAD and ahead
/// count.
export type ChangesSource = {
  diff: (scope: ChangeScope) => Promise<unknown>;
  /// Stages files (or unstages them), named as `diff` names them; absent where the view can't.
  stage?: (paths: string[], unstage: boolean) => Promise<unknown>;
  /// Stages one hunk of a file (or unstages it): its lines, each ` `, `-` or `+` then the text.
  /// `paths` is the file, then a rename's previous path, named as for `stage`.
  stageHunk?: (paths: string[], hunk: string[], unstage: boolean) => Promise<unknown>;
  /// Opens the pushed branch's pull request: `{url, number}`; absent where the view can't.
  pullRequest?: () => Promise<unknown>;
  /// The pull request's review threads, `{url, number, threads}` (changes/reviewThreads.ts).
  reviewThreads?: () => Promise<unknown>;
  status?: () => Promise<unknown>;
  /// One file of a scope with every unchanged line as context (changes/wholeFile.ts), named from the
  /// repository's top; absent where the host can't read it.
  wholeFile?: (scope: ChangeScope, path: string) => Promise<unknown>;
  turn?: (turn: { rowId: string }) => Promise<unknown>;
  /// `git.commit` and `git.push` with the page's params and `idempotency_key`; each resolves to
  /// the session host's MutationResult (changes/gitWrite.ts).
  commit?: (params: Record<string, unknown>) => Promise<unknown>;
  push?: (params: Record<string, unknown>) => Promise<unknown>;
};

/// The checked-out branch and the base the Branch scope compares it with, from `git.status`,
/// or undefined on a detached head or without a base.
export function readBranch(value: unknown): { branch: string; base: string } | undefined {
  const raw = (value && typeof value === "object" ? value : {}) as Record<string, unknown>;
  const branch = text(raw.branch);
  const base = text(raw.base);
  return raw.detached !== true && branch && base ? { branch, base } : undefined;
}

/// Each scope's label key in the pane's string table (render with `t(SCOPE_LABEL[scope])`).
export const SCOPE_LABEL = {
  lastTurn: "changes.scope.lastTurn",
  uncommitted: "changes.scope.uncommitted",
  unstaged: "changes.scope.unstaged",
  staged: "changes.scope.staged",
  committed: "changes.scope.committed",
  branch: "changes.scope.branch",
} as const satisfies Record<ChangeScope, StringKey>;

const STATUSES = new Set<ChangedFile["status"]>(["added", "modified", "deleted", "renamed", "untracked"]);
const count = (value: unknown) => (typeof value === "number" && Number.isFinite(value) && value > 0 ? value : 0);
const text = (value: unknown) => (typeof value === "string" && value ? value : undefined);

/// A ChangeSet from whatever the host sent, or undefined when it isn't one.
export function readChangeSet(value: unknown, scope: ChangeScope): ChangeSet | undefined {
  if (!value || typeof value !== "object" || !Array.isArray((value as ChangeSet).files)) return undefined;
  const raw = value as Record<string, unknown>;
  const rawFiles = raw.files as unknown[];
  const files: ChangedFile[] = [];
  for (let i = 0; i < rawFiles.length; i += 1) {
    const file = rawFiles[i] as Record<string, unknown> | null;
    const path = text(file?.path);
    if (!file || !path) continue;
    const status = STATUSES.has(file.status as ChangedFile["status"])
      ? (file.status as ChangedFile["status"])
      : "modified";
    files.push({
      path,
      previousPath: text(file.previous_path),
      status,
      additions: count(file.additions),
      deletions: count(file.deletions),
      patch: text(file.patch),
      blobFingerprint: text(file.blob_fingerprint),
      binary: file.binary === true,
      patchTruncated: file.patch_truncated === true,
    });
  }
  return {
    scope,
    root: text(raw.root),
    head: text(raw.head),
    base: text(raw.base),
    files,
    additions: count(raw.additions),
    deletions: count(raw.deletions),
    untrackedSkipped: count(raw.untracked_skipped),
    totalFiles: count(raw.total_files),
    filesOmitted: count(raw.files_omitted),
  };
}

/// A unified patch's hunks, numbered from their `@@` headers. Each hunk reads as many
/// lines as its header counts, so a blank context line whose space was trimmed in transit
/// still counts, and anything after the hunk ("\ No newline at end of file") does not.
const HUNK_HEADER_RE = /^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/;

export function patchHunks(patch: string | undefined): DiffHunk[] {
  if (!patch) return [];
  const hunks: DiffHunk[] = [];
  let lines: DiffLine[] = [];
  let oldLine = 0;
  let newLine = 0;
  let oldLeft = 0;
  let newLeft = 0;
  // The patch's final newline ends its last line; it does not start a blank one.
  const limit = patch.charCodeAt(patch.length - 1) === 10 ? patch.length - 1 : patch.length;
  let start = 0;
  while (true) {
    const nl = patch.indexOf("\n", start);
    const end = nl < 0 || nl > limit ? limit : nl;
    const lineEnd = end > start && patch.charCodeAt(end - 1) === 13 ? end - 1 : end;
    const first = lineEnd > start ? patch.charCodeAt(start) : -1;
    if (first === 64 && lineEnd - start >= 11 && patch.charCodeAt(start + 1) === 64) {
      const header = HUNK_HEADER_RE.exec(patch.slice(start, lineEnd));
      if (header) {
        lines = [];
        hunks.push({ lines });
        oldLine = Number(header[1]);
        oldLeft = header[2] === undefined ? 1 : Number(header[2]);
        newLine = Number(header[3]);
        newLeft = header[4] === undefined ? 1 : Number(header[4]);
      }
    } else if (oldLeft > 0 || newLeft > 0) {
      if (first === 43 && newLeft > 0) {
        lines.push({ type: "add", text: patch.slice(start + 1, lineEnd), newLine: newLine++ });
        newLeft -= 1;
      } else if (first === 45 && oldLeft > 0) {
        lines.push({ type: "del", text: patch.slice(start + 1, lineEnd), oldLine: oldLine++ });
        oldLeft -= 1;
      } else if ((first === 32 || first === -1) && oldLeft > 0 && newLeft > 0) {
        lines.push({
          type: "context",
          text: first === 32 ? patch.slice(start + 1, lineEnd) : "",
          oldLine: oldLine++,
          newLine: newLine++,
        });
        oldLeft -= 1;
        newLeft -= 1;
      }
    }
    if (nl < 0 || nl >= limit) break;
    start = nl + 1;
  }
  return hunks;
}

/// A scope's files as the view's files: one edit each, with the patch's line numbers.
export function changeSetFiles(changeSet: ChangeSet): TurnFile[] {
  const root = changeSet.root?.replace(/\/+$/, "");
  return changeSet.files.map((file) => ({
    path: root ? `${root}/${file.path}` : file.path,
    displayPath: file.path,
    edits: [{ toolId: changeSet.scope, hunks: file.binary ? [] : patchHunks(file.patch), numbered: true }],
    additions: file.additions,
    deletions: file.deletions,
    created: file.status === "added" || file.status === "untracked",
    deleted: file.status === "deleted",
    binary: file.binary,
    patchTruncated: file.patchTruncated,
    patch: file.patch,
    blobFingerprint: file.blobFingerprint,
  }));
}
