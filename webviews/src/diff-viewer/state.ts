// Owns the diff viewer's app state: the state shape, its actions, the initial state and the reducer.
import { applyCommentAnnotations, withCommentAnnotations } from "../comments/annotations";
import type { CommentDraft, DiffCommentRecord } from "../comments/types";
import { deferredDiffReason } from "../deferred-diffs";
import { fileName, fileStats, type DiffItem, type FileTreeSource, type StreamMetrics } from "../diff-stream";
import { collapsedFileKey } from "../collapsed-files";
import { defaultDiffFileFilter, type DiffFileFilter } from "../file-filter";
import { type DiffViewerOptions, type DrawnDiffOptions } from "../pierre-options";
import { createDiffViewerStatus } from "../status";
import {
  type ViewedChange,
  type ViewedFileEntry,
  type ViewedSession,
  applyLoadedViewed,
  beginViewedLoad,
  recordViewedChange,
  viewedScopeKeyRepoRoot,
  viewedStateOfItem,
} from "../viewed-files";
import { readLocalViewerPrefs, sanitizeViewerPrefs, type ViewerPrefs } from "../viewer-prefs";
import type { DiffViewerStatus } from "../status";
import type { DiffViewerConfig, DiffViewerPayload } from "../types";
import { canApplyDeferredHydration } from "./deferredHydration";
import { diffItemPreloadLanguages, mergeLanguages, relanguagedItems, resolveDiffItemLanguage } from "./item-languages";

export type AppState = {
  activeItemId: string;
  activeTreePath: string;
  /** Files collapsed from their header caret, as `collapsedFileKey`s (persisted). */
  collapsedFiles: string[];
  comments: DiffCommentRecord[];
  copyFeedback: string;
  draft: CommentDraft | null;
  /** Path, status, and hide-viewed filter; hides diff sections and tree rows. */
  fileFilter: DiffFileFilter;
  fileSearchOpen: boolean;
  fileSearchRequest: number;
  filesWidth: number;
  filesVisible: boolean;
  findOpen: boolean;
  findQuery: string;
  findRequest: number;
  /** Paths the sidecar marked generated (`.gitattributes`) for this session. */
  generatedPaths: string[];
  items: DiffItem[];
  languages: string[];
  metrics: StreamMetrics | null;
  options: DiffViewerOptions;
  optionsOpen: boolean;
  /** Bumped by a soft refresh so the render effect re-streams in place. */
  renderGeneration: number;
  /**
   * The render in flight replaces a diff that is on screen (the host's precomputed diff turned out
   * older than the work tree): the files shown stay until the new diff has fully arrived, then are
   * swapped in one commit (`replace-items`), so the reader is never sent back to the top.
   */
  reconciling: boolean;
  /**
   * The render generation whose reconcile failed: the precomputed diff is still on screen, so the
   * freshness check compares against its fingerprint again (and shows the notice), not the tree's.
   */
  reconcileFailedGeneration: number | null;
  /** Bumped by each `replace-items`; the viewer puts the reader's place back after it. */
  replaceCount: number;
  status: DiffViewerStatus;
  /** Every file of this diff has arrived; only then does "Group by kind" reorder the list. */
  streamComplete: boolean;
  treeSource: FileTreeSource | null;
  /** Persisted "Viewed" entries for `viewedScopeKey`, keyed by file path. */
  viewedByPath: Map<string, ViewedFileEntry>;
  /** Toggles made in this scope; they win over a later stored-marks reply. */
  viewedLocalEdits: Map<string, ViewedFileEntry | null>;
  viewedScopeKey: string;
  /** The viewer's width in px, measured in the page; 0 until measured. */
  viewerWidth: number;
  /**
   * Whether the shown session's patch leaves white space changes out (`SessionOpened.ignoreWhitespace`);
   * null until a session answers. While true its hunks are not the files' real hunks: the patch is not
   * copied as a `git apply` command, and no write of one hunk may run.
   */
  whitespaceHidden: boolean | null;
};

export type AppAction =
  | { type: "append-items"; items: DiffItem[] }
  | { type: "relanguage-items" }
  | { type: "apply-persisted-options"; prefs: ViewerPrefs; allowLayout: boolean }
  | { type: "apply-viewed"; items: DiffItem[]; change: ViewedChange }
  | { type: "begin-viewed-load"; scopeKey: string }
  | { type: "expand-item"; itemId: string }
  | { type: "hydrate-item"; itemId: string; fileDiff: any; expectedFileDiff?: unknown }
  | { type: "set-item-collapsed"; itemId: string; collapsed: boolean; collapsedFiles: string[] }
  | { type: "replace-viewed"; scopeKey: string; entries: ViewedFileEntry[] }
  | { type: "set-file-filter"; filter: Partial<DiffFileFilter> }
  | { type: "set-generated-paths"; paths: string[] }
  | { type: "set-whitespace-hidden"; hidden: boolean }
  | { type: "refresh"; status: DiffViewerStatus }
  | { type: "reconcile" }
  | { type: "end-reconcile" }
  | { type: "replace-items"; items: DiffItem[]; renames?: readonly { oldId: string; newId: string }[] }
  | { type: "reset-diff"; status: DiffViewerStatus }
  | { type: "remove-comment"; id: string }
  | { type: "remove-comments"; ids: readonly string[] }
  | { type: "rename-item"; oldId: string; newId: string }
  | { type: "set-active-item"; itemId: string; treePath?: string }
  | { type: "replace-comments"; comments: DiffCommentRecord[]; preserveDraft?: boolean }
  | { type: "set-copy-feedback"; message: string }
  | { type: "set-draft"; draft: CommentDraft | null }
  | { type: "set-file-search-open"; open: boolean }
  | { type: "request-file-search" }
  | { type: "set-find-open"; open: boolean }
  | { type: "set-find-query"; query: string }
  | { type: "request-find" }
  | { type: "set-files-width"; width: number }
  | { type: "set-viewer-width"; width: number }
  | { type: "set-files-visible"; visible: boolean }
  | { type: "set-metrics"; metrics: StreamMetrics }
  | { type: "set-option"; key: keyof DiffViewerOptions; value: any }
  | { type: "set-options-open"; open: boolean }
  | { type: "set-status"; status: DiffViewerStatus }
  | { type: "set-stream-complete" }
  | { type: "set-tree-source"; source: FileTreeSource }
  | { type: "upsert-comment"; comment: DiffCommentRecord };

export type DiffViewerLayout = DiffViewerOptions["layout"];

export function initialAppState(config: DiffViewerConfig, initialStatus: DiffViewerStatus): AppState {
  const payload = config.payload ?? {};
  // Display toggles persisted by previous sessions are baked into the payload
  // by the CLI so first paint matches; the viewerPrefs bridge re-syncs them
  // live after boot. Layout is owned by payload.layout/layoutSource.
  const {
    layout: _seededLayout,
    collapsedFiles: seededCollapsedFiles,
    ...seededOptions
  } = sanitizeViewerPrefs(payload.viewerOptions);
  return {
    activeItemId: "",
    activeTreePath: "",
    collapsedFiles: seededCollapsedFiles ?? readLocalViewerPrefs().collapsedFiles ?? [],
    comments: [],
    copyFeedback: "",
    draft: null,
    fileFilter: defaultDiffFileFilter(),
    fileSearchOpen: false,
    fileSearchRequest: 0,
    filesWidth: 252,
    filesVisible: true,
    findOpen: false,
    findQuery: "",
    findRequest: 0,
    generatedPaths: [],
    items: [],
    languages: ["text"],
    metrics: null,
    options: {
      collapsed: false,
      ...defaultDiffViewerOptions(payload),
      ...seededOptions,
      layout: initialDiffViewerLayout(payload),
    } as DiffViewerOptions,
    optionsOpen: false,
    renderGeneration: 0,
    reconciling: false,
    reconcileFailedGeneration: null,
    replaceCount: 0,
    status: initialStatus,
    streamComplete: false,
    treeSource: null,
    viewedByPath: new Map(),
    viewedLocalEdits: new Map(),
    viewedScopeKey: "",
    viewerWidth: 0,
    whitespaceHidden: null,
  };
}

/**
 * The display options before any stored pref. In cmux NEXT (the page host; its config's transport
 * is `page`) they are the defaults of the `diff.*` settings (schemas/settings/source/diff-viewer.json), and
 * diff-option-defaults.test.ts holds every key here to the exported schema. Word changes are on
 * there (Leo, 2026-10-20). The classic viewer and the dev server embed their config and keep word
 * changes off.
 *
 * `groupByKind` is off here: the familiar order is the order the diff arrived in, and the grouping
 * is turned on from the toolbar. Now that `diff.groupByKind` has a schema row, turning it on lasts
 * past the tab, which is what a default would have to be worth before it becomes one.
 */
export function defaultDiffViewerOptions(payload: DiffViewerPayload): Omit<DiffViewerOptions, "collapsed" | "layout"> {
  return {
    colors: "theme",
    diffIndicators: "bars",
    expandUnchanged: false,
    groupByKind: false,
    // Off: the diff shows every change, as git does, unless the reader hides white space.
    hideWhitespace: false,
    hideImports: false,
    loadFullFiles: false,
    richPreview: false,
    lineNumbers: true,
    showBackgrounds: true,
    showBulkActions: true,
    wordDiffs: payload.transport?.kind === "page",
    wordWrap: false,
  };
}

/**
 * Generated and large files start collapsed (GitHub "Load diff" behavior),
 * and a file whose stored viewed fingerprint still matches starts collapsed
 * too, as does a file the user collapsed from its header caret.
 * `collapsed` is otherwise the session-wide collapse-all toggle.
 */
function prepareAppendedItem(item: DiffItem, state: AppState, generatedPaths: ReadonlySet<string>): DiffItem {
  const diff = item.fileDiff ?? {};
  const stats = fileStats(diff);
  const reason = deferredDiffReason({
    path: fileName(diff, ""),
    changedLines: stats.added + stats.deleted,
    patchBytes: typeof diff.cmuxPatchByteLength === "number" ? diff.cmuxPatchByteLength : 0,
    generatedPaths,
  });
  if (reason != null) {
    diff.cmuxDeferredReason = reason;
  }
  const viewed = viewedStateOfItem(item, state.viewedByPath) === "viewed";
  const userCollapsed = isUserCollapsed(item, state);
  return state.options.collapsed || reason != null || viewed || userCollapsed ? { ...item, collapsed: true } : item;
}

export function itemCollapsedFileKey(item: DiffItem, scopeKey: string): string {
  return collapsedFileKey(viewedScopeKeyRepoRoot(scopeKey), fileName(item.fileDiff ?? {}, ""));
}

// `collapsedFiles` stays an array (it is what viewer prefs persist); a lookup goes through a Set built
// once per array, so building the items is O(items), not O(items x collapsed) (RFD 0199 section 11).
const EMPTY_STRING_SET: ReadonlySet<string> = new Set();
const collapsedFileSets = new WeakMap<readonly string[], ReadonlySet<string>>();
const generatedPathSets = new WeakMap<readonly string[], ReadonlySet<string>>();

export function collapsedFileSet(collapsedFiles: readonly string[]): ReadonlySet<string> {
  if (collapsedFiles.length === 0) return EMPTY_STRING_SET;
  let set = collapsedFileSets.get(collapsedFiles);
  if (set == null) {
    set = new Set(collapsedFiles);
    collapsedFileSets.set(collapsedFiles, set);
  }
  return set;
}

function generatedPathSet(paths: readonly string[]): ReadonlySet<string> {
  if (paths.length === 0) return EMPTY_STRING_SET;
  let set = generatedPathSets.get(paths);
  if (set == null) {
    set = new Set(paths);
    generatedPathSets.set(paths, set);
  }
  return set;
}

function mapItemsIfChanged(items: DiffItem[], transform: (item: DiffItem) => DiffItem): DiffItem[] {
  let next: DiffItem[] | undefined;
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    const updated = transform(item);
    if (updated !== item) {
      if (next === undefined) next = items.slice(0, i);
      next.push(updated);
    } else if (next !== undefined) {
      next.push(item);
    }
  }
  return next ?? items;
}

function isUserCollapsed(item: DiffItem, state: Pick<AppState, "collapsedFiles" | "viewedScopeKey">): boolean {
  return (
    state.collapsedFiles.length > 0 &&
    collapsedFileSet(state.collapsedFiles).has(itemCollapsedFileKey(item, state.viewedScopeKey))
  );
}

function viewedSessionOf(state: AppState): ViewedSession {
  return { scopeKey: state.viewedScopeKey, viewedByPath: state.viewedByPath, localEdits: state.viewedLocalEdits };
}

export function reducer(state: AppState, action: AppAction): AppState {
  switch (action.type) {
    case "apply-viewed": {
      const session = recordViewedChange(viewedSessionOf(state), action.change);
      return {
        ...state,
        items: action.items,
        viewedByPath: session.viewedByPath,
        viewedLocalEdits: session.localEdits,
      };
    }
    case "begin-viewed-load": {
      const session = beginViewedLoad(action.scopeKey);
      const scoped = session.scopeKey === state.viewedScopeKey ? state : { ...state, viewedScopeKey: session.scopeKey };
      const nextItems = mapItemsIfChanged(state.items, (item) =>
        !item.collapsed && isUserCollapsed(item, scoped)
          ? { ...item, collapsed: true, version: (item.version ?? 0) + 1 }
          : item,
      );
      if (
        scoped === state &&
        nextItems === state.items &&
        state.viewedByPath.size === 0 &&
        state.viewedLocalEdits.size === 0
      ) {
        return state;
      }
      return {
        ...scoped,
        // The repository is known now, so caret-collapsed files already
        // streamed for it collapse.
        items: nextItems,
        viewedByPath: session.viewedByPath,
        viewedLocalEdits: session.localEdits,
      };
    }
    case "set-item-collapsed":
      return {
        ...state,
        collapsedFiles: action.collapsedFiles,
        items: mapItemsIfChanged(state.items, (item) =>
          item.id === action.itemId && Boolean(item.collapsed) !== action.collapsed
            ? { ...item, collapsed: action.collapsed, version: (item.version ?? 0) + 1 }
            : item,
        ),
      };
    case "hydrate-item": {
      let targetIndex = -1;
      for (let i = 0; i < state.items.length; i += 1) {
        if (state.items[i]!.id === action.itemId) {
          targetIndex = i;
          break;
        }
      }
      if (
        action.expectedFileDiff !== undefined &&
        !canApplyDeferredHydration(targetIndex >= 0 ? state.items[targetIndex] : undefined, action.expectedFileDiff)
      )
        return state;
      if (targetIndex < 0) return state;
      const items = state.items.slice();
      const target = items[targetIndex]!;
      items[targetIndex] = withCommentAnnotations(
        { ...target, fileDiff: action.fileDiff, version: (target.version ?? 0) + 1 },
        state.comments,
        state.draft,
      );
      return { ...state, items };
    }
    case "expand-item":
      return {
        ...state,
        items: mapItemsIfChanged(state.items, (item) =>
          item.id === action.itemId ? { ...item, collapsed: false, version: (item.version ?? 0) + 1 } : item,
        ),
      };
    case "replace-viewed": {
      const session = applyLoadedViewed(viewedSessionOf(state), action.scopeKey, action.entries);
      if (session == null) {
        return state;
      }
      const { viewedByPath } = session;
      // Files already streamed collapse once their stored mark turns out to
      // still match, the same way a late-arriving batch would.
      const items = mapItemsIfChanged(state.items, (item) => {
        const viewed = viewedStateOfItem(item, viewedByPath) === "viewed";
        return viewed && !item.collapsed ? { ...item, collapsed: true, version: (item.version ?? 0) + 1 } : item;
      });
      return { ...state, items, viewedByPath };
    }
    case "set-file-filter":
      return { ...state, fileFilter: { ...state.fileFilter, ...action.filter } };
    case "set-generated-paths":
      return { ...state, generatedPaths: action.paths };
    case "set-whitespace-hidden":
      return state.whitespaceHidden === action.hidden ? state : { ...state, whitespaceHidden: action.hidden };
    case "apply-persisted-options": {
      // `hideWhitespace` changes the diff, so only the toolbar (set-option, then a refresh) changes it
      // after boot; first paint takes it from the payload's seeded prefs, as the session opens.
      const { layout, collapsedFiles, hideWhitespace: _hideWhitespace, ...prefs } = action.prefs;
      const withCollapsed = { ...state, collapsedFiles: collapsedFiles ?? state.collapsedFiles };
      return {
        ...withCollapsed,
        // Files streamed before the stored preferences arrived collapse now.
        items: mapItemsIfChanged(state.items, (item) =>
          !item.collapsed && isUserCollapsed(item, withCollapsed)
            ? { ...item, collapsed: true, version: (item.version ?? 0) + 1 }
            : item,
        ),
        options: {
          ...state.options,
          ...prefs,
          ...(action.allowLayout && layout != null ? { layout } : {}),
        },
      };
    }
    case "refresh":
      return {
        ...state,
        reconciling: false,
        activeItemId: "",
        activeTreePath: "",
        draft: null,
        generatedPaths: [],
        items: [],
        languages: ["text"],
        metrics: null,
        renderGeneration: state.renderGeneration + 1,
        status: action.status,
        streamComplete: false,
        treeSource: null,
        whitespaceHidden: null,
      };
    case "reconcile":
      return { ...state, reconciling: true, renderGeneration: state.renderGeneration + 1 };
    case "end-reconcile":
      return state.reconciling
        ? { ...state, reconciling: false, reconcileFailedGeneration: state.renderGeneration }
        : state;
    case "replace-items": {
      // The new diff's files in one commit, prepared as appended ones; the reader's file stays active
      // when it is still in the diff (ids come from paths, so an unchanged file keeps its id).
      // The inner append starts with no active file, so a reader's file that left the diff yields to the first.
      // A path's second entry renames its first (`a.ts` to `a.ts?deleted`): the reader and the draft follow,
      // as they do while a diff streams in place (`rename-item`).
      let activeItemId = state.activeItemId;
      let draft = state.draft;
      if (action.renames) {
        for (let i = 0; i < action.renames.length; i += 1) {
          const { oldId, newId } = action.renames[i]!;
          if (activeItemId === oldId) activeItemId = newId;
          if (draft?.itemId === oldId) draft = { ...draft, itemId: newId };
        }
      }
      const next = reducer(
        { ...state, activeItemId: "", draft, items: [], languages: ["text"] },
        { type: "append-items", items: action.items },
      );
      let kept = false;
      for (let i = 0; i < next.items.length; i += 1) {
        if (next.items[i]!.id === activeItemId) {
          kept = true;
          break;
        }
      }
      return {
        ...next,
        activeItemId: kept ? activeItemId : next.activeItemId,
        activeTreePath: kept ? state.activeTreePath : "",
        reconciling: false,
        replaceCount: state.replaceCount + 1,
      };
    }
    case "append-items": {
      const sourceItems = action.items;
      if (sourceItems.length === 0) {
        return state.status.loading ? { ...state, status: createDiffViewerStatus("", { loading: false }) } : state;
      }
      const generatedPaths = generatedPathSet(state.generatedPaths);
      const nextItems: DiffItem[] = [];
      const preloadLangs: string[] = [];
      for (let i = 0; i < sourceItems.length; i += 1) {
        const item = sourceItems[i]!;
        resolveDiffItemLanguage(item);
        const annotated = withCommentAnnotations(item, state.comments, state.draft);
        const prepared = prepareAppendedItem(annotated, state, generatedPaths);
        nextItems.push(prepared);
        const langs = diffItemPreloadLanguages(prepared);
        for (let j = 0; j < langs.length; j += 1) preloadLangs.push(langs[j]!);
      }
      const languages = mergeLanguages(state.languages, preloadLangs);
      return {
        ...state,
        activeItemId: state.activeItemId || nextItems[0]?.id || "",
        items: state.items.length === 0 ? nextItems : [...state.items, ...nextItems],
        languages,
        status: state.status.loading ? createDiffViewerStatus("", { loading: false }) : state.status,
      };
    }
    case "relanguage-items": {
      const items = relanguagedItems(state.items);
      if (items === state.items) return state;
      let changed = items.length !== state.items.length;
      if (!changed) {
        for (let i = 0; i < items.length; i += 1) {
          if (items[i] !== state.items[i]) {
            changed = true;
            break;
          }
        }
      }
      if (!changed) return state;
      const preloadLangs: string[] = [];
      for (let i = 0; i < items.length; i += 1) {
        const langs = diffItemPreloadLanguages(items[i]!);
        for (let j = 0; j < langs.length; j += 1) preloadLangs.push(langs[j]!);
      }
      return { ...state, items, languages: mergeLanguages(state.languages, preloadLangs) };
    }
    case "reset-diff":
      return {
        ...state,
        activeItemId: "",
        activeTreePath: "",
        draft: null,
        generatedPaths: [],
        items: [],
        languages: ["text"],
        metrics: null,
        status: action.status,
        streamComplete: false,
        treeSource: null,
        whitespaceHidden: null,
        // Another source: a reconcile of the old one is over, and its failure says nothing about this one.
        reconciling: false,
        reconcileFailedGeneration: null,
      };
    case "remove-comment": {
      let removeIndex = -1;
      for (let i = 0; i < state.comments.length; i += 1) {
        if (state.comments[i]!.id === action.id) {
          removeIndex = i;
          break;
        }
      }
      if (removeIndex < 0) return state;
      const comments = state.comments.slice(0, removeIndex);
      for (let i = removeIndex + 1; i < state.comments.length; i += 1) {
        const comment = state.comments[i]!;
        if (comment.id !== action.id) comments.push(comment);
      }
      return {
        ...state,
        comments,
        items: applyCommentAnnotations(state.items, comments, state.draft),
      };
    }
    case "remove-comments": {
      if (action.ids.length === 0 || state.comments.length === 0) return state;
      // Sent comments leave the page together, in one frame; a draft being written stays.
      const sent = new Set(action.ids);
      const comments: DiffCommentRecord[] = [];
      for (let i = 0; i < state.comments.length; i += 1) {
        const comment = state.comments[i]!;
        if (!sent.has(comment.id)) comments.push(comment);
      }
      if (comments.length === state.comments.length) return state;
      return {
        ...state,
        comments,
        items: applyCommentAnnotations(state.items, comments, state.draft),
      };
    }
    case "rename-item":
      return {
        ...state,
        activeItemId: state.activeItemId === action.oldId ? action.newId : state.activeItemId,
        draft: state.draft?.itemId === action.oldId ? { ...state.draft, itemId: action.newId } : state.draft,
        items: mapItemsIfChanged(state.items, (item) =>
          item.id === action.oldId || item.id === action.newId
            ? { ...item, id: action.newId, version: (item.version ?? 0) + 1 }
            : item,
        ),
      };
    case "set-active-item": {
      const nextTreePath = action.treePath ?? state.activeTreePath;
      if (state.activeItemId === action.itemId && state.activeTreePath === nextTreePath) return state;
      return {
        ...state,
        activeItemId: action.itemId,
        activeTreePath: nextTreePath,
      };
    }
    case "replace-comments": {
      const draft = action.preserveDraft ? state.draft : null;
      return {
        ...state,
        comments: action.comments,
        draft,
        items: applyCommentAnnotations(state.items, action.comments, draft),
      };
    }
    case "set-copy-feedback":
      return state.copyFeedback === action.message ? state : { ...state, copyFeedback: action.message };
    case "set-draft":
      return {
        ...state,
        draft: action.draft,
        items: applyCommentAnnotations(state.items, state.comments, action.draft),
      };
    case "set-file-search-open": {
      const nextVisible = action.open ? true : state.filesVisible;
      if (state.fileSearchOpen === action.open && state.filesVisible === nextVisible) return state;
      return { ...state, fileSearchOpen: action.open, filesVisible: nextVisible };
    }
    case "request-file-search":
      return { ...state, fileSearchOpen: true, fileSearchRequest: state.fileSearchRequest + 1, filesVisible: true };
    case "set-find-open":
      // The query is kept when closing so reopening recovers the last search.
      return state.findOpen === action.open ? state : { ...state, findOpen: action.open };
    case "set-find-query":
      return state.findQuery === action.query ? state : { ...state, findQuery: action.query };
    case "request-find":
      return { ...state, findOpen: true, findRequest: state.findRequest + 1 };
    case "set-files-width":
      return state.filesWidth === action.width ? state : { ...state, filesWidth: action.width };
    case "set-viewer-width":
      return state.viewerWidth === action.width ? state : { ...state, viewerWidth: action.width };
    case "set-files-visible":
      return state.filesVisible === action.visible ? state : { ...state, filesVisible: action.visible };
    case "set-metrics":
      return { ...state, metrics: action.metrics };
    case "set-stream-complete":
      return state.streamComplete ? state : { ...state, streamComplete: true };
    case "set-option":
      if (action.key === "collapsed") {
        const collapsed = Boolean(action.value);
        return {
          ...state,
          options: { ...state.options, collapsed },
          items: state.items.map((item) => ({
            ...item,
            collapsed,
            version: (item.version ?? 0) + 1,
          })),
        };
      }
      return state.options[action.key] === action.value
        ? state
        : { ...state, options: { ...state.options, [action.key]: action.value } };
    case "set-options-open":
      return state.optionsOpen === action.open ? state : { ...state, optionsOpen: action.open };
    case "set-status":
      return { ...state, status: action.status };
    case "set-tree-source": {
      const source = action.source;
      const nextPath = state.activeItemId
        ? (source.treePathByItemId.get(state.activeItemId) ?? state.activeTreePath)
        : state.activeTreePath;
      return {
        ...state,
        activeTreePath: nextPath,
        treeSource: source,
      };
    }
    case "upsert-comment": {
      let existingIndex = -1;
      for (let i = 0; i < state.comments.length; i += 1) {
        if (state.comments[i]!.id === action.comment.id) {
          existingIndex = i;
          break;
        }
      }
      const comments = state.comments.slice();
      if (existingIndex >= 0) comments[existingIndex] = action.comment;
      else comments.push(action.comment);
      return {
        ...state,
        comments,
        items: applyCommentAnnotations(state.items, comments, state.draft),
      };
    }
  }
}

function initialDiffViewerLayout(payload: Record<string, any>): DiffViewerLayout {
  const payloadLayout = parseDiffViewerLayout(payload.layout);
  if (payload.layoutSource === "explicit" && payloadLayout) {
    return payloadLayout;
  }
  // The CLI bakes the globally persisted layout into the payload at generation
  // time; local storage only matters for pages opened outside cmux. The
  // viewerPrefs bridge re-syncs the live value right after boot.
  return readLocalViewerPrefs().layout ?? payloadLayout ?? "auto";
}

function parseDiffViewerLayout(value: unknown): DiffViewerLayout | null {
  return value === "split" || value === "unified" || value === "auto" ? value : null;
}

/// The viewer width two readable split sides need (at 760 px both sides cut long lines). The auto
/// layout draws split at this width and up, unified below it (cx-7tsus: split in a narrow pane
/// wrapped or clipped every line), and changes as the pane is resized. An explicit split or
/// unified layout is drawn at every width.
export const SPLIT_MIN_WIDTH = 1000;

/** Whether a split diff fits the viewer; an unmeasured viewer counts as wide. */
export function splitFits(viewerWidth: number): boolean {
  return viewerWidth === 0 || viewerWidth >= SPLIT_MIN_WIDTH;
}

/** The options the viewer draws with: the auto layout resolved for the viewer's width. */
export function renderedDiffOptions(state: Pick<AppState, "options" | "viewerWidth">): DrawnDiffOptions {
  return drawnDiffOptions(state.options, splitFits(state.viewerWidth));
}

export function drawnDiffOptions(options: DiffViewerOptions, fits: boolean): DrawnDiffOptions {
  const { layout } = options;
  return { ...options, layout: layout === "auto" ? (fits ? "split" : "unified") : layout };
}

/** The layout after `layout` on the layout button: auto, then split, then unified (Settings' order). */
export function nextDiffViewerLayout(layout: DiffViewerLayout): DiffViewerLayout {
  return layout === "auto" ? "split" : layout === "split" ? "unified" : "auto";
}
