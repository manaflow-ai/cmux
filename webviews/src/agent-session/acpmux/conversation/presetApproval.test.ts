// l10n-allow-file: test fixtures.
// A no-prompt preset's approval card state (presetApproval.ts), folded from acpmux's
// `preset_approval_request` and `preset_approval_decision` records by seq.
import { expect, test } from "bun:test";
import {
  PresetApprovalFold,
  presetApprovalAsk,
  presetApprovalDecision,
  presetApprovalFailed,
  presetApprovalSending,
  type PresetApprovalChange,
} from "./presetApproval";

const RECORD = {
  preset: "lane",
  digest: "d1",
  harness: "claude",
  model: "opus",
  policy: "approve-all",
  host: "build-linux-3",
};
const ask = (data: Record<string, unknown> = {}) => presetApprovalAsk({ ...RECORD, ...data })!;

test("a request record opens a card; one the card cannot answer is skipped", () => {
  expect(ask()).toEqual(RECORD);
  expect(presetApprovalAsk({ ...RECORD, effort: " ", description: "" })).toEqual(RECORD);
  for (const missing of ["preset", "digest", "harness", "policy"])
    expect(presetApprovalAsk({ ...RECORD, [missing]: undefined })).toBeUndefined();
  expect(presetApprovalDecision({ preset: "lane", digest: "d1", outcome: "maybe" })).toBeUndefined();
  const fold = new PresetApprovalFold();
  const opened = fold.request(4, 40, ask());
  expect(opened).toEqual({ removed: [], cards: [{ rowId: "preset-approval-4", ask: ask(), seq: 4, at: 40 }] });
  expect(fold.outcome("preset-approval-4")).toBeUndefined();
});

/// The key's cards as row, outcome pairs.
const shown = (change: PresetApprovalChange) => change.cards.map((card) => [card.rowId, card.outcome]);

test("a later decision for its preset and digest closes the card; a request after it opens a new one", () => {
  const fold = new PresetApprovalFold();
  fold.request(4, 40, ask());
  // The agent tried again before the person answered: the same card.
  expect(shown(fold.request(6, 60, ask()))).toEqual([["preset-approval-4", undefined]]);
  expect(shown(fold.decide(9, { preset: "lane", digest: "d1", outcome: "approved" }))).toEqual([
    ["preset-approval-4", "approved"],
  ]);
  expect(fold.outcome("preset-approval-4")).toBe("approved");
  // The same record read again changes nothing.
  expect(shown(fold.decide(9, { preset: "lane", digest: "d1", outcome: "approved" }))).toEqual([
    ["preset-approval-4", "approved"],
  ]);
  expect(shown(fold.request(12, 120, ask()))).toEqual([
    ["preset-approval-4", "approved"],
    ["preset-approval-12", undefined],
  ]);
});

test("a decision for another digest or preset leaves the card open", () => {
  const fold = new PresetApprovalFold();
  fold.request(4, 40, ask());
  expect(shown(fold.request(5, 50, ask({ digest: "d2" })))).toEqual([["preset-approval-5", undefined]]);
  expect(shown(fold.decide(7, { preset: "lane", digest: "d2", outcome: "declined" }))).toEqual([
    ["preset-approval-5", "declined"],
  ]);
  expect(fold.decide(8, { preset: "other", digest: "d1", outcome: "approved" }).cards).toEqual([]);
  expect(fold.outcome("preset-approval-4")).toBeUndefined();
  expect(fold.outcome("preset-approval-5")).toBe("declined");
});

test("records read out of order settle the card the same way", () => {
  const fold = new PresetApprovalFold();
  // A later page first: the decision at 9, then the request at 4 it answered.
  fold.decide(9, { preset: "lane", digest: "d1", outcome: "declined" });
  expect(shown(fold.request(4, 40, ask()))).toEqual([["preset-approval-4", "declined"]]);
  // A request after the decision is still open.
  expect(fold.outcome(fold.request(11, 110, ask()).cards[1].rowId)).toBeUndefined();
  fold.clear();
  expect(shown(fold.request(4, 40, ask()))).toEqual([["preset-approval-4", undefined]]);
});

test("request 12, then request 4, then a decline at 9: a declined card at 4 and an open card at 12", () => {
  const fold = new PresetApprovalFold();
  expect(shown(fold.request(12, 120, ask()))).toEqual([["preset-approval-12", undefined]]);
  // The older request joins the same card, which now starts at 4.
  const joined = fold.request(4, 40, ask());
  expect(joined.removed).toEqual(["preset-approval-12"]);
  expect(shown(joined)).toEqual([["preset-approval-4", undefined]]);
  // The decline read late falls between them: the card splits.
  const split = fold.decide(9, { preset: "lane", digest: "d1", outcome: "declined" });
  expect(split.removed).toEqual([]);
  expect(split.cards).toEqual([
    { rowId: "preset-approval-4", ask: ask(), seq: 4, at: 40, outcome: "declined" },
    { rowId: "preset-approval-12", ask: ask(), seq: 12, at: 120 },
  ]);
  expect(fold.outcome("preset-approval-4")).toBe("declined");
  expect(fold.outcome("preset-approval-12")).toBeUndefined();
});

test("a refused answer keeps the card open with acpmux's message; the next answer clears it", () => {
  const sending = presetApprovalSending({ ask: ask() }, "approved");
  expect(sending.busy).toBe("approved");
  const failed = presetApprovalFailed(sending, "preset lane changed");
  expect(failed).toEqual({ ask: ask(), error: "preset lane changed" });
  expect(presetApprovalSending(failed, "declined")).toEqual({ ask: ask(), busy: "declined" });
});

test("two-pointer reconcile and binary-search insert match reference quadratic fold across edge cases and fuzz", () => {
  class ReferenceFold {
    private readonly requests = new Map<string, { seq: number; at: number; ask: ReturnType<typeof ask> }[]>();
    private readonly decisions = new Map<string, { seq: number; outcome: "approved" | "declined" }[]>();
    private readonly shown = new Map<string, string[]>();
    private readonly cards = new Map<string, PresetApprovalChange["cards"][number]>();

    private keyOf(x: { preset: string; digest: string }) {
      return JSON.stringify([x.preset, x.digest]);
    }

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

    request(seq: number, at: number, a: ReturnType<typeof ask>): PresetApprovalChange {
      const key = this.keyOf(a);
      const held = this.requests.get(key) ?? [];
      const kept = held.filter((each) => each.seq !== seq);
      this.requests.set(
        key,
        [...kept, { seq, at, ask: a }].sort((x, y) => x.seq - y.seq),
      );
      return this.reconcile(key);
    }

    decide(seq: number, d: { preset: string; digest: string; outcome: "approved" | "declined" }): PresetApprovalChange {
      const key = this.keyOf(d);
      const held = this.decisions.get(key) ?? [];
      if (held.some((each) => each.seq === seq))
        return { removed: [], cards: (this.shown.get(key) ?? []).flatMap((id) => this.cards.get(id) ?? []) };
      this.decisions.set(
        key,
        [...held, { seq, outcome: d.outcome }].sort((x, y) => x.seq - y.seq),
      );
      return this.reconcile(key);
    }

    outcome(rowId: string) {
      return this.cards.get(rowId)?.outcome;
    }

    private reconcile(key: string): PresetApprovalChange {
      const requests = this.requests.get(key) ?? [];
      const decided = this.decisions.get(key) ?? [];
      const groups: (typeof requests)[] = [];
      for (const req of requests) {
        const group = groups.at(-1);
        const last = group?.at(-1);
        if (group && last && !decided.some((dec) => dec.seq > last.seq && dec.seq < req.seq)) group.push(req);
        else groups.push([req]);
      }
      const cards = groups.map((group) => {
        const last = group.at(-1)!;
        const outcome = decided.find((dec) => dec.seq > last.seq)?.outcome;
        return {
          rowId: `preset-approval-${group[0]!.seq}`,
          ask: last.ask,
          seq: group[0]!.seq,
          at: group[0]!.at,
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

  const fast = new PresetApprovalFold();
  const ref = new ReferenceFold();

  // Edge cases: duplicate seq overwrite on request, duplicate seq ignore on decision,
  // boundary seq equality between request and decision, multiple decisions between two requests, forgetFrom.
  const ops: (() => [PresetApprovalChange, PresetApprovalChange])[] = [
    () => [
      fast.decide(10, { preset: "lane", digest: "d1", outcome: "approved" }),
      ref.decide(10, { preset: "lane", digest: "d1", outcome: "approved" }),
    ],
    () => [fast.request(10, 100, ask({ description: "v1" })), ref.request(10, 100, ask({ description: "v1" }))],
    () => [fast.request(10, 101, ask({ description: "v2" })), ref.request(10, 101, ask({ description: "v2" }))],
    () => [
      fast.decide(10, { preset: "lane", digest: "d1", outcome: "declined" }),
      ref.decide(10, { preset: "lane", digest: "d1", outcome: "declined" }),
    ],
    () => [
      fast.decide(15, { preset: "lane", digest: "d1", outcome: "declined" }),
      ref.decide(15, { preset: "lane", digest: "d1", outcome: "declined" }),
    ],
    () => [
      fast.decide(16, { preset: "lane", digest: "d1", outcome: "approved" }),
      ref.decide(16, { preset: "lane", digest: "d1", outcome: "approved" }),
    ],
    () => [fast.request(20, 200, ask()), ref.request(20, 200, ask())],
  ];
  for (const op of ops) {
    const [a, b] = op();
    expect(a).toEqual(b);
  }

  // Deterministic pseudo-random fuzz across out-of-order requests, decisions, duplicates, and forgetFrom.
  let seed = 0x12345678;
  const next = () => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return seed;
  };
  const keys = [
    { preset: "lane", digest: "d1" },
    { preset: "lane", digest: "d2" },
  ];
  for (let step = 0; step < 400; step += 1) {
    const k = keys[next() % keys.length]!;
    const kind = next() % 12;
    const seq = (next() % 120) + 1;
    if (kind === 0) {
      fast.forgetFrom(seq);
      ref.forgetFrom(seq);
    } else if (kind < 7) {
      const a = ask({ ...k, description: `step-${step}` });
      expect(fast.request(seq, seq * 10, a)).toEqual(ref.request(seq, seq * 10, a));
    } else {
      const outcome = (next() & 1) === 0 ? "approved" : "declined";
      expect(fast.decide(seq, { ...k, outcome })).toEqual(ref.decide(seq, { ...k, outcome }));
    }
    for (let checkSeq = 1; checkSeq <= 20; checkSeq += 1) {
      const rowId = `preset-approval-${checkSeq}`;
      expect(fast.outcome(rowId)).toBe(ref.outcome(rowId));
    }
  }
});
