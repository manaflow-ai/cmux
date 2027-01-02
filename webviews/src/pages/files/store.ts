// The Files page's state owner: right-sidebar hierarchical tree, navigation history (Back/Forward),
// recents, active file document (Monaco, Markdown, or Image), file creation, and hash-checked save.
import type { PageClient } from "../shared/pageClient";
import { OWNER_SENTENCE, userMessage } from "../shared/userMessage";
import { onPageVisibilityChange } from "../../ui/visibleInterval";
import {
  CLIPBOARD_WRITE,
  FilesOps,
  type ChooseFolderResult,
  type FileEntry,
  type FileReadResult,
  type FileSaveResult,
  type GitBadge,
  type GitStatusResult,
  type Listing,
  type MarkdownViewMode,
  type RecentFolderItem,
  type RecentFoldersResult,
  type RootInfo,
  type RootResponse,
} from "./types";

type FolderSearchMeta = {
  lower: string;
  prefixLower: string;
  hidden: boolean;
  depth: number;
};

const FOLDER_SEARCH_META_CAP = 4096;
const folderSearchMetaCache = new Map<string, FolderSearchMeta>();

function folderSearchMeta(folder: string): FolderSearchMeta {
  const cached = folderSearchMetaCache.get(folder);
  if (cached) return cached;
  const lower = folder ? folder.toLowerCase() : "";
  const hidden = folder.length > 0 && (folder.charCodeAt(0) === 46 || folder.includes("/."));
  const prefixLower = lower ? `${lower}/` : "";
  let depth = 0;
  if (folder.length > 0) {
    depth = 1;
    for (let pos = folder.indexOf("/"); pos >= 0; pos = folder.indexOf("/", pos + 1)) depth += 1;
  }
  const meta: FolderSearchMeta = { lower, prefixLower, hidden, depth };
  if (folderSearchMetaCache.size >= FOLDER_SEARCH_META_CAP) folderSearchMetaCache.clear();
  folderSearchMetaCache.set(folder, meta);
  return meta;
}

const SENTENCES = {
  "cmux.files.no_folder": OWNER_SENTENCE,
  "cmux.files.open_failed": OWNER_SENTENCE,
  "cmux.files.unavailable": OWNER_SENTENCE,
  "cmux.app.user_only": OWNER_SENTENCE,
} as const;

export interface FolderState {
  entries?: FileEntry[];
  truncated?: boolean;
  loading: boolean;
  failed?: string;
}

export interface Row {
  path: string;
  name: string;
  kind: FileEntry["kind"];
  depth: number;
  expanded: boolean;
  git?: GitBadge;
}

export interface ActiveFileState {
  path: string;
  name: string;
  text: string;
  savedText: string;
  hash: string;
  /** Incremented only on file navigation (`readFile`), never on draft recovery or saves. */
  navSeq: number;
  /** Incremented when the editor must reload text (disk loads or recovered drafts), never on typing or normal saves. */
  loadSeq: number;
  size: number;
  binary: boolean;
  readOnly: boolean;
  readOnlyReason?: string;
  dataUrl?: string;
  loading: boolean;
  saving: boolean;
  dirty: boolean;
  error?: string;
}

export interface SearchHit {
  path: string;
  name: string;
  folder: string;
  kind: FileEntry["kind"];
  git?: GitBadge;
}

export interface FilesSnapshot {
  loaded: boolean;
  rootEpoch: number;
  root?: RootInfo;
  homeDir?: string;
  recentFolders: readonly RecentFolderItem[];
  draggingPath?: string;
  failed?: string;
  unavailable?: boolean;
  notice?: string;
  rows: Row[];
  folders: ReadonlyMap<string, FolderState>;
  expanded: ReadonlySet<string>;
  selected?: string;
  activeFile: ActiveFileState | null;
  mdMode: MarkdownViewMode;
  recents: readonly string[];
  canGoBack: boolean;
  canGoForward: boolean;
}

function sameSet(a: ReadonlySet<string>, b: ReadonlySet<string>): boolean {
  if (a.size !== b.size) return false;
  for (const value of a) {
    if (!b.has(value)) return false;
  }
  return true;
}

export const joinPath = (folder: string, name: string) => (folder ? `${folder}/${name}` : name);
export const parentPath = (path: string) => path.slice(0, Math.max(0, path.lastIndexOf("/")));
const baseName = (path: string) => path.slice(path.lastIndexOf("/") + 1);

const MAX_RECENTS = 8;
const MAX_DRAFTS = 20;
const MAX_HISTORY = 50;
export const MAX_CACHED_RECENT_FOLDERS = 64;
const storedRecentsCache = new Map<string, { raw: string | null; list: readonly string[] }>();

function cacheStoredRecents(folder: string, raw: string | null, list: readonly string[]): void {
  storedRecentsCache.delete(folder);
  storedRecentsCache.set(folder, { raw, list });
  while (storedRecentsCache.size > MAX_CACHED_RECENT_FOLDERS) {
    const oldest = storedRecentsCache.keys().next().value;
    if (oldest === undefined) break;
    storedRecentsCache.delete(oldest);
  }
}

function readStoredRecents(folder: string): string[] {
  try {
    const raw = localStorage.getItem(`cmux.files.recents:${folder}`);
    const cached = storedRecentsCache.get(folder);
    if (cached && cached.raw === raw) {
      storedRecentsCache.delete(folder);
      storedRecentsCache.set(folder, cached);
      return cached.list.slice();
    }
    if (!raw) {
      cacheStoredRecents(folder, raw, []);
      return [];
    }
    const parsed = JSON.parse(raw);
    const list = Array.isArray(parsed)
      ? parsed.filter((x): x is string => typeof x === "string").slice(0, MAX_RECENTS)
      : [];
    cacheStoredRecents(folder, raw, list);
    return list.slice();
  } catch {
    return [];
  }
}

function writeStoredRecents(folder: string, items: readonly string[]): void {
  const capped = items.slice(0, MAX_RECENTS);
  const serialized = JSON.stringify(capped);
  const key = `cmux.files.recents:${folder}`;
  try {
    if (localStorage.getItem(key) === serialized) {
      cacheStoredRecents(folder, serialized, capped);
      return;
    }
    localStorage.setItem(key, serialized);
    cacheStoredRecents(folder, serialized, capped);
  } catch {
    // Storage unavailable in isolated origin; keep recents in memory.
  }
}

export class FilesStore {
  private loaded = false;
  private root?: RootInfo;
  private homeDir?: string;
  private recentFolders: RecentFolderItem[] = [];
  private draggingPath?: string;
  private dragSeq = 0;
  private stopDragWatch?: () => void;
  private failed?: string;
  private unavailable = false;
  private notice?: string;
  private requests = new Map<string, number>();
  private lastRequest = 0;
  private readSeq = 0;
  private editorReloadSeq = 0;
  private folders = new Map<string, FolderState>();
  private expanded = new Set<string>();
  private selected?: string;
  private activeFile: ActiveFileState | null = null;
  private mdMode: MarkdownViewMode = "preview";
  private recents: string[] = [];
  private history: Array<{ folder: string; file: string | null }> = [];
  private historyIndex = -1;
  private drafts = new Map<string, { text: string; baseHash: string }>();
  private readonly pendingSaves = new Set<{ path: string; baseHash: string; text: string }>();
  private pendingReadSaves: {
    readSeq: number;
    entries: Array<{ path: string; baseHash: string; hash: string; text: string }>;
  } | null = null;
  private gitStatuses: Record<string, GitBadge> = {};
  private gitStatusEpoch = 0;
  private gitVersion = 0;
  private lastGitVersion = 0;
  private prefetchedSearch = false;
  private rootEpoch = 0;
  private folderSwitchSeq = 0;
  private selectionEpoch = 0;
  private openAttempt = 0;
  private copyAttempt = 0;
  private snapshot: FilesSnapshot = {
    loaded: false,
    rootEpoch: 0,
    recentFolders: [],
    rows: [],
    folders: this.folders,
    expanded: new Set(),
    activeFile: null,
    mdMode: "preview",
    recents: [],
    canGoBack: false,
    canGoForward: false,
  };
  private listeners = new Set<() => void>();

  constructor(
    private readonly client: PageClient | null,
    private readonly writeClipboard?: (text: string) => Promise<void>,
  ) {}

  subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    return () => void this.listeners.delete(listener);
  };

  getSnapshot = () => this.snapshot;

  dispose(): void {
    this.dragSeq++;
    this.stopDragWatch?.();
    this.stopDragWatch = undefined;
    if (this.draggingPath !== undefined) {
      this.draggingPath = undefined;
      this.emit();
    }
  }

  async start(): Promise<void> {
    if (!this.client) {
      this.unavailable = true;
      this.loaded = true;
      return this.emit();
    }
    let info: RootResponse;
    try {
      info = await this.client.call<RootResponse>(FilesOps.root, {});
    } catch (error) {
      this.loaded = true;
      return this.fail(userMessage(error, SENTENCES));
    }
    this.loaded = true;
    this.homeDir = info.home;
    const isRemote = Boolean(info.remote);
    if (!isRemote) void this.fetchRecentFolders();
    if (!info.folder) {
      this.root = undefined;
      this.emit();
      return;
    }
    const epoch = ++this.rootEpoch;
    this.root = {
      folder: info.folder,
      name: info.name || baseName(info.folder) || "/",
      ...(isRemote ? { remote: true } : {}),
      ...(info.initialFile ? { initialFile: info.initialFile } : {}),
    };
    this.history = [{ folder: info.folder, file: null }];
    this.historyIndex = 0;
    this.recents = readStoredRecents(this.root.folder);
    this.emit();
    void this.fetchGitStatus();
    await this.list("");
    if (this.rootEpoch !== epoch) return;
    if (this.root.initialFile) this.openFile(this.root.initialFile);
  }

  async chooseFolder(): Promise<boolean> {
    if (!this.client || this.root?.remote) return false;
    const seq = ++this.folderSwitchSeq;
    this.notice = undefined;
    try {
      const result = await this.client.call<ChooseFolderResult>(FilesOps.chooseFolder, {});
      if (this.folderSwitchSeq !== seq || result.cancelled || !result.folder) return false;
      await this.switchToRoot(result.folder, result.name || baseName(result.folder) || "/", { pushHistory: true });
      return true;
    } catch (error) {
      if (this.folderSwitchSeq !== seq) return false;
      this.notice = userMessage(error, SENTENCES);
      this.emit();
      return false;
    }
  }

  async openFolder(
    path: string,
    { pushHistory = true, openFileAfter }: { pushHistory?: boolean; openFileAfter?: string | null } = {},
  ): Promise<boolean> {
    if (!this.client || !path || this.root?.remote) return false;
    const seq = ++this.folderSwitchSeq;
    this.notice = undefined;
    try {
      const result = await this.client.call<RootInfo>(FilesOps.openFolder, { path });
      if (this.folderSwitchSeq !== seq) return false;
      await this.switchToRoot(result.folder, result.name || baseName(result.folder) || "/", {
        pushHistory,
        openFileAfter,
      });
      return true;
    } catch (error) {
      if (this.folderSwitchSeq !== seq) return false;
      this.notice = userMessage(error, SENTENCES);
      this.emit();
      return false;
    }
  }

  startDrag(path: string): void {
    if (!this.client) return;
    void this.runNativeDrag(path, { path });
  }

  startDragFolder(folderPath: string): void {
    if (!this.client || !folderPath) return;
    void this.runNativeDrag(folderPath, { folderPath });
  }

  private async runNativeDrag(label: string, params: { path?: string; folderPath?: string }): Promise<void> {
    if (!this.client || this.root?.remote) return;
    const seq = ++this.dragSeq;
    this.stopDragWatch?.();
    this.stopDragWatch = undefined;
    if (typeof document !== "undefined" && document.activeElement instanceof HTMLElement) {
      // focus-route: clear row focus-within before starting a person-initiated native drag
      document.activeElement.blur();
    }
    this.draggingPath = label;
    this.emit();
    const endDrag = () => {
      if (this.dragSeq !== seq) return;
      this.stopDragWatch?.();
      this.stopDragWatch = undefined;
      if (this.draggingPath === undefined) return;
      this.draggingPath = undefined;
      this.emit();
    };
    if (typeof window !== "undefined") {
      const onMove = (event: PointerEvent) => {
        if ((event.buttons & 1) === 0) endDrag();
      };
      const onKey = (event: KeyboardEvent) => {
        if (
          event.key !== "Escape" ||
          event.defaultPrevented ||
          event.isComposing ||
          event.keyCode === 229 ||
          event.metaKey ||
          event.ctrlKey ||
          event.altKey ||
          event.shiftKey
        )
          return;
        endDrag();
      };
      let stopVisibility: (() => void) | undefined;
      const cleanup = () => {
        stopVisibility?.();
        stopVisibility = undefined;
        window.removeEventListener("pointerup", endDrag, true);
        window.removeEventListener("pointercancel", endDrag, true);
        window.removeEventListener("pointerdown", endDrag, true);
        window.removeEventListener("pointermove", onMove, true);
        window.removeEventListener("keydown", onKey, true);
        window.removeEventListener("blur", endDrag);
      };
      this.stopDragWatch = cleanup;
      if (typeof document !== "undefined" && typeof document.addEventListener === "function") {
        stopVisibility = onPageVisibilityChange((hidden) => {
          if (hidden) endDrag();
        }, document);
      }
      window.addEventListener("pointerup", endDrag, true);
      window.addEventListener("pointercancel", endDrag, true);
      window.addEventListener("pointerdown", endDrag, true);
      window.addEventListener("pointermove", onMove, { capture: true, passive: true });
      window.addEventListener("keydown", onKey, true);
      window.addEventListener("blur", endDrag);
    }
    try {
      const res = await this.client.call<{ awaited?: boolean } | null>(FilesOps.startDrag, params);
      if (res && typeof res === "object" && res.awaited) endDrag();
    } catch {
      endDrag();
    }
  }

  private async switchToRoot(
    folder: string,
    name: string,
    { pushHistory = true, openFileAfter }: { pushHistory?: boolean; openFileAfter?: string | null } = {},
  ): Promise<void> {
    const epoch = ++this.rootEpoch;
    this.root = { folder, name };
    this.failed = undefined;
    this.notice = undefined;
    this.requests.clear();
    this.folders = new Map();
    this.expanded = new Set();
    this.selected = undefined;
    this.readSeq++;
    this.activeFile = null;
    this.drafts.clear();
    this.pendingSaves.clear();
    this.pendingReadSaves = null;
    if (pushHistory) this.pushHistoryEntry(folder, null);
    this.prefetchedSearch = false;
    this.gitStatuses = {};
    this.gitVersion++;
    this.recents = readStoredRecents(folder);
    this.emit();
    void this.fetchGitStatus();
    void this.fetchRecentFolders();
    await this.list("");
    if (this.rootEpoch !== epoch) return;
    if (openFileAfter) this.openFile(openFileAfter, { pushHistory: false });
  }

  private async fetchRecentFolders(): Promise<void> {
    if (!this.client) return;
    try {
      const result = await this.client.call<RecentFoldersResult>(FilesOps.recentFolders, {});
      if (result.home) this.homeDir = result.home;
      this.recentFolders = Array.isArray(result.items) ? result.items : [];
      this.emit();
    } catch {
      // Best-effort: older hosts without recentFolders simply omit the list.
    }
  }

  async refresh(): Promise<void> {
    const folders: string[] = [];
    if (!this.expanded.has("")) folders.push("");
    for (const folder of this.expanded) folders.push(folder);
    folders.sort();
    void this.fetchGitStatus();
    const pending: Array<Promise<void>> = [];
    for (let i = 0; i < folders.length; i += 1) pending.push(this.list(folders[i]!));
    await Promise.all(pending);
  }

  /** Lazily loads top-level folders once when the user searches, prioritizing visible directories over dotfiles. */
  prefetchForSearch(): void {
    if (this.prefetchedSearch) return;
    this.prefetchedSearch = true;
    const rootEntries = this.folders.get("")?.entries;
    if (!rootEntries || rootEntries.length === 0) return;
    const PREFETCH_LIMIT = 24;
    let remaining = PREFETCH_LIMIT;
    const hiddenDirs: string[] = [];
    for (let i = 0; i < rootEntries.length; i += 1) {
      const entry = rootEntries[i]!;
      if (entry.kind !== "directory") continue;
      if (entry.name.charCodeAt(0) === 46) {
        if (hiddenDirs.length < PREFETCH_LIMIT) hiddenDirs.push(entry.name);
        continue;
      }
      if (!this.folders.get(entry.name)?.entries) void this.list(entry.name);
      remaining -= 1;
      if (remaining === 0) return;
    }
    for (let i = 0; i < hiddenDirs.length && remaining > 0; i += 1) {
      const name = hiddenDirs[i]!;
      if (!this.folders.get(name)?.entries) void this.list(name);
      remaining -= 1;
    }
  }

  private readonly entryNameLowerCache = new WeakMap<readonly FileEntry[], string[]>();

  private lowerNamesFor(entries: readonly FileEntry[]): string[] {
    let cached = this.entryNameLowerCache.get(entries);
    if (cached && cached.length === entries.length) return cached;
    cached = entries.map((entry) => entry.name.toLowerCase());
    this.entryNameLowerCache.set(entries, cached);
    return cached;
  }

  searchEntries(query: string): SearchHit[] {
    const q = query.trim().toLowerCase();
    if (!q) return [];
    const wantsHidden = q.charCodeAt(0) === 46;
    const qHasSlash = q.includes("/");
    type ScoredHit = {
      entry: FileEntry;
      folder: string;
      path: string;
      rank: number;
      hidden: number;
      depth: number;
    };
    const compareScored = (a: ScoredHit, b: ScoredHit): number =>
      a.hidden - b.hidden ||
      a.rank - b.rank ||
      a.depth - b.depth ||
      a.entry.name.length - b.entry.name.length ||
      a.path.localeCompare(b.path);
    const LIMIT = 40;
    // Bounded max-heap (root = worst of current top-40): rejects candidates strictly worse on the
    // 4 scalar keys before allocating joinPath() or a wrapper object, and sorts only <= 40 winners.
    const heap: ScoredHit[] = [];
    for (const [folder, state] of this.folders.entries()) {
      const entries = state.entries;
      if (!entries || entries.length === 0) continue;
      const meta = folderSearchMeta(folder);
      const folderLower = meta.lower;
      const folderHidden = meta.hidden;
      const folderHasQ = folderLower.length > 0 && folderLower.includes(q);
      const folderPrefixLower = meta.prefixLower;
      const depth = meta.depth;
      const lowerNames = this.lowerNamesFor(entries);
      for (let i = 0; i < entries.length; i += 1) {
        const entry = entries[i]!;
        const nameLower = lowerNames[i]!;
        const isHidden = folderHidden || entry.name.charCodeAt(0) === 46 || entry.name.includes("/.");
        if (isHidden && !wantsHidden && !nameLower.startsWith(q)) continue;
        let idx = -1;
        if (folderHasQ) {
          idx = nameLower.indexOf(q);
        } else if (!qHasSlash) {
          idx = nameLower.indexOf(q);
          if (idx < 0) continue;
        } else {
          const pathLower = folderPrefixLower ? `${folderPrefixLower}${nameLower}` : nameLower;
          if (!pathLower.includes(q)) continue;
          idx = nameLower.indexOf(q);
        }
        let rank = 4;
        if (idx === 0) {
          rank = nameLower.length === q.length ? 0 : 1;
        } else if (idx > 0) {
          const prev = nameLower.charCodeAt(idx - 1);
          rank = prev === 45 || prev === 95 || prev === 46 || prev === 32 ? 2 : 3;
        }
        const hidden = isHidden ? 1 : 0;
        if (heap.length === LIMIT) {
          const worst = heap[0]!;
          const scalarCmp =
            hidden - worst.hidden ||
            rank - worst.rank ||
            depth - worst.depth ||
            entry.name.length - worst.entry.name.length;
          if (scalarCmp > 0) continue;
          const path = joinPath(folder, entry.name);
          if (scalarCmp === 0 && path.localeCompare(worst.path) >= 0) continue;
          heap[0] = { entry, folder, path, rank, hidden, depth };
          let pos = 0;
          while (true) {
            const left = (pos << 1) + 1;
            if (left >= LIMIT) break;
            const right = left + 1;
            const child = right < LIMIT && compareScored(heap[right]!, heap[left]!) > 0 ? right : left;
            if (compareScored(heap[child]!, heap[pos]!) <= 0) break;
            const tmp = heap[pos]!;
            heap[pos] = heap[child]!;
            heap[child] = tmp;
            pos = child;
          }
        } else {
          const item: ScoredHit = { entry, folder, path: joinPath(folder, entry.name), rank, hidden, depth };
          let pos = heap.length;
          heap.push(item);
          while (pos > 0) {
            const parent = (pos - 1) >> 1;
            if (compareScored(heap[pos]!, heap[parent]!) <= 0) break;
            heap[pos] = heap[parent]!;
            heap[parent] = item;
            pos = parent;
          }
        }
      }
    }
    if (heap.length > 1) heap.sort(compareScored);
    const out: SearchHit[] = [];
    for (let i = 0; i < heap.length; i += 1) {
      const item = heap[i]!;
      const git = item.entry.git ?? this.gitBadgeFor(item.path);
      out.push({
        path: item.path,
        name: item.entry.name,
        folder: item.folder,
        kind: item.entry.kind,
        ...(git ? { git } : {}),
      });
    }
    return out;
  }

  select(path: string | undefined): void {
    if (this.selected === path) return;
    this.setSelection(path);
    this.emit();
  }

  openFile(path: string, { pushHistory = true }: { pushHistory?: boolean } = {}): void {
    const clean = path.replace(/^\/+/, "");
    if (!clean) return;
    if (this.activeFile?.path === clean && !this.activeFile.error) {
      this.setSelection(clean);
      this.emit();
      return;
    }
    this.stashActiveDraft();
    this.setSelection(clean);
    this.expandAncestors(clean);
    if (pushHistory && this.root) this.pushHistoryEntry(this.root.folder, clean);
    this.recordRecent(clean);
    this.emit();
    void this.readFile(clean, baseName(clean));
  }

  goHome({ pushHistory = true }: { pushHistory?: boolean } = {}): void {
    this.stashActiveDraft();
    this.readSeq++;
    this.pendingReadSaves = null;
    this.activeFile = null;
    if (pushHistory && this.root) this.pushHistoryEntry(this.root.folder, null);
    this.emit();
  }

  goBack(): void {
    if (this.historyIndex <= 0) return;
    const prevIndex = this.historyIndex;
    const nextIndex = prevIndex - 1;
    const target = this.history[nextIndex];
    if (!target) return;
    this.historyIndex = nextIndex;
    if (this.root && target.folder !== this.root.folder) {
      this.emit();
      void this.openFolder(target.folder, { pushHistory: false, openFileAfter: target.file }).then((ok) => {
        if (!ok && this.historyIndex === nextIndex) {
          this.historyIndex = prevIndex;
          this.emit();
        }
      });
    } else if (target.file === null) {
      this.goHome({ pushHistory: false });
    } else {
      this.openFile(target.file, { pushHistory: false });
    }
  }

  goForward(): void {
    if (this.historyIndex >= this.history.length - 1) return;
    const prevIndex = this.historyIndex;
    const nextIndex = prevIndex + 1;
    const target = this.history[nextIndex];
    if (!target) return;
    this.historyIndex = nextIndex;
    if (this.root && target.folder !== this.root.folder) {
      this.emit();
      void this.openFolder(target.folder, { pushHistory: false, openFileAfter: target.file }).then((ok) => {
        if (!ok && this.historyIndex === nextIndex) {
          this.historyIndex = prevIndex;
          this.emit();
        }
      });
    } else if (target.file === null) {
      this.goHome({ pushHistory: false });
    } else {
      this.openFile(target.file, { pushHistory: false });
    }
  }

  async createFile(folder: string, rawName: string): Promise<boolean> {
    const name = rawName.trim().replace(/^\/+|\/+$/g, "");
    if (!name || name === "." || name === ".." || name.includes("/") || !this.client) return false;
    const epoch = this.rootEpoch;
    const targetPath = joinPath(folder, name);
    this.notice = undefined;
    try {
      await this.client.call<FileSaveResult>(FilesOps.save, {
        path: targetPath,
        text: "",
      });
      if (this.rootEpoch !== epoch) return false;
      if (folder) this.expanded.add(folder);
      await this.list(folder);
      if (this.rootEpoch !== epoch) return false;
      void this.fetchGitStatus();
      this.openFile(targetPath);
      return true;
    } catch (error) {
      if (this.rootEpoch !== epoch) return false;
      this.notice = userMessage(error, SENTENCES);
      this.emit();
      return false;
    }
  }

  async createFolder(folder: string, rawName: string): Promise<boolean> {
    const name = rawName.trim().replace(/^\/+|\/+$/g, "");
    if (!name || name === "." || name === ".." || name.includes("/") || !this.client || this.root?.remote) return false;
    const epoch = this.rootEpoch;
    const targetPath = joinPath(folder, name);
    this.notice = undefined;
    try {
      await this.client.call(FilesOps.mkdir, { path: targetPath });
      if (this.rootEpoch !== epoch) return false;
      if (folder) this.expanded.add(folder);
      this.expanded.add(targetPath);
      await this.list(folder);
      if (this.rootEpoch !== epoch) return false;
      this.setSelection(targetPath);
      this.emit();
      void this.fetchGitStatus();
      return true;
    } catch (error) {
      if (this.rootEpoch !== epoch) return false;
      this.notice = userMessage(error, SENTENCES);
      this.emit();
      return false;
    }
  }

  setMarkdownMode(mdMode: MarkdownViewMode): void {
    if (this.mdMode === mdMode) return;
    this.mdMode = mdMode;
    this.emit();
  }

  setDraft(text: string): void {
    if (!this.activeFile || this.activeFile.readOnly) return;
    const dirty = text !== this.activeFile.savedText;
    if (this.activeFile.text === text && this.activeFile.dirty === dirty) return;
    // An explicit edit back to the displayed disk text supersedes any hidden draft.
    if (!dirty) this.drafts.delete(this.activeFile.path);
    this.activeFile = { ...this.activeFile, text, dirty, error: undefined };
    this.emit();
  }

  private hasPendingSave(path: string, baseHash: string): boolean {
    for (const request of this.pendingSaves) {
      if (request.path === path && request.baseHash === baseHash) return true;
    }
    return false;
  }

  async saveActive(): Promise<void> {
    const file = this.activeFile;
    if (!file || !this.client || file.readOnly || file.saving || !file.dirty) return;
    const epoch = this.rootEpoch;
    const targetPath = file.path;
    const textToSave = file.text;
    const baseHash = file.hash;
    const request = { path: targetPath, text: textToSave, baseHash };
    this.pendingSaves.add(request);
    this.activeFile = { ...file, saving: true, error: undefined };
    this.emit();
    try {
      const saved = await this.client.call<FileSaveResult>(FilesOps.save, request);
      if (this.rootEpoch !== epoch) return;
      const active = this.activeFile;
      if (active?.path === targetPath && !active.loading && active.hash === baseHash) {
        const stillDirty = active.text !== textToSave;
        if (!stillDirty) this.drafts.delete(targetPath);
        else if (this.drafts.get(targetPath)?.baseHash === baseHash) {
          this.drafts.set(targetPath, { text: active.text, baseHash: saved.hash });
        }
        this.notice = undefined;
        this.activeFile = {
          ...active,
          hash: saved.hash,
          savedText: textToSave,
          saving: false,
          dirty: stillDirty,
          error: undefined,
        };
        this.emit();
        void this.fetchGitStatus();
        return;
      }
      // The user switched files while this save was in flight: drop the stashed draft if it
      // matches what just saved, or rebase any post-save edits onto the new on-disk hash.
      const stashed = this.drafts.get(targetPath);
      if (stashed && stashed.baseHash === baseHash) {
        if (stashed.text === textToSave) {
          this.drafts.delete(targetPath);
        } else {
          this.drafts.set(targetPath, { text: stashed.text, baseHash: saved.hash });
          // If a reopen read already landed with the new saved hash before this reply arrived,
          // it skipped the un-rebased draft; restore the post-save edits onto the clean view.
          if (
            this.activeFile?.path === targetPath &&
            !this.activeFile.loading &&
            !this.activeFile.readOnly &&
            !this.activeFile.saving &&
            this.activeFile.hash === saved.hash &&
            !this.activeFile.dirty
          ) {
            this.activeFile = {
              ...this.activeFile,
              text: stashed.text,
              loadSeq: ++this.editorReloadSeq,
              dirty: true,
            };
            this.emit();
          }
        }
      }
      // If a read for this same file is already in flight, it may return pre-save disk contents
      // after this rebase; record the hash transition for that read so it upgrades instead of
      // discarding the rebased draft.
      if (this.activeFile?.path === targetPath && this.activeFile.loading) {
        const entry = { path: targetPath, baseHash, hash: saved.hash, text: textToSave };
        if (this.pendingReadSaves?.readSeq === this.readSeq) {
          this.pendingReadSaves.entries.push(entry);
        } else {
          this.pendingReadSaves = { readSeq: this.readSeq, entries: [entry] };
        }
      }
      void this.fetchGitStatus();
    } catch (error) {
      if (this.rootEpoch !== epoch) return;
      this.notice = userMessage(error, SENTENCES);
      const active = this.activeFile;
      if (active?.path === targetPath && active.saving && active.hash === baseHash) {
        this.activeFile = { ...active, saving: false };
      }
      this.emit();
    } finally {
      this.pendingSaves.delete(request);
    }
  }

  toggle(path: string): void {
    if (this.expanded.has(path)) this.collapse(path);
    else this.expand(path);
  }

  expand(path: string): void {
    if (!path) return;
    if (!this.expanded.has(path)) {
      this.expanded.add(path);
      this.emit();
    }
    if (!this.folders.get(path)?.entries) void this.list(path);
  }

  collapse(path: string): void {
    if (!this.expanded.delete(path)) return;
    if (this.selected?.startsWith(`${path}/`)) this.setSelection(path);
    this.emit();
  }

  /** Opens a file in its own dedicated cmux editor/markdown tab. */
  async open(path: string): Promise<void> {
    const epoch = this.selectionEpoch;
    const attempt = ++this.openAttempt;
    this.notice = undefined;
    this.emit();
    try {
      await this.client?.call(FilesOps.open, { path });
    } catch (error) {
      if (this.selectionEpoch !== epoch || this.openAttempt !== attempt) return;
      this.notice = userMessage(error, SENTENCES);
      this.emit();
    }
  }

  async copy(text: string): Promise<void> {
    const attempt = ++this.copyAttempt;
    const epoch = this.selectionEpoch;
    const opened = this.openAttempt;
    try {
      if (!this.writeClipboard) throw new Error("no page clipboard");
      await this.writeClipboard(text);
    } catch {
      try {
        await this.client?.call(CLIPBOARD_WRITE, { text });
      } catch (error) {
        if (attempt !== this.copyAttempt || epoch !== this.selectionEpoch || opened !== this.openAttempt) return;
        this.notice = userMessage(error, SENTENCES);
        this.emit();
      }
    }
  }

  absolutePath(path: string): string | undefined {
    return this.root ? (path ? `${this.root.folder}/${path}` : this.root.folder) : undefined;
  }

  showNotice(message: string): void {
    this.notice = message;
    this.emit();
  }

  clearNotice(): void {
    if (!this.notice) return;
    this.notice = undefined;
    this.emit();
  }

  private pushHistoryEntry(folder: string, file: string | null): void {
    const cur = this.history[this.historyIndex];
    if (cur && cur.folder === folder && cur.file === file) return;
    const end = this.historyIndex + 1;
    const start = Math.max(0, end + 1 - MAX_HISTORY);
    const next: Array<{ folder: string; file: string | null }> = [];
    for (let i = start; i < end; i += 1) next.push(this.history[i]!);
    next.push({ folder, file });
    this.history = next;
    this.historyIndex = next.length - 1;
  }

  private expandAncestors(filePath: string): void {
    let cur = "";
    let prevSeg: string | undefined;
    let pos = 0;
    const len = filePath.length;
    while (pos < len) {
      const slash = filePath.indexOf("/", pos);
      const end = slash < 0 ? len : slash;
      if (end > pos) {
        const seg = filePath.slice(pos, end);
        if (prevSeg !== undefined) {
          cur = cur ? `${cur}/${prevSeg}` : prevSeg;
          this.expanded.add(cur);
          if (!this.folders.get(cur)?.entries) void this.list(cur);
        }
        prevSeg = seg;
      }
      if (slash < 0) break;
      pos = slash + 1;
    }
  }

  private recordRecent(path: string): void {
    const next: string[] = [path];
    for (let i = 0; i < this.recents.length && next.length < MAX_RECENTS; i += 1) {
      const item = this.recents[i]!;
      if (item !== path) next.push(item);
    }
    this.recents = next;
    if (this.root) writeStoredRecents(this.root.folder, this.recents);
  }

  private stashActiveDraft(): void {
    const file = this.activeFile;
    if (!file || file.loading || file.readOnly) return;
    if (!file.dirty) {
      let undoneDuringSave = false;
      for (const pending of this.pendingSaves) {
        if (pending.path !== file.path) continue;
        if (file.hash === pending.baseHash) {
          // Undo returned to the old disk text. It becomes a draft if the write succeeds.
          undoneDuringSave = true;
        } else if (file.text === pending.text && this.drafts.get(file.path)?.baseHash === pending.baseHash) {
          // A reopen saw the write before its reply. Keep the hidden draft for that reply to rebase.
          return;
        }
      }
      if (!undoneDuringSave) {
        this.drafts.delete(file.path);
        return;
      }
    }
    this.drafts.delete(file.path);
    this.drafts.set(file.path, { text: file.text, baseHash: file.hash });
    while (this.drafts.size > MAX_DRAFTS) {
      const oldest = this.drafts.keys().next().value;
      if (oldest === undefined) break;
      this.drafts.delete(oldest);
    }
  }

  private consumePendingReadSaves(seq: number) {
    const pending = this.pendingReadSaves;
    if (!pending || pending.readSeq !== seq) return undefined;
    this.pendingReadSaves = null;
    return pending.entries;
  }

  private async readFile(path: string, name: string): Promise<void> {
    if (!this.client) return;
    const seq = ++this.readSeq;
    const loadSeq = ++this.editorReloadSeq;
    this.pendingReadSaves = null;
    this.activeFile = {
      path,
      name,
      text: "",
      savedText: "",
      hash: "",
      navSeq: seq,
      loadSeq,
      size: 0,
      binary: false,
      readOnly: true,
      loading: true,
      saving: false,
      dirty: false,
    };
    this.emit();
    try {
      const result = await this.client.call<FileReadResult>(FilesOps.read, { path });
      if (this.readSeq !== seq) return;
      const resolvedPath = result.path || path;
      const completedSaves = this.consumePendingReadSaves(seq);
      let effectiveText = result.text;
      let effectiveHash = result.hash;
      if (completedSaves && !result.binary && !result.readOnly) {
        for (const save of completedSaves) {
          if (save.path === resolvedPath && save.baseHash === effectiveHash) {
            effectiveHash = save.hash;
            effectiveText = save.text;
          }
        }
      }
      const stashed = !result.binary && !result.readOnly ? this.drafts.get(resolvedPath) : undefined;
      const restored = stashed && stashed.baseHash === effectiveHash ? stashed.text : undefined;
      this.activeFile = {
        path: resolvedPath,
        name: result.name || name,
        text: restored ?? effectiveText,
        savedText: effectiveText,
        hash: effectiveHash,
        navSeq: seq,
        loadSeq,
        size: result.size,
        binary: result.binary,
        readOnly: result.readOnly,
        ...(result.readOnlyReason ? { readOnlyReason: result.readOnlyReason } : {}),
        ...(result.dataUrl ? { dataUrl: result.dataUrl } : {}),
        loading: false,
        // A reopened draft shares the pending write until a read sees a different disk version.
        saving: this.hasPendingSave(resolvedPath, effectiveHash),
        dirty: restored !== undefined && restored !== effectiveText,
      };
      this.emit();
    } catch (error) {
      if (this.readSeq !== seq) return;
      this.consumePendingReadSaves(seq);
      this.activeFile = {
        path,
        name,
        text: "",
        savedText: "",
        hash: "",
        navSeq: seq,
        loadSeq,
        size: 0,
        binary: false,
        readOnly: true,
        loading: false,
        saving: false,
        dirty: false,
        error: userMessage(error, SENTENCES),
      };
      this.emit();
    }
  }

  private async list(path: string): Promise<void> {
    if (!this.client) return;
    const request = ++this.lastRequest;
    this.requests.set(path, request);
    this.setFolder(path, { loading: true, failed: undefined });
    try {
      const listing = await this.client.call<Listing>(FilesOps.list, { path });
      if (this.requests.get(path) !== request) return;
      if (!listing.truncated) this.forgetGone(path, listing.entries);
      this.setFolder(path, { entries: listing.entries, truncated: listing.truncated, loading: false });
    } catch (error) {
      if (this.requests.get(path) !== request) return;
      const failed = userMessage(error, SENTENCES);
      this.setFolder(path, { loading: false, failed });
    }
  }

  private forgetGone(folder: string, entries: FileEntry[]): void {
    const present = new Set<string>();
    const kept = new Set<string>();
    for (let i = 0; i < entries.length; i += 1) {
      const entry = entries[i]!;
      const full = joinPath(folder, entry.name);
      present.add(full);
      if (entry.kind === "directory") kept.add(full);
    }
    const gone: string[] = [];
    const checkGone = (path: string) => {
      if (path !== folder && parentPath(path) === folder && !kept.has(path)) gone.push(path);
    };
    for (const path of this.expanded) checkGone(path);
    for (const path of this.folders.keys()) {
      if (!this.expanded.has(path)) checkGone(path);
    }
    const selectedGone =
      this.selected !== undefined && parentPath(this.selected) === folder && !present.has(this.selected);
    if (gone.length === 0 && !selectedGone) return;
    const isDescendant = (path: string, allowEqual: boolean): boolean => {
      for (let i = 0; i < gone.length; i += 1) {
        const top = gone[i]!;
        if (allowEqual && path === top) return true;
        if (path.length > top.length && path.charCodeAt(top.length) === 47 && path.startsWith(top)) return true;
      }
      return false;
    };
    const nextFolders = new Map(this.folders);
    for (const path of this.expanded) {
      if (isDescendant(path, true)) {
        this.expanded.delete(path);
        nextFolders.delete(path);
        this.requests.delete(path);
      }
    }
    for (const path of nextFolders.keys()) {
      if (isDescendant(path, true)) {
        nextFolders.delete(path);
        this.requests.delete(path);
      }
    }
    this.folders = nextFolders;
    if (this.selected !== undefined && (selectedGone || isDescendant(this.selected, false)))
      this.setSelection(folder || undefined);
  }

  private setSelection(path: string | undefined): void {
    if (this.selected === path) return;
    this.selected = path;
    this.selectionEpoch++;
    this.notice = undefined;
  }

  private setFolder(path: string, patch: Partial<FolderState>): void {
    const state = this.folders.get(path) ?? { loading: false };
    this.folders = new Map(this.folders).set(path, { ...state, ...patch });
    this.emit();
  }

  private fail(message: string): void {
    this.failed = message;
    this.emit();
  }

  private async fetchGitStatus(): Promise<void> {
    if (!this.client) return;
    const epoch = ++this.gitStatusEpoch;
    try {
      const result = await this.client.call<GitStatusResult>(FilesOps.gitStatus, {});
      if (this.gitStatusEpoch !== epoch) return;
      this.gitStatuses = result?.statuses ?? {};
      this.gitVersion++;
      this.emit();
    } catch {
      // Best-effort: older hosts or non-git folders simply omit git badges.
    }
  }

  private gitBadgeFor(path: string): GitBadge | undefined {
    const direct = this.gitStatuses[path];
    if (direct) return direct;
    let cur = parentPath(path);
    while (cur) {
      if (this.gitStatuses[cur] === "U") return "U";
      cur = parentPath(cur);
    }
    return undefined;
  }

  private rows(): Row[] {
    const rows: Row[] = [];
    const walk = (folder: string, depth: number) => {
      const entries = this.folders.get(folder)?.entries;
      if (!entries || entries.length === 0) return;
      for (let i = 0; i < entries.length; i += 1) {
        const entry = entries[i]!;
        const path = joinPath(folder, entry.name);
        const expanded = entry.kind === "directory" && this.expanded.has(path);
        const git = entry.git ?? this.gitBadgeFor(path);
        rows.push({
          path,
          name: entry.name,
          kind: entry.kind,
          depth,
          expanded,
          ...(git ? { git } : {}),
        });
        if (expanded) walk(path, depth + 1);
      }
    };
    walk("", 0);
    return rows;
  }

  private emit(): void {
    const previous = this.snapshot;
    const same =
      previous.folders === this.folders &&
      sameSet(previous.expanded, this.expanded) &&
      this.lastGitVersion === this.gitVersion;
    this.lastGitVersion = this.gitVersion;
    this.snapshot = {
      loaded: this.loaded,
      rootEpoch: this.rootEpoch,
      root: this.root,
      homeDir: this.homeDir,
      recentFolders: this.recentFolders,
      draggingPath: this.draggingPath,
      failed: this.failed,
      unavailable: this.unavailable,
      notice: this.notice,
      rows: same ? previous.rows : this.rows(),
      folders: this.folders,
      expanded: same ? previous.expanded : new Set(this.expanded),
      selected: this.selected,
      activeFile: this.activeFile,
      mdMode: this.mdMode,
      recents: this.recents,
      canGoBack: this.historyIndex > 0,
      canGoForward: this.historyIndex < this.history.length - 1,
    };
    for (const listener of this.listeners) listener();
  }
}
