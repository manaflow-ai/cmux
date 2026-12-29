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
import { mergeItemLanguages, relanguagedItems, resolveDiffItemLanguage } from "./item-languages";

const EMPTY_STRING_SET: ReadonlySet<string> = new Set();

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
const collapsedFileSets = new WeakMap<readonly string[], ReadonlySet<string>>();

export function collapsedFileSet(collapsedFiles: readonly string[]): ReadonlySet<string> {
  let set = collapsedFileSets.get(collapsedFiles);
  if (set == null) {
    set = new Set(collapsedFiles);
    collapsedFileSets.set(collapsedFiles, set);
  }
  return set;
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
      const scoped = { ...state, viewedScopeKey: session.scopeKey };
      let items = state.items;
      if (scoped.collapsedFiles.length > 0 && state.items.length > 0) {
        let nextItems: DiffItem[] | undefined;
        for (let i = 0; i < state.items.length; i += 1) {
          const item = state.items[i]!;
          if (!item.collapsed && isUserCollapsed(item, scoped)) {
            if (!nextItems) nextItems = state.items.slice(0, i);
            nextItems.push({ ...item, collapsed: true, version: (item.version ?? 0) + 1 });
          } else if (nextItems) {
            nextItems.push(item);
          }
        }
        if (nextItems) items = nextItems;
      }
      return {
        ...scoped,
        // The repository is known now, so caret-collapsed files already
        // streamed for it collapse.
        items,
        viewedByPath: session.viewedByPath,
        viewedLocalEdits: session.localEdits,
      };
    }
    case "set-item-collapsed": {
      let items = state.items;
      for (let i = 0; i < state.items.length; i += 1) {
        const item = state.items[i]!;
        if (item.id === action.itemId && Boolean(item.collapsed) !== action.collapsed) {
          items = state.items.slice();
          items[i] = { ...item, collapsed: action.collapsed, version: (item.version ?? 0) + 1 };
          for (let j = i + 1; j < state.items.length; j += 1) {
            const other = state.items[j]!;
            if (other.id === action.itemId && Boolean(other.collapsed) !== action.collapsed) {
              items[j] = { ...other, collapsed: action.collapsed, version: (other.version ?? 0) + 1 };
            }
          }
          break;
        }
      }
      return {
        ...state,
        collapsedFiles: action.collapsedFiles,
        items,
      };
    }
    case "hydrate-item":
      if (
        action.expectedFileDiff !== undefined &&
        !canApplyDeferredHydration(
          state.items.find((item) => item.id === action.itemId),
          action.expectedFileDiff,
        )
      )
        return state;
      return {
        ...state,
        items: state.items.map((item) =>
          item.id === action.itemId
            ? withCommentAnnotations(
                { ...item, fileDiff: action.fileDiff, version: (item.version ?? 0) + 1 },
                state.comments,
                state.draft,
              )
            : item,
        ),
      };
    case "expand-item":
      return {
        ...state,
        items: state.items.map((item) =>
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
      const items = state.items.map((item) => {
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
      return { ...state, whitespaceHidden: action.hidden };
    case "apply-persisted-options": {
      // `hideWhitespace` changes the diff, so only the toolbar (set-option, then a refresh) changes it
      // after boot; first paint takes it from the payload's seeded prefs, as the session opens.
      const { layout, collapsedFiles, hideWhitespace: _hideWhitespace, ...prefs } = action.prefs;
      const withCollapsed = { ...state, collapsedFiles: collapsedFiles ?? state.collapsedFiles };
      return {
        ...withCollapsed,
        // Files streamed before the stored preferences arrived collapse now.
        items: state.items.map((item) =>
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
      for (const { oldId, newId } of action.renames ?? []) {
        if (activeItemId === oldId) activeItemId = newId;
        if (draft?.itemId === oldId) draft = { ...draft, itemId: newId };
      }
      const next = reducer(
        { ...state, activeItemId: "", draft, items: [], languages: ["text"] },
        { type: "append-items", items: action.items },
      );
      const kept = next.items.some((item) => item.id === activeItemId);
      return {
        ...next,
        activeItemId: kept ? activeItemId : next.activeItemId,
        activeTreePath: kept ? state.activeTreePath : "",
        reconciling: false,
        replaceCount: state.replaceCount + 1,
      };
    }
    case "append-items": {
      const generatedPaths = state.generatedPaths.length > 0 ? new Set(state.generatedPaths) : EMPTY_STRING_SET;
      const nextItems: DiffItem[] = [];
      for (let i = 0; i < action.items.length; i += 1) {
        const item = action.items[i]!;
        resolveDiffItemLanguage(item);
        const annotated = withCommentAnnotations(item, state.comments, state.draft);
        nextItems.push(prepareAppendedItem(annotated, state, generatedPaths));
      }
      const languages = mergeItemLanguages(state.languages, nextItems);
      return {
        ...state,
        activeItemId: state.activeItemId || nextItems[0]?.id || "",
        items: [...state.items, ...nextItems],
        languages,
        status: state.status.loading ? createDiffViewerStatus("", { loading: false }) : state.status,
      };
    }
    case "relanguage-items": {
      const items = relanguagedItems(state.items);
      return items === state.items ? state : { ...state, items, languages: mergeItemLanguages(state.languages, items) };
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
      const comments = state.comments.filter((comment) => comment.id !== action.id);
      return {
        ...state,
        comments,
        items: applyCommentAnnotations(state.items, comments, state.draft),
      };
    }
    case "remove-comments": {
      if (action.ids.length === 0) return state;
      // Sent comments leave the page together, in one frame; a draft being written stays.
      const sent = new Set(action.ids);
      const comments = state.comments.filter((comment) => !sent.has(comment.id));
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
        items: state.items.map((item) =>
          item.id === action.oldId || item.id === action.newId
            ? { ...item, id: action.newId, version: (item.version ?? 0) + 1 }
            : item,
        ),
      };
    case "set-active-item":
      return {
        ...state,
        activeItemId: action.itemId,
        activeTreePath: action.treePath ?? state.activeTreePath,
      };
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
      return { ...state, copyFeedback: action.message };
    case "set-draft":
      return {
        ...state,
        draft: action.draft,
        items: applyCommentAnnotations(state.items, state.comments, action.draft),
      };
    case "set-file-search-open":
      return { ...state, fileSearchOpen: action.open, filesVisible: action.open ? true : state.filesVisible };
    case "request-file-search":
      return { ...state, fileSearchOpen: true, fileSearchRequest: state.fileSearchRequest + 1, filesVisible: true };
    case "set-find-open":
      // The query is kept when closing so reopening recovers the last search.
      return { ...state, findOpen: action.open };
    case "set-find-query":
      return { ...state, findQuery: action.query };
    case "request-find":
      return { ...state, findOpen: true, findRequest: state.findRequest + 1 };
    case "set-files-width":
      return { ...state, filesWidth: action.width };
    case "set-viewer-width":
      return state.viewerWidth === action.width ? state : { ...state, viewerWidth: action.width };
    case "set-files-visible":
      return { ...state, filesVisible: action.visible };
    case "set-metrics":
      return { ...state, metrics: action.metrics };
    case "set-stream-complete":
      return state.streamComplete ? state : { ...state, streamComplete: true };
    case "set-option":
      if (action.key === "collapsed") {
        return {
          ...state,
          options: { ...state.options, collapsed: Boolean(action.value) },
          items: state.items.map((item) => ({
            ...item,
            collapsed: Boolean(action.value),
            version: (item.version ?? 0) + 1,
          })),
        };
      }
      return { ...state, options: { ...state.options, [action.key]: action.value } };
    case "set-options-open":
      return { ...state, optionsOpen: action.open };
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
      const exists = state.comments.some((comment) => comment.id === action.comment.id);
      const comments = exists
        ? state.comments.map((comment) => (comment.id === action.comment.id ? action.comment : comment))
        : [...state.comments, action.comment];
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
