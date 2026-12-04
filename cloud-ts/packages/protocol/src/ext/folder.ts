import type { BlobRef } from "./move.ts";

// A folder on the person's computer as a new thread's working folder on the machine.
//
// The client packs the folder and streams it as content-addressed chunks into the move's chunk
// store (`PUT /v1/move/blobs/:sha`) while the control plane places the machine, then posts the
// manifest (`POST /v1/folders/:id`). Before the harness starts, the control plane has the
// machine fetch the chunks (`/v1/move/machine/blobs/:sha`, over HTTP: no shared disk) and
// unpack them; the folder it made is the session's cwd. Writes stay on the machine.
//
// A git folder travels as a git pack (the branch's commits, the staged index and the files on
// disk as three commits, as a move does), so `git status` on the machine shows the same
// changes; files .gitignore excludes never leave. A folder below a repository's top travels as
// that folder alone, re-rooted on a commit of its own. Any other folder travels as a tar.gz of
// its files, minus build output, dependencies and files that look like secrets.

export const FOLDER_NS = "folder";

/** The most a folder may hold on disk (and the most its packed payload may be). */
export const FOLDER_MAX_BYTES = 256 * 1024 * 1024;
export const FOLDER_MAX_FILES = 100_000;

/** On `CreateThreadRequest.folder`: the folder whose manifest `POST /v1/folders/:id` brings. */
export type FolderStart = { id: string; name: string };

export type FolderGit = {
  branch: string | null;
  /** The checked-out commit (a commit of its own for a folder below the repository's top). */
  head: string;
  index: string;
  worktree: string;
  tree: string;
  /** Commits whose parents did not travel (written to .git/shallow on the machine). */
  shallow: string[];
  /** The repository's `origin`, without credentials; absent for a folder below the top. */
  remote?: string;
  /** Where the folder sits in its repository on the person's computer ("" for the top). */
  subdir: string;
};

export type FolderManifest = {
  v: 1;
  /** The folder's name; the machine's cwd has the same basename. */
  name: string;
  kind: "git" | "files";
  /** A git pack (kind "git") or a tar.gz of the files (kind "files"). */
  payload: BlobRef;
  git?: FolderGit;
  /** Files left on the computer: they look like secrets, or are too big. */
  skipped: string[];
  files: number;
  bytes: number;
};

/** `POST /v1/folders/:id`: the manifest once the chunks are up, or why the folder cannot come. */
export type FolderPutRequest = { manifest: FolderManifest } | { error: string; code?: string };

// ---- control plane <-> machine (Ext bodies, ns "folder") ----
export type MachineFolderRestoreRequest = { sessionId: string; manifest: FolderManifest };
export type MachineFolderRestoreResponse = { cwd: string; ms: number };
