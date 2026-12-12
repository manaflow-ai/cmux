// A viewer page's copy of the chat's draft, for what the page shows (a markdown file, a repository's
// diff). The chat holds the annotations: its list comes from the host. A change made here shows at
// once and stays pending until the chat's echo agrees, so a stale echo never undoes it. One store per
// page, made with the page's own check of an annotation (`accept`).
import { useEffect, useState, useSyncExternalStore } from "react";
import type { AnnotationOverlayStore, OverlayCandidate, OverlayEditing } from "./AnnotationOverlay";

/** A viewer annotation as the chat's draft keeps it (acpmux annotationModel `ResponseAnnotation`). */
export type ViewerAnnotation<W extends { kind: string; path: string }> = {
  id: string;
  text: string;
  annotation?: string;
  source: { messageId: string; startOffset: number; endOffset: number };
  where: W;
  /** Its place in the chat's draft (the agent reads it as "Annotation N"), set by the chat. */
  number?: number;
};

export type ViewerAnnotationStore<A extends ViewerAnnotation<{ kind: string; path: string }>, S> = {
  /** The chat's viewer annotations (the host's `{annotations}`), for scope `scope` (another scope
   *  starts a new copy). */
  receive(value: unknown, scope: S | undefined): void;
  /** A change made here, shown until the chat's echo agrees (`null`: removed). */
  change(id: string, item: A | null): void;
  /** Lets the chat's echo decide annotation `id` again (a send: dropped once sent, kept if refused). */
  settle(id: string): void;
  /** The host refused a change (no chat can take it): the copy drops it, so it shows only what the
   *  chat holds. */
  refuse(id: string): void;
  now(): readonly A[];
  subscribe(listener: () => void): () => void;
};

/** The same annotation in the parts the chat keeps (the host's JSON can reorder keys). */
export function sameViewerAnnotation<A extends ViewerAnnotation<{ kind: string; path: string }>>(a: A, b: A): boolean {
  const { number: _a, ...left } = a;
  const { number: _b, ...right } = b;
  return canonical(left) === canonical(right);
}

/** JSON with sorted keys and no empty comment: two copies of one value read the same. */
function canonical(value: unknown): string {
  return JSON.stringify(value, (_key, item: unknown) =>
    item && typeof item === "object" && !Array.isArray(item)
      ? Object.fromEntries(
          Object.entries(item as Record<string, unknown>)
            .filter(([key, field]) => !(key === "annotation" && field === ""))
            .sort(([x], [y]) => (x < y ? -1 : x > y ? 1 : 0)),
        )
      : item,
  );
}

export function createViewerAnnotationStore<A extends ViewerAnnotation<{ kind: string; path: string }>, S>(
  accept: (value: unknown, scope: S | undefined) => A | undefined,
): ViewerAnnotationStore<A, S> {
  let fromChat: A[] = [];
  let shownScope: S | undefined;
  const pending = new Map<string, A | null>();
  const listeners = new Set<() => void>();
  let snapshot: readonly A[] = [];

  const recompute = () => {
    const byId = new Map(fromChat.map((item) => [item.id, item]));
    for (const [id, item] of pending) {
      if (item) byId.set(id, item);
      else byId.delete(id);
    }
    snapshot = [...byId.values()];
    for (const listener of listeners) listener();
  };

  return {
    receive(value, scope) {
      const list = (value as { annotations?: unknown } | null)?.annotations;
      const items = Array.isArray(list) ? list.flatMap((item) => accept(item, scope) ?? []) : [];
      if (scope !== shownScope) pending.clear();
      shownScope = scope;
      fromChat = items;
      // An echo that agrees with a pending change settles it.
      for (const [id, item] of [...pending]) {
        const echoed = items.find((one) => one.id === id);
        if (item ? echoed && sameViewerAnnotation(echoed, item) : !echoed) pending.delete(id);
      }
      recompute();
    },
    change(id, item) {
      pending.set(id, item);
      recompute();
    },
    settle(id) {
      if (pending.delete(id)) recompute();
    },
    refuse(id) {
      if (pending.delete(id)) recompute();
    },
    now: () => snapshot,
    subscribe(listener) {
      listeners.add(listener);
      return () => void listeners.delete(listener);
    },
  };
}

/** A change a viewer sends to the chat through its host. */
export type ViewerAnnotationChange<A> =
  | { op: "put"; annotation: A }
  | { op: "remove"; id: string }
  | { op: "send"; annotation: A };

let made = 0;
/** A new annotation's id. */
export const newViewerAnnotationId = () =>
  globalThis.crypto?.randomUUID?.() ?? `viewer-annotation-${Date.now().toString(36)}-${(made++).toString(36)}`;

/**
 * The overlay's store over a viewer store: the open editor and its focus are the page's own, every
 * change goes to the chat (`annotate`) and shows here at once. `make` builds the annotation for a
 * selection, or nothing when the page cannot place it.
 */
export function useViewerOverlayStore<
  A extends ViewerAnnotation<{ kind: string; path: string }>,
  C extends OverlayCandidate,
  S,
>(
  store: ViewerAnnotationStore<A, S>,
  annotate: (change: ViewerAnnotationChange<A>) => void,
  make: (candidate: C) => A | undefined,
): AnnotationOverlayStore<A, C> {
  const annotations = useSyncExternalStore(store.subscribe, store.now, store.now);
  const [editing, setEditing] = useState<OverlayEditing>();
  const [focusTick, setFocusTick] = useState(0);
  // An annotation that left (sent or removed in the chat) closes its editor.
  useEffect(() => {
    if (editing && !annotations.some((item) => item.id === editing.id)) setEditing(undefined);
  }, [annotations, editing]);

  const put = (annotation: A) => {
    store.change(annotation.id, annotation);
    annotate({ op: "put", annotation });
  };
  return {
    draft: { annotations, editing, focusTick },
    add: (candidate) => {
      const annotation = make(candidate);
      if (!annotation) return;
      put(annotation);
      setEditing({ id: annotation.id, mode: "create" });
    },
    setComment: (id, comment) => {
      const item = annotations.find((one) => one.id === id);
      if (!item) return;
      const { annotation: _, number: __, ...rest } = item;
      const trimmed = comment.trim();
      const next = (trimmed ? { ...rest, annotation: trimmed } : rest) as A;
      if (!sameViewerAnnotation(next, item)) put(next);
    },
    remove: (id) => {
      store.change(id, null);
      annotate({ op: "remove", id });
      if (editing?.id === id) setEditing(undefined);
    },
    open: setEditing,
    focus: () => setFocusTick((tick) => tick + 1),
    send: (annotation, comment) => {
      const { annotation: _, number: __, ...rest } = annotation;
      // The chat's echo decides now: it drops the annotation once sent, and keeps it if refused.
      store.settle(annotation.id);
      annotate({ op: "send", annotation: (comment ? { ...rest, annotation: comment } : rest) as A });
    },
  };
}
