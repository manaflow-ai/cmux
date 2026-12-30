// A viewer page's copy of the chat's draft, for what the page shows (a markdown file, a repository's
// diff). The chat holds the annotations: its list comes from the host. A change made here shows at
// once and stays pending until the chat's echo agrees, so a stale echo never undoes it. One store per
// page, made with the page's own check of an annotation (`accept`).
import { useState, useSyncExternalStore } from "react";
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

function isOmittedJsonProp(value: unknown): boolean {
  return value === undefined || typeof value === "function" || typeof value === "symbol";
}

function normalizeJsonValue(value: unknown, key: string): unknown {
  let current = value;
  if (current !== null && (typeof current === "object" || typeof current === "bigint")) {
    const toJson = (current as { toJSON?: unknown }).toJSON;
    if (typeof toJson === "function") {
      current = (toJson as (k: string) => unknown).call(current, key);
    }
  }
  if (current instanceof Number) return current.valueOf();
  if (current instanceof String) return current.valueOf();
  if (current instanceof Boolean) return current.valueOf();
  return current;
}

function sameNormalizedCanonical(a: unknown, b: unknown, inArray: boolean, skipTopNumber: boolean): boolean {
  if (typeof a === "bigint" || typeof b === "bigint") {
    throw new TypeError("Do not know how to serialize a BigInt");
  }
  if (a === b) {
    // Still recurse into objects that might hold BigInt? No: JSON.stringify(x) === JSON.stringify(x)
    // only throws if x contains BigInt; same-reference ViewerAnnotation objects have identical JSON.
    return true;
  }
  if (!inArray) {
    if (isOmittedJsonProp(a) || isOmittedJsonProp(b)) return isOmittedJsonProp(a) && isOmittedJsonProp(b);
  } else {
    const aNullish = a === null || isOmittedJsonProp(a) || (typeof a === "number" && !Number.isFinite(a));
    const bNullish = b === null || isOmittedJsonProp(b) || (typeof b === "number" && !Number.isFinite(b));
    if (aNullish || bNullish) return aNullish && bNullish;
  }
  if (typeof a === "number" && !Number.isFinite(a)) return b === null || (typeof b === "number" && !Number.isFinite(b));
  if (typeof b === "number" && !Number.isFinite(b)) return a === null;
  if (a === null || b === null || typeof a !== "object" || typeof b !== "object") return false;
  const aArr = Array.isArray(a);
  const bArr = Array.isArray(b);
  if (aArr || bArr) {
    if (!aArr || !bArr || a.length !== b.length) return false;
    for (let i = 0; i < a.length; i += 1) {
      const idxKey = String(i);
      if (!sameNormalizedCanonical(normalizeJsonValue(a[i], idxKey), normalizeJsonValue(b[i], idxKey), true, false)) {
        return false;
      }
    }
    return true;
  }
  const ao = a as Record<string, unknown>;
  const bo = b as Record<string, unknown>;
  let aCount = 0;
  for (const k in ao) {
    if (!Object.hasOwn(ao, k)) continue;
    if (skipTopNumber && k === "number") continue;
    const rawA = ao[k];
    if (k === "annotation" && rawA === "") continue;
    const normA = normalizeJsonValue(rawA, k);
    if (isOmittedJsonProp(normA)) continue;
    aCount += 1;
    if (!Object.hasOwn(bo, k)) return false;
    const rawB = bo[k];
    if (k === "annotation" && rawB === "") return false;
    const normB = normalizeJsonValue(rawB, k);
    if (isOmittedJsonProp(normB)) return false;
    if (!sameNormalizedCanonical(normA, normB, false, false)) return false;
  }
  let bCount = 0;
  for (const k in bo) {
    if (!Object.hasOwn(bo, k)) continue;
    if (skipTopNumber && k === "number") continue;
    const rawB = bo[k];
    if (k === "annotation" && rawB === "") continue;
    const normB = normalizeJsonValue(rawB, k);
    if (isOmittedJsonProp(normB)) continue;
    bCount += 1;
  }
  return aCount === bCount;
}

/** The same annotation in the parts the chat keeps (the host's JSON can reorder keys). */
export function sameViewerAnnotation<A extends ViewerAnnotation<{ kind: string; path: string }>>(a: A, b: A): boolean {
  if (a === b) return true;
  return sameNormalizedCanonical(a, b, false, true);
}

const EMPTY_ANNOTATIONS: readonly never[] = Object.freeze([]);

export function createViewerAnnotationStore<A extends ViewerAnnotation<{ kind: string; path: string }>, S>(
  accept: (value: unknown, scope: S | undefined) => A | undefined,
): ViewerAnnotationStore<A, S> {
  let fromChat: readonly A[] = EMPTY_ANNOTATIONS;
  let shownScope: S | undefined;
  const pending = new Map<string, A | null>();
  const listeners = new Set<() => void>();
  let listenersSnapshot: (() => void)[] | null = null;
  let snapshot: readonly A[] = EMPTY_ANNOTATIONS;

  const publish = (baseById?: Map<string, A>) => {
    if (!baseById && fromChat.length === 0 && pending.size === 0) {
      snapshot = EMPTY_ANNOTATIONS;
    } else if (baseById && baseById.size === 0 && pending.size === 0) {
      snapshot = EMPTY_ANNOTATIONS;
    } else {
      const byId = baseById ?? new Map<string, A>();
      if (!baseById) {
        for (let i = 0; i < fromChat.length; i += 1) {
          const item = fromChat[i]!;
          byId.set(item.id, item);
        }
      }
      for (const [id, item] of pending) {
        if (item) byId.set(id, item);
        else byId.delete(id);
      }
      if (byId.size === 0) {
        snapshot = EMPTY_ANNOTATIONS;
      } else {
        const nextSnapshot: A[] = [];
        for (const item of byId.values()) nextSnapshot.push(item);
        snapshot = nextSnapshot;
      }
    }
    const size = listeners.size;
    if (size === 0) return;
    if (size === 1) {
      for (const listener of listeners) {
        listener();
        return;
      }
    }
    if (listenersSnapshot === null) listenersSnapshot = Array.from(listeners);
    const snap = listenersSnapshot;
    for (let i = 0; i < snap.length; i += 1) snap[i]!();
  };

  return {
    receive(value, scope) {
      const list = (value as { annotations?: unknown } | null)?.annotations;
      let items: A[] | undefined;
      let byId: Map<string, A> | undefined;
      if (Array.isArray(list) && list.length > 0) {
        for (let i = 0; i < list.length; i += 1) {
          const accepted = accept(list[i], scope);
          if (accepted !== undefined) {
            if (!items) items = [];
            if (!byId) byId = new Map<string, A>();
            items.push(accepted);
            if (!byId.has(accepted.id)) byId.set(accepted.id, accepted);
          }
        }
      }
      if (scope !== shownScope) pending.clear();
      shownScope = scope;
      fromChat = items ?? EMPTY_ANNOTATIONS;
      // An echo that agrees with a pending change settles it.
      if (pending.size > 0) {
        for (const [id, item] of pending) {
          const echoed = byId?.get(id);
          if (item ? echoed !== undefined && sameViewerAnnotation(echoed, item) : echoed === undefined) {
            pending.delete(id);
          }
        }
      }
      // Rebuild `byId` with last-wins semantics matching `new Map(fromChat.map(i => [i.id, i]))`
      // only if duplicate ids were present in `items`.
      if (byId && items && byId.size < items.length) {
        for (let i = 0; i < items.length; i += 1) {
          const item = items[i]!;
          byId.set(item.id, item);
        }
      }
      publish(byId);
    },
    change(id, item) {
      pending.set(id, item);
      publish();
    },
    settle(id) {
      if (pending.delete(id)) publish();
    },
    refuse(id) {
      if (pending.delete(id)) publish();
    },
    now: () => snapshot,
    subscribe(listener) {
      listeners.add(listener);
      listenersSnapshot = null;
      return () => {
        if (listeners.delete(listener)) listenersSnapshot = null;
      };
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
  // An annotation that left (sent or removed in the chat) closes its editor synchronously on frame 0.
  if (editing) {
    let stillPresent = false;
    for (let i = 0; i < annotations.length; i += 1) {
      if (annotations[i]!.id === editing.id) {
        stillPresent = true;
        break;
      }
    }
    if (!stillPresent) setEditing(undefined);
  }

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
      let item: A | undefined;
      for (let i = 0; i < annotations.length; i += 1) {
        if (annotations[i]!.id === id) {
          item = annotations[i];
          break;
        }
      }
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
