// The Bookmarks page's state owner on the page side: the profile, the tree, the shown folder, the
// search, the selection and the editor. The tree is a projection of the daemon's store
// (`cmux.bookmarks.*`); the page keeps no optimistic copy: every change is one
// `cmux.bookmarks.apply` from the person's click or key, then a re-list. React reads it through
// `useSyncExternalStore`.
import { isPageError, type PageClient } from "../shared/pageClient";
import { userMessage } from "../shared/userMessage";
import { LINK_CLOSED, subscribePageStreams } from "../shared/pageStreams";
import {
  buildTree,
  childrenOf,
  deleteOps,
  dropInto,
  dropOnRow,
  editorOps,
  editState,
  iconKey,
  isRoot,
  moveOps,
  rangeSelection,
  type EditorState,
  type RootTitles,
  type Tree,
} from "./model";
import {
  ACTION_RUN,
  BookmarkActions,
  BookmarkOps,
  CLIPBOARD_WRITE,
  HostOps,
  type Bookmark,
  type BookmarkOp,
  type ChangedEvent,
  type Disposition,
  type HostChangedEvent,
  type IconsResult,
  type ListResult,
  type RefusalExtra,
  type SearchResult,
  type StateResult,
} from "./types";
import type { LinkClick } from "../shared/linkClick";

export type Connection = "connecting" | "connected" | "disconnected";

export interface Notice {
  kind: "failed";
  message: string;
  code?: string;
}

/** The open editor: its fields, and a refusal said inline. */
export interface OpenEditor extends EditorState {
  error?: { kind: "invalidURL" } | { kind: "refused"; message: string };
}

export interface RowIcon {
  src: string;
  /** A template symbol: drawn in the row's text color. */
  mask: boolean;
}

export interface BookmarksSnapshot {
  connection: Connection;
  /** True until the first listing arrives. */
  loading: boolean;
  profile: string;
  titles: RootTitles;
  canSetFolderIcons: boolean;
  revision: number;
  tree: Tree;
  /** The folder the list shows when there is no search. */
  folder: string;
  text: string;
  /** The search's rows; null when the field is empty. */
  results: Bookmark[] | null;
  /** What the list shows: the search's rows, else the folder's children. */
  rows: readonly Bookmark[];
  /** The selected ids, in the order they were picked. */
  selection: readonly string[];
  /** The row Up/Down moves from. */
  focus?: string;
  /** The row Shift-click and Shift-Up/Down extend from. */
  anchor?: string;
  /** Collapsed folders of the left tree. */
  collapsed: ReadonlySet<string>;
  /** Favicons and folder icons by `iconKey`; null for a row the host has no icon for (yet). */
  icons: Readonly<Record<string, RowIcon | null>>;
  editor?: OpenEditor;
  notice?: Notice;
}

export interface BookmarksStoreOptions {
  newKey?: () => string;
  /** The default name of a new folder (`folder.new`). */
  newFolderTitle?: string;
  /** A reveal asked before the tree arrived was shown (the page drops its `#/?reveal=` route). */
  onRevealed?: (id: string) => void;
  /** Said when a selection needs more ops than one apply takes (`page.tooMany`). */
  tooManyMessage?: string;
  /** Said when a change is asked for before the page's profile's bookmarks are listed. */
  notListedMessage?: string;
}

const EMPTY_TREE = buildTree([]);

/** The listing with each node whose fields all match the tree's kept as the tree's object: a list
 * row takes its node as a prop, so a re-read after one change elsewhere re-renders that row only. */
function keepUnchanged(listing: readonly Bookmark[], previous: ReadonlyMap<string, Bookmark>): Bookmark[] {
  const out: Bookmark[] = [];
  for (let i = 0; i < listing.length; i += 1) {
    const node = listing[i]!;
    const kept = previous.get(node.id);
    out.push(kept && sameFields(kept, node) ? kept : node);
  }
  return out;
}

function sameFields(a: Bookmark, b: Bookmark): boolean {
  let countA = 0;
  for (const key in a) {
    if (!Object.prototype.hasOwnProperty.call(a, key)) continue;
    countA += 1;
    if (!Object.prototype.hasOwnProperty.call(b, key) || a[key as keyof Bookmark] !== b[key as keyof Bookmark]) {
      return false;
    }
  }
  let countB = 0;
  for (const key in b) {
    if (Object.prototype.hasOwnProperty.call(b, key)) countB += 1;
  }
  return countA === countB;
}

export class BookmarksStore {
  private snapshot: BookmarksSnapshot;
  private readonly listeners = new Set<() => void>();
  private listenerSnapshot: readonly (() => void)[] | null = null;
  private stateGeneration = 0;
  private generation = 0;
  private searchGeneration = 0;
  private stops: Array<() => void> = [];
  private started = false;
  /** The change subscriptions, from the first ask until one fails or the page stops. */
  private changes?: Promise<void>;
  /** Bumped by `stop()`, so a subscription still in flight can tell it is stale. */
  private epoch = 0;
  /** Icon keys asked for and not answered yet. */
  private readonly asking = new Set<string>();
  /** The editor's last unanswered save (its reply was lost): a retry of the same ops reuses its
   * idempotency key, so the daemon replays it instead of making a second bookmark. */
  private unanswered?: { ops: string; key: string };
  private saving = false;
  /** The editor session whose Save is in flight (its fields hold still until it answers). */
  private savingSession?: number;
  /** Bumped when an editor opens or is cancelled: a Save's reply acts only on the editor it came from. */
  private editorSession = 0;
  /** A `reveal` of a node the tree does not hold yet. */
  private pendingReveal?: string;
  /** The profile whose listing the tree shows: until the page's profile's listing lands, its rows
   * are not that profile's and no change is sent (ids are global; a delete would hit the old one). */
  private listedProfile?: string;

  constructor(
    private readonly client: PageClient | null,
    private readonly options: BookmarksStoreOptions = {},
  ) {
    this.snapshot = {
      connection: client ? "connecting" : "disconnected",
      loading: client !== null,
      profile: "default",
      titles: { bar: "", other: "" },
      canSetFolderIcons: false,
      revision: -1,
      tree: EMPTY_TREE,
      folder: "bar",
      text: "",
      results: null,
      rows: [],
      selection: [],
      collapsed: new Set(),
      icons: {},
    };
  }

  getSnapshot = (): BookmarksSnapshot => this.snapshot;

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    this.listenerSnapshot = null;
    if (this.listeners.size === 1) void this.start();
    return () => {
      if (this.listeners.delete(listener)) this.listenerSnapshot = null;
      if (this.listeners.size === 0) this.stop();
    };
  };

  /** Subscribes to the page streams and the change streams, then loads. Idempotent. */
  async start(): Promise<void> {
    if (!this.client || this.started) return;
    this.started = true;
    try {
      // The link events first: a start whose change subscription fails while the host is gone
      // still hears the link come back and finishes then (`resume`).
      this.stops.push(
        await subscribePageStreams(this.client, { onConnection: (connected) => this.onConnection(connected) }),
      );
      await this.followChanges(this.client);
    } catch (error) {
      this.set({ loading: false, ...failure(error) });
      // Without the link events nothing hears a reconnect: a later start() begins clean.
      if (this.stops.length === 0) this.started = false;
      return;
    }
    if (!this.started) {
      this.stop();
      return;
    }
    await this.reload();
  }

  /** Follows `cmux.bookmarks.changed` and `cmux.bookmarkPage.changed`; one subscription each,
   * however many starts and reconnects ask. */
  private followChanges(client: PageClient): Promise<void> {
    if (this.changes) return this.changes;
    const epoch = this.epoch;
    const subscribing = (async () => {
      const stops = [
        await client.subscribe<ChangedEvent & { resync?: boolean }>(BookmarkOps.changed, (event) => {
          // The relay lost events or reconnected: the tree may have changed in between.
          if (event?.resync) return void this.relist();
          const { profile, revision } = this.snapshot;
          if (event.browser_profile_id === profile && event.bookmarks_revision > revision) void this.relist();
        }),
        await client.subscribe<HostChangedEvent>(HostOps.changed, (event) => {
          if (event?.reason === "icons") this.forgetMissingIcons();
          else void this.reload();
        }),
      ];
      // The page stopped (or stopped and started) while this was in flight: they are not this run's.
      if (epoch !== this.epoch || !this.started) return stops.forEach((stop) => stop());
      this.stops.push(...stops);
    })();
    this.changes = subscribing;
    // A failed subscription is not kept: the next start or reconnect asks again.
    subscribing.catch(() => {
      if (this.changes === subscribing) this.changes = undefined;
    });
    return subscribing;
  }

  stop(): void {
    this.started = false;
    this.epoch += 1;
    this.changes = undefined;
    for (const stop of this.stops) stop();
    this.stops = [];
  }

  private onConnection(connected: boolean): void {
    if (!connected) {
      this.set({ connection: "disconnected", loading: false });
    } else if (this.snapshot.connection === "disconnected") {
      this.set({ connection: "connecting" });
      void this.resume();
    }
  }

  /** The link came back: follow the changes if the start could not, then read the tree. */
  private async resume(): Promise<void> {
    if (!this.client) return;
    try {
      await this.followChanges(this.client);
    } catch (error) {
      this.set({ loading: false, ...failure(error) });
      return;
    }
    await this.reload();
  }

  /** Reads the profile and root titles, then the tree. */
  async reload(): Promise<void> {
    if (!this.client) return;
    const generation = ++this.stateGeneration;
    let state: StateResult;
    try {
      state = await this.client.call<StateResult>(HostOps.state, {});
    } catch (error) {
      if (generation === this.stateGeneration) this.set({ loading: false, ...failure(error) });
      return;
    }
    if (generation !== this.stateGeneration) return;
    const profile = state.browser_profile_id;
    const switched = profile !== this.snapshot.profile;
    // A search of the old profile still in flight is dropped; the re-list searches the new one.
    if (switched) this.searchGeneration += 1;
    this.set({
      profile,
      titles: { bar: state.bar_title, other: state.other_title },
      canSetFolderIcons: state.can_set_folder_icons,
      ...(switched
        ? {
            folder: "bar",
            selection: [],
            focus: undefined,
            editor: undefined,
            revision: -1,
            results: null,
            tree: EMPTY_TREE,
            loading: true,
          }
        : {}),
    });
    await this.relist();
  }

  /** Re-reads the tree of the page's profile (a change, an apply). */
  async relist(): Promise<void> {
    if (!this.client) return;
    const generation = ++this.generation;
    const profile = this.snapshot.profile;
    try {
      const listing = await this.client.call<ListResult>(BookmarkOps.list, { browser_profile_id: profile });
      if (generation !== this.generation || profile !== this.snapshot.profile) return;
      this.listedProfile = profile;
      this.take(listing);
    } catch (error) {
      if (generation !== this.generation) return;
      this.set({ loading: false, ...failure(error) });
    }
  }

  private take(listing: ListResult): void {
    const tree = buildTree(keepUnchanged(listing.bookmarks, this.snapshot.tree.nodes));
    const { folder, selection, focus, anchor } = this.snapshot;
    // A shown folder that went away (deleted elsewhere) falls back to the bar.
    const shown = isRoot(folder) || tree.nodes.has(folder) ? folder : "bar";
    let nextSelection = selection;
    if (selection.length > 0) {
      let dropped = false;
      for (let i = 0; i < selection.length; i += 1) {
        if (!tree.nodes.has(selection[i]!)) {
          dropped = true;
          break;
        }
      }
      if (dropped) {
        const kept: string[] = [];
        for (let i = 0; i < selection.length; i += 1) {
          const id = selection[i]!;
          if (tree.nodes.has(id)) kept.push(id);
        }
        nextSelection = kept;
      }
    }
    this.set({
      connection: "connected",
      loading: false,
      revision: listing.bookmarks_revision,
      tree,
      folder: shown,
      selection: nextSelection,
      focus: focus !== undefined && tree.nodes.has(focus) ? focus : undefined,
      anchor: anchor !== undefined && tree.nodes.has(anchor) ? anchor : undefined,
    });
    const pending = this.pendingReveal;
    if (pending !== undefined && tree.nodes.has(pending)) {
      this.reveal(pending);
      this.options.onRevealed?.(pending);
    } else if (this.snapshot.text.trim()) void this.search(this.snapshot.text);
  }

  // Search. Every keystroke asks the daemon; a reply older than the newest ask is dropped.

  setText(text: string): void {
    if (text === this.snapshot.text) return;
    if (!text.trim()) {
      this.searchGeneration += 1;
      this.set({ text, results: null });
      return;
    }
    this.set({ text });
    void this.search(text);
  }

  private async search(text: string): Promise<void> {
    if (!this.client) return;
    const generation = ++this.searchGeneration;
    const profile = this.snapshot.profile;
    try {
      const reply = await this.client.call<SearchResult>(BookmarkOps.search, { browser_profile_id: profile, text });
      if (generation !== this.searchGeneration || profile !== this.snapshot.profile) return;
      // Each result that did not change keeps the object it had (as the last results or the tree
      // hold it): a relist runs the search again, and a list row takes its node as a prop.
      const prevResults = this.snapshot.results;
      const last = new Map<string, Bookmark>();
      if (prevResults) {
        for (let i = 0; i < prevResults.length; i += 1) {
          const row = prevResults[i]!;
          last.set(row.id, row);
        }
      }
      const nodes = this.snapshot.tree.nodes;
      const results: Bookmark[] = [];
      for (let i = 0; i < reply.bookmarks.length; i += 1) {
        const row = reply.bookmarks[i]!;
        const kept = last.get(row.id) ?? nodes.get(row.id);
        results.push(kept && sameFields(kept, row) ? kept : row);
      }
      this.set({ results });
    } catch (error) {
      if (generation !== this.searchGeneration) return;
      this.set(failure(error));
    }
  }

  /** The `reset` page command. */
  resetQuery(): void {
    this.searchGeneration += 1;
    this.set({ text: "", results: null, editor: undefined });
  }

  // Navigation and selection.

  showFolder(folder: string): void {
    this.searchGeneration += 1;
    this.set({ folder, text: "", results: null, selection: [], focus: undefined, anchor: undefined });
  }

  setCollapsed(folder: string, collapsed: boolean): void {
    if (this.snapshot.collapsed.has(folder) === collapsed) return;
    const next = new Set(this.snapshot.collapsed);
    if (collapsed) next.add(folder);
    else next.delete(folder);
    this.set({ collapsed: next });
  }

  /** A click or arrow: `single` replaces the selection, `toggle` (Cmd-click) flips one, `range`
   * (Shift) selects from the anchor to `id`. */
  select(id: string | undefined, how: "single" | "toggle" | "range" = "single"): void {
    if (id === undefined) {
      this.set({ selection: [], focus: undefined, anchor: undefined });
      return;
    }
    const { selection, anchor, rows } = this.snapshot;
    if (how === "toggle") {
      const next = selection.includes(id) ? selection.filter((other) => other !== id) : [...selection, id];
      this.set({ selection: next, focus: id, anchor: id });
    } else if (how === "range") {
      const base = anchor !== undefined && rows.some((row) => row.id === anchor) ? anchor : id;
      this.set({ selection: rangeSelection(rows, base, id), focus: id, anchor: base });
    } else {
      this.set({ selection: [id], focus: id, anchor: id });
    }
  }

  /** Show in Folder and the `reveal` page command: clear the search, open the folders it sits in
   * (as Finder does), show the node's folder, select it and scroll to it. */
  reveal(id: string): void {
    const { tree, collapsed } = this.snapshot;
    const node = tree.nodes.get(id);
    // Asked before the tree arrived (the page opened to reveal it): shown with the first listing.
    this.pendingReveal = node ? undefined : id;
    if (!node) return;
    // A folder inside a collapsed one is not a line of the left tree: open its folder and every
    // folder above, in the update that selects it, so the tree lists it and scrolls to it.
    let opened: Set<string> | undefined;
    for (let folder: string | undefined = node.parent; folder !== undefined; folder = tree.nodes.get(folder)?.parent) {
      if (!collapsed.has(folder)) continue;
      opened ??= new Set(collapsed);
      opened.delete(folder);
    }
    this.searchGeneration += 1;
    this.set({
      text: "",
      results: null,
      folder: node.parent,
      selection: [id],
      focus: id,
      anchor: id,
      ...(opened ? { collapsed: opened } : {}),
    });
  }

  dismissNotice(): void {
    if (this.snapshot.notice) this.set({ notice: undefined });
  }

  // Opening. Return or a double-click opens a bookmark and enters a folder.

  activate(node: Bookmark): void {
    if (node.kind === "folder") this.showFolder(node.id);
    else void this.open(node, "current");
  }

  async open(node: Bookmark, disposition: Disposition, click?: LinkClick): Promise<void> {
    await this.host(HostOps.open, { bookmark: node.id, ...(node.url ? { url: node.url } : {}), disposition, ...click });
  }

  async openAll(folder: Bookmark): Promise<void> {
    await this.host(HostOps.openAll, { folder: folder.id });
  }

  async copyURL(node: Bookmark): Promise<void> {
    if (node.url) await this.host(CLIPBOARD_WRITE, { text: node.url });
  }

  // The editor.

  /** Where an add goes: the shown folder, or the bar while searching. */
  private addFolder(): string {
    return this.snapshot.text.trim() ? "bar" : this.snapshot.folder;
  }

  startAddBookmark(): void {
    this.unanswered = undefined;
    this.editorSession += 1;
    this.set({
      editor: { mode: { kind: "addBookmark" }, isFolder: false, title: "", url: "", folder: this.addFolder() },
    });
  }

  startAddFolder(): void {
    const title = this.options.newFolderTitle ?? "";
    this.unanswered = undefined;
    this.editorSession += 1;
    this.set({ editor: { mode: { kind: "addFolder" }, isFolder: true, title, url: "", folder: this.addFolder() } });
  }

  startEdit(node: Bookmark): void {
    this.unanswered = undefined;
    this.editorSession += 1;
    this.set({ editor: editState(node) });
  }

  /** A field change. Ignored while this editor's Save is in flight: what was sent is what it shows. */
  setEditor(patch: Partial<Pick<EditorState, "title" | "url" | "folder">>): void {
    const editor = this.snapshot.editor;
    if (editor && this.savingSession !== this.editorSession)
      this.set({ editor: { ...editor, ...patch, error: undefined } });
  }

  cancelEditor(): void {
    this.editorSession += 1;
    if (this.snapshot.editor) this.set({ editor: undefined });
  }

  /** Save (Return): one apply; an invalid URL or a refusal keeps the editor open and says why.
   * A second Save while one is in flight does nothing. */
  async commitEditor(): Promise<boolean> {
    const editor = this.snapshot.editor;
    if (!editor || this.saving) return false;
    const plan = editorOps(this.snapshot.tree, this.snapshot.profile, editor);
    if (!plan.ok) {
      this.set({ editor: { ...editor, error: { kind: "invalidURL" } } });
      return false;
    }
    const session = this.editorSession;
    if (plan.ops.length > 0) {
      const ops = JSON.stringify(plan.ops);
      const key = this.unanswered?.ops === ops ? this.unanswered.key : this.key();
      this.saving = true;
      this.savingSession = session;
      let refusal: Notice | null;
      try {
        refusal = await this.apply(plan.ops, false, key, (lost) => {
          if (session === this.editorSession) this.unanswered = lost ? { ops, key } : undefined;
        });
      } finally {
        this.saving = false;
        this.savingSession = undefined;
      }
      // The editor may have closed (Escape), or another opened, while the apply was in flight:
      // the reply then acts on no editor.
      const still = session === this.editorSession ? this.snapshot.editor : undefined;
      if (refusal) {
        if (still) this.set({ editor: { ...still, error: { kind: "refused", message: refusal.message } } });
        else this.set({ notice: refusal });
        return false;
      }
      if (still) this.set({ editor: undefined });
      return true;
    }
    this.set({ editor: undefined });
    return true;
  }

  // Changes. Each is one apply, called only from the person's click or key.

  async deleteSelection(ids: readonly string[] = this.snapshot.selection): Promise<void> {
    const ops = deleteOps(this.snapshot.tree, ids);
    if (ops.length === 0 || this.tooMany(ops.length)) return;
    const gone = new Set(ids);
    this.set({
      selection: this.snapshot.selection.filter((id) => !gone.has(id)),
      focus: this.snapshot.focus !== undefined && !gone.has(this.snapshot.focus) ? this.snapshot.focus : undefined,
      anchor: this.snapshot.anchor !== undefined && !gone.has(this.snapshot.anchor) ? this.snapshot.anchor : undefined,
    });
    await this.apply(ops);
  }

  /** The dragged rows dropped on a list row: before it, or into it when it is a folder. */
  async dropOnRow(dragged: readonly string[], target: Bookmark): Promise<void> {
    const place = dropOnRow(this.snapshot.tree, dragged, target);
    if (place) await this.move(dragged, place);
  }

  /** The dragged rows dropped on a folder (a tree row, a breadcrumb): at its end. */
  async dropInto(dragged: readonly string[], folder: string): Promise<void> {
    const place = dropInto(this.snapshot.tree, dragged, folder);
    if (place) await this.move(dragged, place);
  }

  private async move(dragged: readonly string[], place: { parent: string; index: number }): Promise<void> {
    const ops = moveOps(this.snapshot.tree, dragged, place);
    if (ops.length > 0 && !this.tooMany(ops.length)) await this.apply(ops);
  }

  /** One apply takes at most `MAX_APPLY_OPS` ops (the daemon's bound): a larger selection is
   * said, not sent. */
  private tooMany(count: number): boolean {
    if (count <= MAX_APPLY_OPS) return false;
    this.set({
      notice: { kind: "failed", message: this.options.tooManyMessage ?? `Select at most ${MAX_APPLY_OPS} items.` },
    });
    return true;
  }

  // Native steps: the app's file panels, its browser import sheet and its icon picker.

  async importFile(): Promise<void> {
    await this.runAction({ action: BookmarkActions.import, args: { profile: this.snapshot.profile } });
  }

  async importFromBrowser(): Promise<void> {
    await this.runAction({ action: BookmarkActions.importFromBrowser, args: { profile: this.snapshot.profile } });
  }

  async exportFile(): Promise<void> {
    await this.runAction({ action: BookmarkActions.export, args: { profile: this.snapshot.profile } });
  }

  async setIcon(folder: Bookmark): Promise<void> {
    await this.runAction({
      action: BookmarkActions.setIcon,
      target: `bookmark:${folder.id}`,
      args: { profile: this.snapshot.profile },
    });
  }

  async clearIcon(folder: Bookmark): Promise<void> {
    await this.runAction({
      action: BookmarkActions.clearIcon,
      target: `bookmark:${folder.id}`,
      args: { profile: this.snapshot.profile },
    });
  }

  // Icons: asked for the rows on screen only, cached by id, favicon and folder icon.

  async requestIcons(nodes: readonly Bookmark[]): Promise<void> {
    if (!this.client || nodes.length === 0) return;
    const currentIcons = this.snapshot.icons;
    const wanted: Bookmark[] = [];
    const keys: string[] = [];
    const ids: string[] = [];
    for (let i = 0; i < nodes.length; i += 1) {
      const node = nodes[i]!;
      const key = iconKey(node);
      if (Object.hasOwn(currentIcons, key) || this.asking.has(key)) continue;
      wanted.push(node);
      keys.push(key);
      ids.push(node.id);
    }
    if (wanted.length === 0) return;
    for (let i = 0; i < keys.length; i += 1) this.asking.add(keys[i]!);
    try {
      const reply = await this.client.call<IconsResult>(HostOps.icons, { ids });
      const masks = reply.masks && reply.masks.length > 0 ? new Set(reply.masks) : undefined;
      const icons = { ...this.snapshot.icons };
      // An id without an icon is cached as null so the row keeps its placeholder and is not asked
      // again until the host says an icon landed.
      for (let i = 0; i < wanted.length; i += 1) {
        const node = wanted[i]!;
        const src = reply.icons[node.id];
        icons[keys[i]!] = src ? { src, mask: masks ? masks.has(node.id) : false } : null;
      }
      this.set({ icons });
    } catch {
      // A missing icon keeps the placeholder; the next scroll asks again.
    } finally {
      for (let i = 0; i < keys.length; i += 1) this.asking.delete(keys[i]!);
    }
  }

  /** A favicon or folder icon landed: the rows without one ask again on the next render. */
  private forgetMissingIcons(): void {
    const current = this.snapshot.icons;
    let hasMissing = false;
    for (const key in current) {
      if (Object.prototype.hasOwnProperty.call(current, key) && current[key] === null) {
        hasMissing = true;
        break;
      }
    }
    if (!hasMissing) return;
    const icons: Record<string, RowIcon | null> = {};
    for (const key in current) {
      if (!Object.prototype.hasOwnProperty.call(current, key)) continue;
      const icon = current[key];
      if (icon === null) continue;
      if (key === "__proto__") {
        Object.defineProperty(icons, key, { value: icon, writable: true, enumerable: true, configurable: true });
      } else {
        icons[key] = icon;
      }
    }
    this.set({ icons });
  }

  /** One `cmux.bookmarks.apply`, then a re-list. Returns the refusal, or null. `answered` hears
   * whether the reply was lost (the link closed, a retryable error, or a failure outside the page protocol):
   * then the ops may have run. */
  private async apply(
    ops: BookmarkOp[],
    report = true,
    key = this.key(),
    answered?: (lost: boolean) => void,
  ): Promise<Notice | null> {
    if (!this.client) return null;
    if (this.listedProfile !== this.snapshot.profile) {
      // The rows on screen are not this profile's yet: nothing is sent; the re-list brings them.
      const notListed: Notice = {
        kind: "failed",
        message: this.options.notListedMessage ?? "Bookmarks are still loading.",
      };
      if (report) this.set({ notice: notListed });
      void this.relist();
      return notListed;
    }
    try {
      await this.client.call(BookmarkOps.apply, { ops, idempotency_key: key });
      answered?.(false);
    } catch (error) {
      const refusal = noticeOf(error);
      // Only the owner's final refusal says the ops did not run; anything else (a lost link, a
      // timeout, a cancel, a retryable error) may have run them, so a retry keeps the key.
      const lost = !isPageError(error) || error.code === LINK_CLOSED || error.retryable;
      answered?.(lost);
      if (isPageError(error) && error.code === LINK_CLOSED) this.set({ connection: "disconnected" });
      else if (report) this.set({ notice: refusal });
      // Ops before a refusal stay applied (`details.extra.applied`): the tree is re-read either way.
      void this.relist();
      return refusal;
    }
    if (this.snapshot.notice) this.set({ notice: undefined });
    // The daemon also sends `cmux.bookmarks.changed`; re-reading keeps the page right when it is late.
    await this.relist();
    return null;
  }

  private async runAction(params: Record<string, unknown>): Promise<void> {
    await this.host(ACTION_RUN, params);
  }

  /** A host step that changes no bookmark itself (open, copy, a native sheet). */
  private async host(op: string, params: Record<string, unknown>): Promise<void> {
    if (!this.client) return;
    try {
      await this.client.call(op, params);
    } catch (error) {
      this.set(failure(error));
      return;
    }
    if (this.snapshot.notice) this.set({ notice: undefined });
  }

  private key(): string {
    return this.options.newKey?.() ?? crypto.randomUUID();
  }

  private set(patch: Partial<BookmarksSnapshot>): void {
    const next = { ...this.snapshot, ...patch };
    if ("tree" in patch || "folder" in patch || "results" in patch) {
      next.rows = next.results ?? childrenOf(next.tree, next.folder);
      // Keep selection, focus, and range anchor within the visible rows so clearing search,
      // narrowing results, or moving rows out of the shown folder never leaves hidden rows selected.
      if (next.selection.length > 0 || next.focus !== undefined || next.anchor !== undefined) {
        const visible = new Set<string>();
        for (let i = 0; i < next.rows.length; i += 1) visible.add(next.rows[i]!.id);
        let droppedSelection = false;
        for (let i = 0; i < next.selection.length; i += 1) {
          if (!visible.has(next.selection[i]!)) {
            droppedSelection = true;
            break;
          }
        }
        if (droppedSelection) {
          const keptSelection: string[] = [];
          for (let i = 0; i < next.selection.length; i += 1) {
            const id = next.selection[i]!;
            if (visible.has(id)) keptSelection.push(id);
          }
          next.selection = keptSelection;
        }
        if (next.focus !== undefined && !visible.has(next.focus)) {
          next.focus = undefined;
        }
        if (next.anchor !== undefined && !visible.has(next.anchor)) {
          next.anchor = undefined;
        }
      }
    }
    this.snapshot = next;
    let snap = this.listenerSnapshot;
    if (snap === null) {
      snap = Array.from(this.listeners);
      this.listenerSnapshot = snap;
    }
    for (let i = 0; i < snap.length; i += 1) snap[i]!();
  }
}

/** Most ops one `cmux.bookmarks.apply` takes (the daemon's `MAX_OPS`). */
export const MAX_APPLY_OPS = 256;

function noticeOf(error: unknown): Notice {
  // The daemon's refusal text stays in the error; the person reads the plain sentence.
  const message = userMessage(error);
  const extra = isPageError(error) ? refusalExtra(error.details) : undefined;
  return { kind: "failed", message, ...(extra?.code ? { code: extra.code } : {}) };
}

function refusalExtra(details: unknown): RefusalExtra | undefined {
  if (typeof details !== "object" || details === null) return undefined;
  const extra = (details as { extra?: unknown }).extra;
  return typeof extra === "object" && extra !== null ? (extra as RefusalExtra) : undefined;
}

function failure(error: unknown): Partial<BookmarksSnapshot> {
  if (isPageError(error) && error.code === LINK_CLOSED) return { connection: "disconnected" };
  return { notice: noticeOf(error) };
}
