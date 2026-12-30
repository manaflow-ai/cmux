// Event-driven hide-snapshot gate and separate warm-tab idle retention policy for hidden transcript rows.
//
// Two independent invariants live here so neither conflates with the other:
// 1. Snapshot safety (event-driven, zero wall-clock assumptions): while a registered hide-snapshot owner
//    (chatSnapshot/live.ts) has not signaled completion for the current hidden transition, or an explicit
//    snapshot hold is active, hidden row release waits for the owner completion signal.
// 2. Warm-tab idle retention (product memory policy): once snapshots are complete, a cancellation-aware
//    retention timer keeps recently hidden tabs warm for WARM_TAB_RETENTION_MS across quick tab switches
//    before reclaiming mounted DOM rows from genuinely idle background tabs.

/** Custom window event dispatched by useHiddenRelease when released transcript rows remount. */
export const TRANSCRIPT_ROWS_RESTORED_EVENT = "cmux-transcript-rows-restored";

/**
 * Product idle-memory retention window for recently hidden chat tabs: keeps mounted DOM rows warm
 * across short tab bounces while genuinely idle hidden tabs still reclaim DOM/JS memory.
 * Snapshot safety is enforced separately by the event-driven hide-snapshot gate below.
 */
export const WARM_TAB_RETENTION_MS = 20_000;

export interface RetentionTimer {
  schedule(callback: () => void, delayMs: number): () => void;
}

export interface HiddenReleasePolicy {
  readonly retentionMs: number;
  readonly timer: RetentionTimer;
}

type SnapshotGate = {
  owners: number;
  inFlight: number;
  hideCompleted: boolean;
  waiters: Set<() => void>;
};

const snapshotGates = new WeakMap<Document, SnapshotGate>();
const documentPolicies = new WeakMap<Document, HiddenReleasePolicy>();

function gateOf(doc: Document): SnapshotGate {
  let gate = snapshotGates.get(doc);
  if (!gate) {
    gate = { owners: 0, inFlight: 0, hideCompleted: false, waiters: new Set() };
    snapshotGates.set(doc, gate);
  }
  return gate;
}

function isGateOpen(gate: SnapshotGate): boolean {
  return gate.inFlight === 0 && (gate.owners === 0 || gate.hideCompleted);
}

function flushGateIfOpen(gate: SnapshotGate): void {
  if (!isGateOpen(gate) || gate.waiters.size === 0) return;
  const ready = [...gate.waiters];
  gate.waiters.clear();
  for (const run of ready) run();
}

/** Registers a hide-snapshot owner (such as chatSnapshot/live.ts) on `doc`. */
export function registerHideSnapshotOwner(doc: Document): () => void {
  const gate = gateOf(doc);
  gate.owners += 1;
  gate.hideCompleted = false;
  let active = true;
  return () => {
    if (!active) return;
    active = false;
    gate.owners = Math.max(0, gate.owners - 1);
    flushGateIfOpen(gate);
  };
}

/** Resets the per-hide completion marker when `doc` becomes visible again. */
export function markDocumentVisibleForSnapshots(doc: Document): void {
  const gate = snapshotGates.get(doc);
  if (gate) gate.hideCompleted = false;
}

/** Marks the current snapshot dirty after a DOM change so the next hide waits for a fresh snapshot pass. */
export function invalidateHideSnapshot(doc: Document): void {
  const gate = snapshotGates.get(doc);
  if (gate) gate.hideCompleted = false;
}

/** Signals that the hide-snapshot owner finished capturing (or skipping an up-to-date) snapshot for this hide. */
export function completeHideSnapshot(doc: Document): void {
  const gate = gateOf(doc);
  gate.hideCompleted = true;
  flushGateIfOpen(gate);
}

/** Holds transcript row release while an async snapshot capture is in flight; returns a one-shot release handle. */
export function holdRowsForSnapshot(doc: Document): () => void {
  const gate = gateOf(doc);
  gate.inFlight += 1;
  let held = true;
  return () => {
    if (!held) return;
    held = false;
    gate.inFlight = Math.max(0, gate.inFlight - 1);
    flushGateIfOpen(gate);
  };
}

/**
 * Runs `onReady` once all registered hide-snapshot owners and active snapshot holds on `doc` have
 * signaled completion. Returns a cancellation handle that drops the wait if the tab returns first.
 */
export function whenHideSnapshotReady(doc: Document, onReady: () => void): () => void {
  const gate = snapshotGates.get(doc);
  if (!gate || isGateOpen(gate)) {
    onReady();
    return () => {};
  }
  gate.waiters.add(onReady);
  return () => {
    gate.waiters.delete(onReady);
  };
}

/** Cancellation-aware timer for the product warm-tab idle retention window. */
export function createWarmTabRetentionTimer(view?: Window | null): RetentionTimer {
  const set = view ? view.setTimeout.bind(view) : setTimeout;
  const clear = view ? view.clearTimeout.bind(view) : clearTimeout;
  return {
    schedule(callback, delayMs) {
      let cancelled = false;
      const handle = set(() => {
        if (cancelled) return;
        callback();
      }, delayMs);
      return () => {
        cancelled = true;
        clear(handle);
      };
    },
  };
}

/** Sets a document-scoped warm-tab retention policy (e.g. virtual-clock tests) and returns a restore cleanup. */
export function setHiddenReleasePolicy(doc: Document, policy: HiddenReleasePolicy | undefined): () => void {
  const previous = documentPolicies.get(doc);
  if (policy) documentPolicies.set(doc, policy);
  else documentPolicies.delete(doc);
  return () => {
    if (previous) documentPolicies.set(doc, previous);
    else documentPolicies.delete(doc);
  };
}

/** Resolves the active warm-tab idle retention policy for `doc`. */
export function resolveHiddenReleasePolicy(doc: Document): HiddenReleasePolicy {
  return (
    documentPolicies.get(doc) ?? {
      retentionMs: WARM_TAB_RETENTION_MS,
      timer: createWarmTabRetentionTimer(doc.defaultView),
    }
  );
}
