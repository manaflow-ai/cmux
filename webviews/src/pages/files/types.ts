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
  /** `{}` -> `RecentFoldersResult`: recently opened local folders for the empty state & switcher. */
  recentFolders: "cmux.files.recentFolders",
  /** `{}` -> `ChooseFolderResult`: opens cmux's native folder picker and switches the tab to it. */
  chooseFolder: "cmux.files.chooseFolder",
  /** `{path}` -> `RootInfo`: switches this local tab to an absolute folder path. */
  openFolder: "cmux.files.openFolder",
  /** `{path? | folderPath?}` -> `null`: starts a native cmux drag session for dropping into panes/splits. */
  startDrag: "cmux.files.startDrag",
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

export interface RootResponse {
  folder: string | null;
  name: string | null;
  home?: string;
  remote?: boolean;
  initialFile?: string;
}

export interface RootInfo {
  /** The folder's absolute path, for Copy Path and the header's tooltip. */
  folder: string;
  /** Its last path component. */
  name: string;
  /** True when the folder lives on a remote/Cloud machine rather than this Mac. */
  remote?: boolean;
  /** Optional relative file path to open immediately (Reveal in cmux Files). */
  initialFile?: string;
}

export interface RecentFolderItem {
  path: string;
  name: string;
  openedAt: number;
}

export interface RecentFoldersResult {
  home: string;
  items: RecentFolderItem[];
}

export interface ChooseFolderResult {
  folder?: string;
  name?: string;
  cancelled?: boolean;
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

const MARKDOWN_PATH_RE = /\.(md|mdx|markdown)$/i;
const IMAGE_PATH_RE = /\.(png|jpe?g|gif|webp|svg|ico|bmp|avif)$/i;

export function isMarkdownPath(path: string): boolean {
  return path.lastIndexOf(".") >= 0 && MARKDOWN_PATH_RE.test(path);
}

export function isImagePath(path: string): boolean {
  return path.lastIndexOf(".") >= 0 && IMAGE_PATH_RE.test(path);
}

export function formatByteSize(bytes: number): string {
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}
