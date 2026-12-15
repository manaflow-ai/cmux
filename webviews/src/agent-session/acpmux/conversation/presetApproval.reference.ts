/// PresetApprovalFold before #84048 (filter + re-sort per record, O(R*D) reconcile), kept unchanged as
/// the differential test oracle for presetApproval.property.test.ts. Test-only: nothing in the app
/// imports it.
import type {
  PresetApprovalAsk,
  PresetApprovalCardState,
  PresetApprovalChange,
  PresetApprovalOutcome,
} from "./presetApproval";

const keyOf = (ask: { preset: string; digest: string }) => JSON.stringify([ask.preset, ask.digest]);

/// One chat's approval cards, folded from their records in any order. A key's requests in seq order
/// make one card until a decision of that key lies between two of them; the first decision after a
/// card's last request closes it. Each record recomputes its key's cards from every record held, so
/// a record read late (an older page) joins or splits cards the same way as in order. A card's row
/// is named by its first request's seq.
export class PresetApprovalFoldReference {
  private readonly requests = new Map<string, { seq: number; at: number; ask: PresetApprovalAsk }[]>();
  private readonly decisions = new Map<string, { seq: number; outcome: PresetApprovalOutcome }[]>();
  /// The rows last reported for each key, and every card by row.
  private readonly shown = new Map<string, string[]>();
  private readonly cards = new Map<string, PresetApprovalCardState>();

  clear(): void {
    this.requests.clear();
    this.decisions.clear();
    this.shown.clear();
    this.cards.clear();
  }

  /// Forgets the requests and decisions at or after `seq`, keeping the older ones: a rebuild that
  /// folds again from `seq` (direct.ts `rebuild` past a cut) reads those records again, and a
  /// decision among them settles a request older than `seq`, whose card stays drawn above.
  forgetFrom(seq: number): void {
    for (const [key, held] of this.requests)
      this.requests.set(
        key,
        held.filter((each) => each.seq < seq),
      );
    for (const [key, held] of this.decisions)
      this.decisions.set(
        key,
        held.filter((each) => each.seq < seq),
      );
  }

  /// A request record at `seq` (its time `at`).
  request(seq: number, at: number, ask: PresetApprovalAsk): PresetApprovalChange {
    const key = keyOf(ask);
    const held = this.requests.get(key) ?? [];
    const kept = held.filter((each) => each.seq !== seq);
    this.requests.set(
      key,
      [...kept, { seq, at, ask }].sort((a, b) => a.seq - b.seq),
    );
    return this.reconcile(key);
  }

  /// A decision record at `seq`.
  decide(
    seq: number,
    decision: { preset: string; digest: string; outcome: PresetApprovalOutcome },
  ): PresetApprovalChange {
    const key = keyOf(decision);
    const held = this.decisions.get(key) ?? [];
    if (held.some((each) => each.seq === seq)) return { removed: [], cards: this.cardsOf(key) };
    this.decisions.set(
      key,
      [...held, { seq, outcome: decision.outcome }].sort((a, b) => a.seq - b.seq),
    );
    return this.reconcile(key);
  }

  /// A card's outcome, by its row.
  outcome(rowId: string): PresetApprovalOutcome | undefined {
    return this.cards.get(rowId)?.outcome;
  }

  private cardsOf(key: string): PresetApprovalCardState[] {
    return (this.shown.get(key) ?? []).flatMap((id) => this.cards.get(id) ?? []);
  }

  private reconcile(key: string): PresetApprovalChange {
    const requests = this.requests.get(key) ?? [];
    const decided = this.decisions.get(key) ?? [];
    const groups: (typeof requests)[] = [];
    for (const request of requests) {
      const group = groups.at(-1);
      const last = group?.at(-1);
      if (group && last && !decided.some((decision) => decision.seq > last.seq && decision.seq < request.seq))
        group.push(request);
      else groups.push([request]);
    }
    const cards = groups.map((group): PresetApprovalCardState => {
      const last = group.at(-1)!;
      const outcome = decided.find((decision) => decision.seq > last.seq)?.outcome;
      return {
        rowId: `preset-approval-${group[0].seq}`,
        ask: last.ask,
        seq: group[0].seq,
        at: group[0].at,
        ...(outcome ? { outcome } : {}),
      };
    });
    const ids = new Set(cards.map((card) => card.rowId));
    const removed = (this.shown.get(key) ?? []).filter((id) => !ids.has(id));
    for (const id of removed) this.cards.delete(id);
    for (const card of cards) this.cards.set(card.rowId, card);
    this.shown.set(key, [...ids]);
    return { removed, cards };
  }
}
