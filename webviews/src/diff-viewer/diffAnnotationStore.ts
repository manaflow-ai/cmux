// The diff page's annotations of its code (DiffChatAnnotations.tsx draws them). The page keeps them,
// per repository, until they are sent: they never go into a chat's draft (Lucas, 2026-12-06: "diff
// viewer should follow the same heuristic and everything from markdown viewer"). A send (the dock's or
// one annotation's) hands them to the chosen pane as one message.
import {
  createViewerAnnotationStore,
  type ViewerAnnotation,
  type ViewerAnnotationChange,
} from "../annotations/viewerAnnotationStore";
import { sendTargetsOf, type SendTargets } from "../annotations/sendTargets";
import { DIFF_PAGE_SEND_ALL_OP, DIFF_PAGE_SEND_TARGETS_OP } from "../diff/page";
import type { PageClient } from "../pages/shared/pageClient";

export type DiffSide = "additions" | "deletions";
type DiffWhere = { kind: "diff"; root: string; path: string; side: DiffSide; startLine: number; endLine: number };
export type DiffAnnotation = ViewerAnnotation<DiffWhere>;

export const diffAnnotations = createViewerAnnotationStore<DiffAnnotation, string>((value, root) => {
  const raw = (value ?? {}) as Partial<DiffAnnotation>;
  if (typeof raw.id !== "string" || typeof raw.text !== "string" || !raw.source || !raw.where) return undefined;
  if (raw.where.kind !== "diff" || raw.where.root !== root) return undefined;
  return raw as DiffAnnotation;
});

/** Most repository roots whose pending diff annotations are retained simultaneously (LRU). */
export const MAX_DIFF_ANNOTATION_ROOTS = 64;

// Each repository's pending annotations in LRU order (oldest first), and the one shown now.
const kept = new Map<string, DiffAnnotation[]>();
let shown: string | undefined;
const publish = () => diffAnnotations.receive({ annotations: shown ? (kept.get(shown) ?? []) : [] }, shown);
const touchRoot = (root: string) => {
  const existing = kept.get(root);
  if (existing === undefined) return;
  kept.delete(root);
  kept.set(root, existing);
};
const pruneRoots = () => {
  if (kept.size <= MAX_DIFF_ANNOTATION_ROOTS) return;
  for (const candidate of kept.keys()) {
    if (kept.size <= MAX_DIFF_ANNOTATION_ROOTS) break;
    if (candidate === shown) continue;
    kept.delete(candidate);
  }
};
const edit = (next: (list: DiffAnnotation[]) => DiffAnnotation[], root = shown) => {
  if (!root) return;
  const updated = next(kept.get(root) ?? []);
  if (updated.length === 0) {
    kept.delete(root);
  } else {
    kept.delete(root);
    kept.set(root, updated);
    pruneRoots();
  }
  queueMicrotask(publish);
};

/** Shows repository `root`'s annotations (null: none). */
export function showDiffAnnotations(root: string | null) {
  shown = root ?? undefined;
  if (shown) touchRoot(shown);
  publish();
}

/** Current occupancy of the diff annotation store, for tests. */
export function diffAnnotationStoreStats(): { roots: number; annotations: number } {
  let annotations = 0;
  for (const list of kept.values()) annotations += list.length;
  return { roots: kept.size, annotations };
}

/** Clears retained diff annotations across all repositories (tests). */
export function resetDiffAnnotationsForTest(): void {
  kept.clear();
  shown = undefined;
  publish();
}

/** A change made on the page, kept on the page. */
export function diffAnnotate(change: ViewerAnnotationChange<DiffAnnotation>) {
  edit((list) => {
    if (change.op === "remove") return list.filter((item) => item.id !== change.id);
    if (change.op === "send") return list.filter((item) => item.id !== change.annotation.id);
    return list.some((item) => item.id === change.annotation.id)
      ? list.map((item) => (item.id === change.annotation.id ? change.annotation : item))
      : [...list, change.annotation];
  });
}

/** The send dock's targets; null with no host. */
export async function diffSendTargets(page: PageClient | null): Promise<SendTargets | null> {
  if (!page) return null;
  return sendTargetsOf(await page.call(DIFF_PAGE_SEND_TARGETS_OP, {}));
}

/** Sends `annotations` to target `id` (undefined: the host's default) as one message, then drops them
 *  from the page; true when it went. */
export async function sendDiffAnnotations(
  page: PageClient | null,
  target: string | undefined,
  annotations: readonly DiffAnnotation[],
): Promise<boolean> {
  if (!page) return false;
  // The repository that sent: another may show by the time the host answers.
  const root = shown;
  const ok = await page.call(DIFF_PAGE_SEND_ALL_OP, { ...(target ? { target } : {}), annotations }).then(
    () => true,
    () => false,
  );
  if (ok) {
    const sent = new Set(annotations.map((item) => item.id));
    edit((list) => list.filter((item) => !sent.has(item.id)), root);
  }
  return ok;
}
