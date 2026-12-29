import { sanitizeCollapsedFiles } from "./collapsed-files";
import { callDiffComments, diffCommentsBridgeAvailable } from "./comments/bridge";
import type { DiffWrites } from "./diff-writes";
import { DIFF_PREFS_GET_OP, DIFF_PREFS_SET_OP, pageDiffPrefsClient } from "./diff/pageStore";
import type { DiffViewerOptions } from "./pierre-options";

/**
 * Globally persisted diff viewer display preferences: the split/unified layout
 * plus the options-menu toggles, and the files collapsed from their header
 * caret (`collapsedFiles`, see collapsed-files.ts). The collapse-all toggle
 * (`collapsed`) is intentionally session-local.
 *
 * Persistence goes through the native `cmuxDiffComments` bridge
 * (`viewerPrefs.get` / `viewerPrefs.set`) so preferences survive page reloads,
 * new diff panels, and app restarts (#5284). `localStorage` is kept as a
 * best-effort fallback for pages opened outside cmux, because generated viewer
 * origins do not reliably persist web storage.
 *
 * On the shared page host the prefs are `diff.*` settings: `cmux.diff.prefs.get` and
 * `cmux.diff.prefs.set {key, value}` (diff/pageStore.ts), and web storage is never touched (the
 * page host pool clears it). The host seeds first paint through `payload.viewerOptions`.
 *
 * `groupByKind` is persisted like the rest since it got its `diff.groupByKind` schema row: it
 * shipped as a toolbar toggle that reset itself on every reopen, because the host refuses a
 * `diff.*` key it has no row for (`DiffPrefKey.booleans`) and `saveViewerPrefs` swallows that
 * refusal. `test/viewer-prefs-host-keys.test.ts` fails if the two lists drift apart again. It
 * stays off by default (state.ts): a reorder of the file column is the reader's to ask for.
 */
export type ViewerPrefs = Partial<Omit<DiffViewerOptions, "collapsed">> & {
  collapsedFiles?: string[];
};

const persistedOptionsKey = "cmux.diffViewer.options";
// Layout-only key from before options were persisted as one object.
const legacyLayoutKey = "cmux.diffViewer.layout";
const BOOLEAN_PREF_KEYS = [
  "wordWrap",
  "wordDiffs",
  "lineNumbers",
  "showBackgrounds",
  "expandUnchanged",
  "groupByKind",
  "hideWhitespace",
  "showBulkActions",
] as const;

export function sanitizeViewerPrefs(raw: unknown): ViewerPrefs {
  if (raw == null || typeof raw !== "object") {
    return {};
  }
  const source = raw as Record<string, unknown>;
  const prefs: ViewerPrefs = {};
  if (source.layout === "split" || source.layout === "unified" || source.layout === "auto") {
    prefs.layout = source.layout;
  }
  if (source.diffIndicators === "bars" || source.diffIndicators === "classic" || source.diffIndicators === "none") {
    prefs.diffIndicators = source.diffIndicators;
  }
  if (source.colors === "theme" || source.colors === "muted" || source.colors === "standard") {
    prefs.colors = source.colors;
  }
  for (let i = 0; i < BOOLEAN_PREF_KEYS.length; i += 1) {
    const key = BOOLEAN_PREF_KEYS[i]!;
    if (typeof source[key] === "boolean") {
      prefs[key] = source[key];
    }
  }
  const collapsedFiles = sanitizeCollapsedFiles(source.collapsedFiles);
  if (collapsedFiles != null) {
    prefs.collapsedFiles = collapsedFiles;
  }
  return prefs;
}

export async function loadViewerPrefs(): Promise<ViewerPrefs> {
  const page = pageDiffPrefsClient();
  if (page) {
    try {
      const value = await page.call<{ prefs?: unknown }>(DIFF_PREFS_GET_OP, {});
      return sanitizeViewerPrefs(value?.prefs);
    } catch {
      return {};
    }
  }
  if (diffCommentsBridgeAvailable()) {
    try {
      const value = await callDiffComments<{ preferences?: unknown }>("viewerPrefs.get", {});
      return sanitizeViewerPrefs(value?.preferences);
    } catch {
      // Fall through to local storage.
    }
  }
  return readLocalViewerPrefs();
}

/** Saves `prefs` through the mounted viewer's outbox (`writes`) and to localStorage. */
export function saveViewerPrefs(prefs: ViewerPrefs, writes: DiffWrites): void {
  const sanitized = sanitizeViewerPrefs(prefs);
  const page = pageDiffPrefsClient();
  if (page) {
    for (const key in sanitized) {
      if (!Object.prototype.hasOwnProperty.call(sanitized, key)) continue;
      page.call<unknown>(DIFF_PREFS_SET_OP, { key, value: sanitized[key as keyof ViewerPrefs] }).catch(() => {
        // Preferences are a convenience; a failed save must never surface.
      });
    }
    return;
  }
  if (diffCommentsBridgeAvailable()) {
    // Preferences are a convenience; a failed save never surfaces. The outbox keeps writes of the
    // same keys in order and sends only the newest of a burst (diff-writes.ts).
    const keys = Object.keys(sanitized);
    if (keys.length > 0) {
      const resourceKey = keys.length === 1 ? keys[0]! : keys.sort().join(",");
      writes.dispatch("prefs", {
        resource: `prefs:${resourceKey}`,
        write: { method: "viewerPrefs.set", params: { preferences: sanitized } },
      });
    }
  }
  writeLocalViewerPrefs(sanitized);
}

let cachedLocalPrefs: { raw: string | null; legacyRaw: string | null | undefined; prefs: ViewerPrefs } | undefined;

function cloneViewerPrefs(prefs: ViewerPrefs): ViewerPrefs {
  return prefs.collapsedFiles ? { ...prefs, collapsedFiles: prefs.collapsedFiles.slice() } : { ...prefs };
}

export function readLocalViewerPrefs(): ViewerPrefs {
  // The page host keeps prefs in settings (and seeds them in the payload), not web storage.
  if (pageDiffPrefsClient()) return {};
  try {
    const storage = window.localStorage;
    const raw = storage.getItem(persistedOptionsKey);
    if (cachedLocalPrefs && cachedLocalPrefs.raw === raw) {
      if (cachedLocalPrefs.legacyRaw === undefined) {
        return cloneViewerPrefs(cachedLocalPrefs.prefs);
      }
      if (storage.getItem(legacyLayoutKey) === cachedLocalPrefs.legacyRaw) {
        return cloneViewerPrefs(cachedLocalPrefs.prefs);
      }
    }
    const prefs = raw == null ? {} : sanitizeViewerPrefs(JSON.parse(raw));
    let legacyRaw: string | null | undefined;
    if (prefs.layout == null) {
      legacyRaw = storage.getItem(legacyLayoutKey);
      const legacy = sanitizeViewerPrefs({ layout: legacyRaw });
      if (legacy.layout != null) {
        prefs.layout = legacy.layout;
      }
    }
    cachedLocalPrefs = { raw, legacyRaw, prefs };
    return cloneViewerPrefs(prefs);
  } catch {
    return {};
  }
}

function writeLocalViewerPrefs(prefs: ViewerPrefs): void {
  try {
    const storage = window.localStorage;
    const merged = sanitizeViewerPrefs({ ...readLocalViewerPrefs(), ...prefs });
    const serialized = JSON.stringify(merged);
    if (storage.getItem(persistedOptionsKey) !== serialized) {
      storage.setItem(persistedOptionsKey, serialized);
    }
    cachedLocalPrefs = {
      raw: serialized,
      legacyRaw: merged.layout == null ? storage.getItem(legacyLayoutKey) : undefined,
      prefs: merged,
    };
  } catch {
    // Storage may be unavailable for some generated viewer origins.
  }
}
