// The Files page's ops (`cmux.files.*`, CmuxNextApp FileTreePageProvider). Paths are relative to
// the tab's folder, '/'-separated, "" for the folder itself; the page never sends an absolute path.

export const FilesOps = {
  /** `{}` -> `RootInfo`: the folder this tab shows. */
  root: "cmux.files.root",
  /** `{path}` -> `Listing`: one folder's children: in a git repository as git sees them (ignored
   * files hidden), elsewhere from the disk. */
  list: "cmux.files.list",
  /** `{path}` -> `FileReadResult`: reads a file inside the workspace root off the main thread. */
  read: "cmux.files.read",
  /** `{path, text, baseHash?}` -> `FileSaveResult`: hash-checked save inside the workspace root. */
  save: "cmux.files.save",
  /** `{path}` -> `null`: creates a folder inside the workspace root. */
  mkdir: "cmux.files.mkdir",
  /** `{}` -> `GitStatusResult`: working-tree git status badges relative to the root folder. */
  gitStatus: "cmux.files.gitStatus",
  /** `{path}`: opens a file in its own dedicated editor/markdown tab. */
  open: "cmux.files.open",
} as const;

/** The native UI op for the pasteboard, when the page origin cannot use the async clipboard. */
export const CLIPBOARD_WRITE = "cmux.app.clipboard.write";

export type EntryKind = "file" | "directory";
export type GitBadge = "M" | "U" | "A" | "D" | "R";

export interface FileEntry {
  name: string;
  kind: EntryKind;
  git?: GitBadge;
}

export interface RootInfo {
  /** The folder's absolute path, for Copy Path and the header's tooltip. */
  folder: string;
  /** Its last path component. */
  name: string;
  /** Optional relative file path to open immediately (Reveal in cmux Files). */
  initialFile?: string;
}

export interface GitStatusResult {
  statuses: Record<string, GitBadge>;
}

export interface Listing {
  entries: FileEntry[];
  /** The folder has more children than the page was sent. */
  truncated: boolean;
}

export interface FileReadResult {
  path: string;
  name: string;
  text: string;
  hash: string;
  size: number;
  binary: boolean;
  readOnly: boolean;
  readOnlyReason?: string;
  /** Optional inline data URL for image previews. */
  dataUrl?: string;
}

export interface FileSaveResult {
  hash: string;
  written: boolean;
}

export type MarkdownViewMode = "preview" | "source";

export function isMarkdownPath(path: string): boolean {
  return /\.(md|mdx|markdown)$/i.test(path);
}

export function isImagePath(path: string): boolean {
  return /\.(png|jpe?g|gif|webp|svg|ico|bmp|avif)$/i.test(path);
}

export function formatByteSize(bytes: number): string {
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}
