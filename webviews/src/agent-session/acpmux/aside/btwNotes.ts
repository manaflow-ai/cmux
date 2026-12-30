import type { AcpmuxRow } from "../model";

export type BtwNote = {
  id: string;
  sessionId: string;
  question: string;
  harness?: string;
  at: number;
  anchorId?: string;
  answer?: string;
  error?: string;
  retry?(): void;
};
export type BtwRow = AcpmuxRow & { btw: BtwNote; dismissBtw(): void };
type Ask = (question: string, sessionId: string, harness?: string) => Promise<string>;

/// UI-only asides never join the agent's transcript, prompt history, queue or turn reducer.
/// A late answer belongs to its original chat and cannot resurrect a dismissed note.
export class BtwNotes {
  private notes: readonly BtwNote[] = [];
  private listeners = new Set<() => void>();
  private listenersSnapshot: (() => void)[] | null = null;
  private rendered = new WeakMap<BtwNote, BtwRow>();
  subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    this.listenersSnapshot = null;
    return () => {
      if (this.listeners.delete(listener)) this.listenersSnapshot = null;
    };
  };
  snapshot = () => this.notes;

  private indexOfNote(id: string): number {
    for (let i = 0; i < this.notes.length; i += 1) {
      if (this.notes[i]!.id === id) return i;
    }
    return -1;
  }

  ask(sessionId: string, question: string, anchor: AcpmuxRow | undefined, ask: Ask, harness?: string): void {
    const note: BtwNote = {
      id: `btw-${crypto.randomUUID()}`,
      sessionId,
      question,
      at: Date.now(),
      anchorId: anchor?.id,
    };
    if (harness) note.harness = harness;
    const next = this.notes.slice();
    next.push(note);
    this.set(next);
    // No side effect is deferred past a chat switch: ask captures and validates its source id.
    const run = () => {
      if (this.indexOfNote(note.id) < 0) return;
      this.finish(note.id, { answer: undefined, error: undefined, retry: undefined });
      Promise.resolve()
        .then(() => ask(question, sessionId, harness))
        .then(
          (answer) => this.finish(note.id, { answer }),
          (failure: unknown) => {
            const fields = failure as { code?: unknown; reason?: unknown } | null;
            const reason = fields?.reason ?? fields?.code;
            this.finish(note.id, {
              error: failure instanceof Error ? failure.message : "",
              // Trust spends its own gesture. Retry is a separate click so
              // the next inline request has a fresh one-use gesture too.
              retry: reason === "trust.pending" || reason === "trust.untrusted" ? run : undefined,
            });
          },
        );
    };
    run();
  }

  dismiss = (id: string): void => {
    const idx = this.indexOfNote(id);
    if (idx < 0) return;
    const next = this.notes.slice();
    next.splice(idx, 1);
    this.set(next);
  };

  private renderNote(note: BtwNote): AcpmuxRow {
    let row = this.rendered.get(note);
    if (!row) {
      row = {
        id: note.id,
        kind: "btw",
        at: note.at,
        version: note.answer !== undefined || note.error !== undefined ? 2 : 1,
        text: note.answer,
        btw: note,
        dismissBtw: () => this.dismiss(note.id),
      };
      this.rendered.set(note, row);
    }
    return row;
  }

  private insertSequential(rows: AcpmuxRow[], notes: readonly BtwNote[]): AcpmuxRow[] {
    const result = rows.slice();
    for (let n = 0; n < notes.length; n += 1) {
      const note = notes[n]!;
      const row = this.renderNote(note);
      let anchor = -1;
      if (note.anchorId !== undefined) {
        for (let i = 0; i < result.length; i += 1) {
          if (result[i]!.id === note.anchorId) {
            anchor = i;
            break;
          }
        }
      }
      // A collapsed/finished turn can remove the anchor: retain the ask's place by time.
      let at = anchor + 1;
      if (anchor < 0) {
        at = result.length;
        for (let i = 0; i < result.length; i += 1) {
          if (result[i]!.at > note.at) {
            at = i;
            break;
          }
        }
      }
      while (at < result.length && result[at]!.kind === "btw" && result[at]!.at <= note.at) at += 1;
      result.splice(at, 0, row);
    }
    return result;
  }

  rows(rows: AcpmuxRow[], sessionId: string | undefined, snapshot = this.notes): AcpmuxRow[] {
    if (snapshot.length === 0) return rows;
    let notes: BtwNote[] | undefined;
    for (let i = 0; i < snapshot.length; i += 1) {
      const note = snapshot[i]!;
      if (note.sessionId === sessionId) {
        if (!notes) notes = [note];
        else notes.push(note);
      }
    }
    if (!notes) return rows;

    const noteIds = new Set<string>();
    const anchorIndex = new Map<string, number>();
    for (const note of notes) {
      noteIds.add(note.id);
      if (note.anchorId !== undefined && !anchorIndex.has(note.anchorId)) anchorIndex.set(note.anchorId, -1);
    }
    for (const note of notes) {
      if ((note.anchorId !== undefined && noteIds.has(note.anchorId)) || !Number.isFinite(note.at)) {
        return this.insertSequential(rows, notes);
      }
    }

    // Single O(N) scan with zero per-row Map allocations: only resolves the <= M wanted anchor IDs.
    let remainingAnchors = anchorIndex.size;
    let monotonicAt = true;
    let prevAt = -Infinity;
    for (let i = 0; i < rows.length; i += 1) {
      const entry = rows[i]!;
      if (entry.kind === "btw") return this.insertSequential(rows, notes);
      if (remainingAnchors > 0 && anchorIndex.get(entry.id) === -1) {
        anchorIndex.set(entry.id, i);
        remainingAnchors -= 1;
      }
      if (monotonicAt) {
        if (!Number.isFinite(entry.at) || entry.at < prevAt) monotonicAt = false;
        else prevAt = entry.at;
      }
    }

    let hasUnanchored = false;
    let hasOutOfOrderAnchored = false;
    for (const note of notes) {
      const anchor = note.anchorId !== undefined ? (anchorIndex.get(note.anchorId) ?? -1) : -1;
      if (anchor < 0) {
        hasUnanchored = true;
      } else if (anchor + 1 < rows.length && note.at > rows[anchor + 1]!.at) {
        hasOutOfOrderAnchored = true;
      }
    }
    if (hasUnanchored && (!monotonicAt || hasOutOfOrderAnchored)) {
      return this.insertSequential(rows, notes);
    }

    const buckets = new Map<number, AcpmuxRow[]>();
    for (const note of notes) {
      const row = this.renderNote(note);
      const anchor = note.anchorId !== undefined ? (anchorIndex.get(note.anchorId) ?? -1) : -1;
      let slot: number;
      if (anchor >= 0) {
        slot = anchor + 1;
      } else {
        // First base row with entry.at > note.at (rows is monotonicAt here).
        let lo = 0;
        let hi = rows.length;
        while (lo < hi) {
          const mid = (lo + hi) >>> 1;
          if (rows[mid]!.at > note.at) hi = mid;
          else lo = mid + 1;
        }
        slot = lo;
      }
      const bucket = buckets.get(slot);
      if (!bucket) {
        buckets.set(slot, [row]);
      } else {
        let pos = bucket.length;
        while (pos > 0 && bucket[pos - 1]!.at > row.at) pos -= 1;
        bucket.splice(pos, 0, row);
      }
    }

    const result: AcpmuxRow[] = [];
    for (let i = 0; i <= rows.length; i += 1) {
      const bucket = buckets.get(i);
      if (bucket) {
        for (const item of bucket) result.push(item);
      }
      if (i < rows.length) result.push(rows[i]!);
    }
    return result;
  }

  private finish(id: string, result: Pick<BtwNote, "answer" | "error" | "retry">): void {
    const idx = this.indexOfNote(id);
    if (idx < 0) return;
    const next = this.notes.slice();
    next[idx] = { ...this.notes[idx]!, ...result };
    this.set(next);
  }
  private set(notes: readonly BtwNote[]): void {
    this.notes = notes;
    if (this.listeners.size === 0) return;
    if (this.listeners.size === 1) {
      this.listeners.values().next().value!();
      return;
    }
    if (this.listenersSnapshot === null) this.listenersSnapshot = Array.from(this.listeners);
    const snapshot = this.listenersSnapshot;
    for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
  }
}
