import { callDiffComments, diffCommentsBridgeAvailable } from "./comments/bridge";
import type { DiffWrites } from "./diff-writes";
import { DIFF_VIEWED_CLEAR_OP, DIFF_VIEWED_LIST_OP, DIFF_VIEWED_SET_OP, pageDiffViewedClient } from "./diff/pageStore";
import type { DiffSource } from "./diff/generated/protocol";
import { fileName } from "./diff-stream";

/**
 * Per-file "Viewed" review state (GitHub "Files changed" parity).
 *
 * An entry records the fingerprint of the file's patch at the time it was
 * marked viewed. When the patch later changes the file shows as "changed
 * since viewed" and counts as unviewed again. Entries persist natively through
 * the `cmuxDiffComments` bridge (`viewedFiles.list` / `.set` / `.clear`),
 * keyed by (repository root, diff source identity, path); generated viewer
 * origins do not reliably persist web storage, so there is no localStorage
 * fallback and pages opened outside cmux keep session-local state only. On the
 * shared page host the host keeps them (`cmux.diff.viewed.list` / `.set` /
 * `.clear`, diff/pageStore.ts).
 */
export type ViewedFileEntry = { path: string; fingerprint: string };
export type ViewedFileState = "unviewed" | "viewed" | "changed";
export type ViewedScope = { repoRoot: string; source: string };
export type ViewedByPath = ReadonlyMap<string, ViewedFileEntry>;

type ViewedItem = { id: string; fileDiff?: any };
type ToggleableItem = ViewedItem & { collapsed?: boolean; version?: number };

export type ViewedChange = { kind: "set"; entry: ViewedFileEntry } | { kind: "clear"; path: string };

const FNV_OFFSET = 0x811c9dc5 | 0;
const FNV_PRIME = 0x01000193;

function fnv1aRange(hash: number, text: string, start: number, end: number): number {
  let h = hash | 0;
  for (let index = start; index < end; index += 1) {
    h = Math.imul(h ^ text.charCodeAt(index), FNV_PRIME);
  }
  return h;
}

function fnv1aChar(hash: number, code: number): number {
  return Math.imul((hash | 0) ^ code, FNV_PRIME);
}

function fnv1aHex(hash: number): string {
  return (hash >>> 0).toString(16).padStart(8, "0");
}

function isModeLineAt(text: string, start: number): boolean {
  const first = text.charCodeAt(start);
  if (first === 111) return text.startsWith("old mode ", start);
  if (first === 110) return text.startsWith("new mode ", start) || text.startsWith("new file mode ", start);
  if (first === 100) return text.startsWith("deleted file mode ", start);
  return false;
}

/** FNV-1a (32-bit) over the hunk text; hex so it is JSON- and path-safe. */
export function patchFingerprint(patchText: string): string {
  const firstHunk = patchText.startsWith("@@") ? 0 : patchText.indexOf("\n@@");
  if (firstHunk >= 0) {
    return fnv1aHex(fnv1aRange(FNV_OFFSET, patchText, firstHunk, patchText.length));
  }
  // Binary or metadata-only patches: hash everything except the volatile
  // `index` line (blob ids change without the content changing).
  let hash = FNV_OFFSET;
  let first = true;
  let start = 0;
  const len = patchText.length;
  while (true) {
    const nl = patchText.indexOf("\n", start);
    const end = nl < 0 ? len : nl;
    if (!patchText.startsWith("index ", start)) {
      if (!first) hash = fnv1aChar(hash, 10);
      first = false;
      hash = fnv1aRange(hash, patchText, start, end);
    }
    if (nl < 0) break;
    start = nl + 1;
  }
  return fnv1aHex(hash);
}

/**
 * The file's content identity: its header's `index <old>..<new>` blob ids (full, since the
 * sidecar diffs with `--binary`) and mode lines, before the first hunk. Hide white space
 * (`--ignore-all-space`) changes a patch's hunks but not these lines, so a Viewed mark keyed on
 * them stays put when the option changes. Undefined when the header has no `index` line (a pure
 * rename, a mode-only change): those files keep the patch fingerprint.
 */
export function blobFingerprint(patchText: string): string | undefined {
  const firstHunk = patchText.startsWith("@@") ? 0 : patchText.indexOf("\n@@");
  const limit = firstHunk >= 0 ? firstHunk : patchText.length;
  let indexStart = -1;
  let indexEnd = -1;
  let modeSpans: number[] | null = null;
  let start = 0;
  while (true) {
    const nl = patchText.indexOf("\n", start);
    const end = nl < 0 || nl > limit ? limit : nl;
    if (indexStart < 0 && patchText.startsWith("index ", start) && end - start >= 6) {
      indexStart = start;
      indexEnd = end;
    } else if (end - start >= 9 && isModeLineAt(patchText, start)) {
      if (modeSpans === null) modeSpans = [start, end];
      else modeSpans.push(start, end);
    }
    if (nl < 0 || nl >= limit) break;
    start = nl + 1;
  }
  if (indexStart < 0) return undefined;
  let hash = fnv1aRange(FNV_OFFSET, patchText, indexStart, indexEnd);
  if (modeSpans !== null) {
    for (let i = 0; i < modeSpans.length; i += 2) {
      hash = fnv1aChar(hash, 10);
      hash = fnv1aRange(hash, patchText, modeSpans[i]!, modeSpans[i + 1]!);
    }
  }
  return `blob:${fnv1aHex(hash)}`;
}

/** A hash of a file's whole patch text: equal texts, equal hashes. */
export function textFingerprint(text: string): string {
  return fnv1aHex(fnv1aRange(FNV_OFFSET, text, 0, text.length));
}

/**
 * Fingerprint for a parsed file diff: the streamed patch fingerprint when the
 * stream attached one, otherwise a hash of the hunk structure and content
 * (patches parsed from a single text blob have no per-file raw text).
 */
export function fileDiffFingerprint(fileDiff: any): string {
  if (typeof fileDiff?.cmuxBlobFingerprint === "string" && fileDiff.cmuxBlobFingerprint !== "") {
    return fileDiff.cmuxBlobFingerprint;
  }
  return patchIdentityFingerprint(fileDiff);
}

/** The patch fingerprint: the streamed one, else a hash of the parsed hunks. */
function patchIdentityFingerprint(fileDiff: any): string {
  if (typeof fileDiff?.cmuxPatchFingerprint === "string" && fileDiff.cmuxPatchFingerprint !== "") {
    return fileDiff.cmuxPatchFingerprint;
  }
  const cacheable = fileDiff != null && typeof fileDiff === "object";
  const cached = cacheable ? fallbackFingerprints.get(fileDiff) : undefined;
  if (cached != null) {
    return cached;
  }
  const fingerprint = hunkStructureFingerprint(fileDiff);
  if (cacheable) {
    fallbackFingerprints.set(fileDiff, fingerprint);
  }
  return fingerprint;
}

/**
 * Fallback fingerprints keyed by parsed file-diff identity. A parsed diff's
 * hunks never change after parsing, and filters, progress, the tree, and the
 * header controls all ask for the same file's fingerprint on every render.
 */
const fallbackFingerprints = new WeakMap<object, string>();

function fnv1aPart(hash: number, value: string): number {
  return fnv1aRange(fnv1aChar(hash, 10), value, 0, value.length);
}

function hunkStructureFingerprint(fileDiff: any): string {
  const hunks = Array.isArray(fileDiff?.hunks) ? fileDiff.hunks : [];
  const name = fileName(fileDiff ?? {}, "");
  let hash = fnv1aRange(FNV_OFFSET, name, 0, name.length);
  hash = fnv1aPart(hash, String(fileDiff?.type ?? ""));
  for (let i = 0; i < hunks.length; i += 1) {
    const hunk = hunks[i];
    hash = fnv1aPart(hash, `${hunk.deletionStart},${hunk.deletionCount},${hunk.additionStart},${hunk.additionCount}`);
    const contents = hunk.hunkContent;
    if (contents != null) {
      for (let j = 0; j < contents.length; j += 1) {
        const content = contents[j];
        hash = fnv1aPart(hash, String(content.type ?? ""));
        const lines = content.lines;
        if (Array.isArray(lines)) {
          for (let k = 0; k < lines.length; k += 1) {
            const line = lines[k];
            hash = fnv1aPart(hash, line == null ? "" : typeof line === "string" ? line : String(line));
          }
        }
      }
    }
  }
  return fnv1aHex(hash);
}

/**
 * The "Viewed" marks of one scope while its stored marks load. Toggles made
 * before the stored reply arrives are kept as local edits and win over the
 * reply, so a slow `viewedFiles.list` can never undo a mark or a clear.
 */
export type ViewedSession = {
  scopeKey: string;
  viewedByPath: Map<string, ViewedFileEntry>;
  /** Path -> entry set locally, or `null` for a local clear. */
  localEdits: Map<string, ViewedFileEntry | null>;
};

/** A new scope starts empty: the previous scope's marks never apply to it. */
export function beginViewedLoad(scopeKey: string): ViewedSession {
  return { scopeKey, viewedByPath: new Map(), localEdits: new Map() };
}

export function recordViewedChange(session: ViewedSession, change: ViewedChange): ViewedSession {
  const viewedByPath = new Map(session.viewedByPath);
  const localEdits = new Map(session.localEdits);
  if (change.kind === "set") {
    viewedByPath.set(change.entry.path, change.entry);
    localEdits.set(change.entry.path, change.entry);
  } else {
    viewedByPath.delete(change.path);
    localEdits.set(change.path, null);
  }
  return { ...session, viewedByPath, localEdits };
}

/**
 * Applies a stored-marks reply for `scopeKey`, or returns `null` when the
 * reply belongs to a scope the page already left.
 */
export function applyLoadedViewed(
  session: ViewedSession,
  scopeKey: string,
  entries: readonly ViewedFileEntry[],
): ViewedSession | null {
  if (scopeKey !== session.scopeKey) {
    return null;
  }
  const viewedByPath = new Map<string, ViewedFileEntry>();
  for (let i = 0; i < entries.length; i += 1) {
    const entry = entries[i]!;
    viewedByPath.set(entry.path, entry);
  }
  for (const [path, entry] of session.localEdits) {
    if (entry == null) {
      viewedByPath.delete(path);
    } else {
      viewedByPath.set(path, entry);
    }
  }
  return { ...session, viewedByPath };
}

export function viewedFileState(
  entry: ViewedFileEntry | undefined,
  fingerprint: string,
  legacyFingerprint?: string,
): ViewedFileState {
  if (entry == null) {
    return "unviewed";
  }
  return entry.fingerprint === fingerprint || (legacyFingerprint != null && entry.fingerprint === legacyFingerprint)
    ? "viewed"
    : "changed";
}

/**
 * A file's viewed state. New marks store the content fingerprint (`fileDiffFingerprint`); a mark
 * stored before it existed holds the patch fingerprint, which still counts as viewed while the
 * patch is the same.
 */
function fileViewedState(entry: ViewedFileEntry | undefined, fileDiff: any): ViewedFileState {
  return viewedFileState(entry, fileDiffFingerprint(fileDiff), patchIdentityFingerprint(fileDiff));
}

export function viewedFilePath(item: ViewedItem): string {
  return fileName(item.fileDiff ?? {}, "");
}

export function viewedStateOfItem(item: ViewedItem, viewedByPath: ViewedByPath): ViewedFileState {
  return fileViewedState(viewedByPath.get(viewedFilePath(item)), item.fileDiff);
}

/**
 * Identity of the reviewed change. Typed git sources key on the repository
 * and the source kind (plus the base ref for branch diffs); patch sessions key
 * on the patch path; remote PR pages without a session key on their external
 * URL. `null` means there is nothing stable to persist against yet.
 */
export function viewedScopeFor(
  source: DiffSource | null,
  payload: { repoRoot?: unknown; externalURL?: unknown; patchURL?: unknown },
): ViewedScope | null {
  const payloadRepoRoot = nonEmptyString(payload.repoRoot);
  if (source?.kind === "unstaged" || source?.kind === "staged") {
    return { repoRoot: source.repoRoot, source: source.kind };
  }
  if (source?.kind === "branch") {
    const baseRef = nonEmptyString(source.baseRef);
    return baseRef == null ? null : { repoRoot: source.repoRoot, source: `branch:${baseRef}` };
  }
  if (source?.kind === "patch") {
    return { repoRoot: payloadRepoRoot ?? `patch:${source.path}`, source: `patch:${source.path}` };
  }
  const externalURL = nonEmptyString(payload.externalURL);
  if (externalURL != null) {
    return { repoRoot: externalURL, source: "external" };
  }
  return null;
}

export function viewedScopeKey(scope: ViewedScope | null): string {
  return scope == null ? "" : `${scope.repoRoot}\n${scope.source}`;
}

/** The repository root a `viewedScopeKey` was built from ("" for no scope). */
export function viewedScopeKeyRepoRoot(scopeKey: string): string {
  const newline = scopeKey.indexOf("\n");
  return newline < 0 ? scopeKey : scopeKey.slice(0, newline);
}

function nonEmptyString(value: unknown): string | null {
  return typeof value === "string" && value.trim() !== "" ? value : null;
}

export function viewedProgress(
  items: readonly ViewedItem[],
  viewedByPath: ViewedByPath,
): { viewed: number; total: number } {
  let viewed = 0;
  for (const item of items) {
    if (viewedStateOfItem(item, viewedByPath) === "viewed") {
      viewed += 1;
    }
  }
  return { viewed, total: items.length };
}

export function formatViewedProgress(template: string, progress: { viewed: number; total: number }): string {
  return template.replace("{viewed}", String(progress.viewed)).replace("{total}", String(progress.total));
}

/**
 * The "..." menu's "Hide viewed files" detail ("3 of 30 viewed", `diffViewer.viewedProgressShort`):
 * how far the review is. None while the diff has no files.
 */
export function viewedProgressDetail(
  template: string,
  progress: { viewed: number; total: number } | null,
): string | null {
  return progress == null || progress.total === 0 ? null : formatViewedProgress(template, progress);
}

/** The source pill's compact suffix ("3/30"), the gallery's third look; none without files. */
export function viewedProgressSuffix(progress: { viewed: number; total: number } | null): string | null {
  return progress == null || progress.total === 0 ? null : `${progress.viewed}/${progress.total}`;
}

/**
 * The source pill's tooltip: the source, its line counts and the review's progress, as
 * "Branch: +694 -683 · 3 of 30 files viewed" (`template` is `diffViewer.filesViewedProgress`).
 * None while the counts are unknown (loading) or the diff has no files.
 */
export function sourcePillTooltip({
  source,
  stats,
  progress,
  template,
}: {
  source: string;
  stats: { added?: string; deleted?: string } | null;
  progress: { viewed: number; total: number } | null;
  template: string;
}): string | null {
  if (progress == null || progress.total === 0) return null;
  const added = stats?.added;
  const deleted = stats?.deleted;
  const counts = added ? (deleted ? `${added} ${deleted}` : added) : (deleted ?? "");
  const progressText = formatViewedProgress(template, progress);
  return counts ? `${source}: ${counts} · ${progressText}` : `${source} · ${progressText}`;
}

/**
 * Flips the viewed state of one item. Marking viewed collapses the file and
 * records the current fingerprint (a "changed since viewed" file is re-marked
 * with its new fingerprint rather than cleared); unmarking expands it.
 */
export function toggleViewedItem<T extends ToggleableItem>(
  items: readonly T[],
  viewedByPath: ViewedByPath,
  itemId: string,
): { items: T[]; viewedByPath: Map<string, ViewedFileEntry>; change: ViewedChange | null } {
  let index = -1;
  for (let i = 0; i < items.length; i += 1) {
    if (items[i]!.id === itemId) {
      index = i;
      break;
    }
  }
  const nextViewed = new Map(viewedByPath);
  if (index < 0) {
    return { items: [...items], viewedByPath: nextViewed, change: null };
  }
  const item = items[index];
  const path = viewedFilePath(item);
  const fingerprint = fileDiffFingerprint(item.fileDiff);
  const currentlyViewed = fileViewedState(viewedByPath.get(path), item.fileDiff) === "viewed";
  let change: ViewedChange;
  if (currentlyViewed) {
    nextViewed.delete(path);
    change = { kind: "clear", path };
  } else {
    const entry = { path, fingerprint };
    nextViewed.set(path, entry);
    change = { kind: "set", entry };
  }
  const nextItems = [...items];
  nextItems[index] = { ...item, collapsed: !currentlyViewed, version: (item.version ?? 0) + 1 };
  return { items: nextItems, viewedByPath: nextViewed, change };
}

function filterViewedEntries(files: unknown): ViewedFileEntry[] {
  if (!Array.isArray(files) || files.length === 0) return [];
  const out: ViewedFileEntry[] = [];
  for (let i = 0; i < files.length; i += 1) {
    const entry = files[i];
    if (isViewedFileEntry(entry)) out.push(entry);
  }
  return out;
}

export async function loadViewedFiles(scope: ViewedScope): Promise<ViewedFileEntry[]> {
  const page = pageDiffViewedClient();
  if (page) {
    const value = await page.call<{ files?: unknown }>(DIFF_VIEWED_LIST_OP, { scope });
    return filterViewedEntries(value?.files);
  }
  if (!diffCommentsBridgeAvailable()) {
    return [];
  }
  const value = await callDiffComments<{ files?: unknown }>("viewedFiles.list", { scope });
  return filterViewedEntries(value?.files);
}

export function persistViewedChange(scope: ViewedScope | null, change: ViewedChange | null, writes: DiffWrites): void {
  if (scope == null || change == null) {
    return;
  }
  const page = pageDiffViewedClient();
  if (page) {
    const request =
      change.kind === "set"
        ? page.call<unknown>(DIFF_VIEWED_SET_OP, { scope, file: change.entry })
        : page.call<unknown>(DIFF_VIEWED_CLEAR_OP, { scope, path: change.path });
    request.catch((error) => console.warn("cmux diff viewed state save failed", error));
    return;
  }
  if (!diffCommentsBridgeAvailable()) {
    return;
  }
  // One write in flight per file, in order; a newer mark replaces a queued one (diff-writes.ts).
  const path = change.kind === "set" ? change.entry.path : change.path;
  writes.dispatch("viewed", {
    resource: `viewed:${viewedScopeKey(scope)}:${path}`,
    write:
      change.kind === "set"
        ? { method: "viewedFiles.set", params: { scope, file: change.entry } }
        : { method: "viewedFiles.clear", params: { scope, path: change.path } },
  });
}

function isViewedFileEntry(value: unknown): value is ViewedFileEntry {
  return (
    value != null &&
    typeof value === "object" &&
    typeof (value as ViewedFileEntry).path === "string" &&
    typeof (value as ViewedFileEntry).fingerprint === "string"
  );
}
