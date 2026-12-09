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
/** `projected`: the folder is not copied; the machine reads it from the computer as it goes (below). */
/** `projection`: carried inline so `beforeSessionStart` mounts the folder without waiting for a second HTTP round trip. */
export type FolderStart = { id: string; name: string; projected?: boolean; projection?: FolderProjection };

// ---- projection: a folder too big to copy ----
//
// A folder over the caps is not copied. The machine shows it as it is on the person's computer
// and reads from there as the agent goes: a directory is listed the first time it is opened, a
// file's bytes are fetched the first time they are read, and both are kept on the machine from
// then on. Everything the agent writes lands in a folder of the machine's own, over the
// projected one (a kernel overlay): nothing is ever written to the person's computer.
//
// The computer serves its folder over its live socket (Ext `serve`, ns "folder"): the machine
// asks the control plane (`POST /v1/folders/machine/:id/fetch`, its link token), the control
// plane hands the question to the computer (Ext `fetch`), and the computer answers over HTTP
// (`POST /v1/folders/:id/answers/:req`). While the computer is away, what the machine already
// holds still reads; anything else fails with an I/O error within `PROJECTION_FETCH_MS`.
//
// The folder stays the computer's: what changes there after the start shows on the machine (`changes`
// below). The other way never happens by itself: the machine's writes stay in its own layer.

/** How long one question to the person's computer may take before the read fails. */
export const PROJECTION_FETCH_MS = 15_000;
/** The most bytes of a file one fetch brings. */
export const PROJECTION_READ_BYTES = 4 * 1024 * 1024;
/** The most entries one listing answer brings (the asked directory and directories below it). */
export const PROJECTION_LIST_ENTRIES = 20_000;

/** One name in a projected directory: `t` file, directory or link; `m` the mode bits; `s` bytes; `mt` modified, in ms; `l` a link's target. */
export type ProjectedEntry = { n: string; t: "f" | "d" | "l"; m: number; s: number; mt: number; l?: string };
/** What the folder itself is: sent once, with the start. */
/** `fold`: the computer's disk takes names without regard to case, so a name is also found by another spelling of its case. */
/** `home`: where the folder is from the person's home directory (`folderHome`); the machine makes the chat's folder at that path from its own. */
export type FolderProjection = { v: 1; name: string; root: ProjectedEntry; fold?: boolean; home?: string };

/**
 * Where `cwd` is from `home` ("manaflow/cmuxterm-hq"), when it is below it: a Cloud chat's folder is made at the same
 * path from the machine's home, so its terminal, its prompt and its agent show the project where it is on the Mac
 * (`~/manaflow/cmuxterm-hq`), not a folder of the machine's own (`~/chats/folders/<session>/<name>`).
 */
export function folderHome(cwd: string, home: string): string | undefined {
  const h = home.replace(/\/+$/, "");
  if (!h || !cwd.startsWith(`${h}/`)) return undefined;
  const rel = cwd.slice(h.length + 1).replace(/\/+$/, "");
  return folderHomeParts(rel) ? rel : undefined;
}

/** The names of a `home` path a machine may make: plain names, none hidden at the top (no `.ssh`, `.cloud-ts`); null for any other. */
export function folderHomeParts(home: unknown): string[] | null {
  if (typeof home !== "string" || !home || home.length > 1024) return null;
  const parts = home.split("/");
  if (parts.length > 32 || parts.some((p) => !p || p === "." || p === ".." || p.includes("\0") || /[\n\r]/.test(p))) return null;
  return parts[0]!.startsWith(".") || parts[0] === "chats" ? null : parts;
}

/** The most paths one question names in `forgot`; a machine that dropped more says `[""]` (everything). */
export const PROJECTION_FORGOT_PATHS = 2000;

/**
 * `forgot`: directories an earlier answer brought unasked that the machine dropped before it
 * opened them (it holds a bounded number of entries); the computer forgets it sent them, so a
 * later answer brings them again. `[""]`: all of them.
 */
/**
 * How the machine is being walked, as its own file server sees directories opened: `deep`, each
 * directory and then the ones in it (`find`, `du`, a search); `wide`, directories of one level
 * with the ones below left alone (`find -maxdepth 2`). The computer fills an answer with
 * what such a walk opens next.
 */
export type ProjectionWalk = "deep" | "wide";

/** The most files one `bulk` question names, and the most bytes of each that come (a file bigger than this is read in pieces, by `read`). */
export const PROJECTION_BULK_FILES = 4000;
export const PROJECTION_BULK_FILE_BYTES = 256 * 1024;

/**
 * `bulk`: many small files in one question, by their paths from the folder (`path` is ""). A repository's loose
 * refs, a tree's instruction files: thousands of files of a few bytes, each of which was a round trip of its own.
 * A computer that does not know the question answers EIO, and the machine goes back to one `read` per file.
 *
 * `only`: the asked directory's entries as they are now and nothing else: how the machine reads again a
 * directory it holds, after the computer said something changed in it.
 *
 * `changes`: which directories the machine was sent have changed on the computer since the answer that
 * gave `since` ("" the first time). The computer keeps watch over the folder; the machine asks while the
 * folder is in use and reads those directories again, so what a person changes on their computer shows on
 * the machine within a few seconds: a new file, an edit, a rename, a delete.
 */
export type ProjectionFetch =
  | { op: "list"; path: string; forgot?: string[]; walk?: ProjectionWalk; only?: boolean }
  | { op: "read"; path: string; off: number; len: number }
  | { op: "bulk"; path: ""; paths: string[] }
  | { op: "changes"; since: string };
/**
 * A `bulk` answer: each file's bytes (base64) by its path, whole or its first `PROJECTION_BULK_FILE_BYTES`. A path
 * that is missing was not read (it is gone, hidden, not a file, or the answer was full at `PROJECTION_READ_BYTES`):
 * the machine asks for it by itself when something reads it.
 */
export type ProjectionBulk = { files: Record<string, string> };
/**
 * The computer also says when something changed, without being asked (Ext `changed`, ns "folder", body
 * `ProjectionChanged`, over its live socket): the control plane passes it to the folder's machine (Ext
 * `changed`, body `{ id }`), which then asks `changes`. Nothing is carried but the folder's id: a word that is
 * lost costs nothing, since the machine asks by itself while the folder is in use.
 */
export type ProjectionChanged = { ids: string[] };
/** The most directories one `changes` answer names; past it the answer says `all`. */
export const PROJECTION_CHANGED_DIRS = 2000;
/**
 * A `changes` answer. `at`: what to ask `since` next. `dirs`: the directories, by their path from the folder
 * ("" for the folder), in which a name came, went or changed. `all`: the computer cannot say which (it was
 * not watching since `since`: it started again, or too much changed), so any of them may have.
 */
export type ProjectionChanges = { at: string; dirs?: string[]; all?: true };
/** The Ext `fetch` body the computer gets. */
export type ProjectionAsk = ProjectionFetch & { req: string; id: string };
/** A `list` answer: the asked directory, and as many directories near it as fit (below it, then beside it, then further up), each by its path from the folder ("" for the folder). `next`: the next directory in a walk, so the machine can pipeline it while walking this batch. */
export type ProjectionListing = { dirs: Record<string, ProjectedEntry[]>; next?: string };
/** Why a fetch failed, as the errno the machine's read ends with. */
export type ProjectionErrorCode = "ENOENT" | "ENOTDIR" | "EISDIR" | "EACCES" | "EIO";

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
  /** Where the folder is from the person's home directory (`folderHome`). */
  home?: string;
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
export type FolderPutRequest = { manifest: FolderManifest } | { projection: FolderProjection } | { error: string; code?: string };

// ---- control plane <-> machine (Ext bodies, ns "folder") ----
export type MachineFolderRestoreRequest = { sessionId: string; manifest: FolderManifest };
/** How a machine's kernel mounts a projected folder from its machine agent: 9p where it has it, else its NFSv4 client. */
export type FolderTransport = "9p" | "nfs4";
/** `transport`: a projected folder's, as the machine chose it at the mount. */
export type MachineFolderRestoreResponse = { cwd: string; ms: number; transport?: FolderTransport };
/** How a chat's folder came to its machine, said in the chat's events (`raw`, kind `FOLDER_NS`) once it is there. */
export type FolderArrived = { mode: "copied" } | { mode: "projected"; transport: FolderTransport | null };
export type MachineFolderProjectRequest = { sessionId: string; id: string; projection: FolderProjection };
