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
  private rendered = new WeakMap<BtwNote, BtwRow>();
  subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  };
  snapshot = () => this.notes;

  ask(sessionId: string, question: string, anchor: AcpmuxRow | undefined, ask: Ask, harness?: string): void {
    const note: BtwNote = {
      id: `btw-${crypto.randomUUID()}`,
      sessionId,
      question,
      ...(harness ? { harness } : {}),
      at: Date.now(),
      anchorId: anchor?.id,
    };
    this.set([...this.notes, note]);
    // No side effect is deferred past a chat switch: ask captures and validates its source id.
    const run = () => {
      if (!this.notes.some((entry) => entry.id === note.id)) return;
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
    this.set(this.notes.filter((note) => note.id !== id));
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
    const result = [...rows];
    for (const note of notes) {
      const row = this.renderNote(note);
      const anchor = result.findIndex((entry) => entry.id === note.anchorId);
      // A collapsed/finished turn can remove the anchor: retain the ask's place by time.
      let at = anchor < 0 ? result.findIndex((entry) => entry.at > note.at) : anchor + 1;
      if (at < 0) at = result.length;
      while (at < result.length && result[at].kind === "btw" && result[at].at <= note.at) at++;
      result.splice(at, 0, row);
    }
    return result;
  }

  rows(rows: AcpmuxRow[], sessionId: string | undefined, snapshot = this.notes): AcpmuxRow[] {
    const notes = snapshot.filter((note) => note.sessionId === sessionId);
    if (!notes.length) return rows;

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
    if (!this.notes.some((note) => note.id === id)) return;
    this.set(this.notes.map((note) => (note.id === id ? { ...note, ...result } : note)));
  }
  private set(notes: readonly BtwNote[]): void {
    this.notes = notes;
    for (const listener of this.listeners) listener();
  }
}
