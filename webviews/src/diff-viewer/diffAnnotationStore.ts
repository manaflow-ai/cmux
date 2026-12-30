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

// Each repository's unsent annotations (empty roots are deleted immediately so completed reviews
// never retain map entries), and the repository shown now.
const EMPTY_ANNOTATIONS: DiffAnnotation[] = [];
const kept = new Map<string, DiffAnnotation[]>();
let shown: string | undefined;
const publish = () =>
  diffAnnotations.receive({ annotations: shown ? (kept.get(shown) ?? EMPTY_ANNOTATIONS) : EMPTY_ANNOTATIONS }, shown);
const edit = (next: (list: DiffAnnotation[]) => DiffAnnotation[], root = shown) => {
  if (!root) return;
  const updated = next(kept.get(root) ?? EMPTY_ANNOTATIONS);
  if (updated.length === 0) kept.delete(root);
  else kept.set(root, updated);
  queueMicrotask(publish);
};

/** Shows repository `root`'s annotations (null: none). */
export function showDiffAnnotations(root: string | null) {
  shown = root ?? undefined;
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
function removeById(list: DiffAnnotation[], id: string): DiffAnnotation[] {
  let found = -1;
  for (let i = 0; i < list.length; i += 1) {
    if (list[i]!.id === id) {
      found = i;
      break;
    }
  }
  if (found < 0) return list;
  const out = list.slice(0, found);
  for (let i = found + 1; i < list.length; i += 1) {
    const item = list[i]!;
    if (item.id !== id) out.push(item);
  }
  return out;
}

export function diffAnnotate(change: ViewerAnnotationChange<DiffAnnotation>) {
  edit((list) => {
    if (change.op === "remove") return removeById(list, change.id);
    if (change.op === "send") return removeById(list, change.annotation.id);
    const id = change.annotation.id;
    let existing = -1;
    for (let i = 0; i < list.length; i += 1) {
      if (list[i]!.id === id) {
        existing = i;
        break;
      }
    }
    const next = list.slice();
    if (existing >= 0) next[existing] = change.annotation;
    else next.push(change.annotation);
    return next;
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
  const ok = await page.call(DIFF_PAGE_SEND_ALL_OP, target ? { target, annotations } : { annotations }).then(
    () => true,
    () => false,
  );
  if (ok) {
    const sent = new Set<string>();
    for (let i = 0; i < annotations.length; i += 1) sent.add(annotations[i]!.id);
    edit((list) => {
      const remaining: DiffAnnotation[] = [];
      for (let i = 0; i < list.length; i += 1) {
        const item = list[i]!;
        if (!sent.has(item.id)) remaining.push(item);
      }
      return remaining.length === list.length ? list : remaining;
    }, root);
  }
  return ok;
}
