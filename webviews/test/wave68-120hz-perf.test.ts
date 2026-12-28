// l10n-allow-file: unit test fixtures.
import { describe, expect, test } from "bun:test";
import { autoSizeRowsOf } from "../src/agent-session/acpmux/autosize/autosizeModel";
import { GREW_FOR_MEMORY, SHRANK_IDLE } from "../src/agent-session/acpmux/autosize/autosizeModel.fixtures";
import type { ComposerAttachment } from "../src/agent-session/acpmux/attachments";
import { readNewFiles, sameNewFiles } from "../src/agent-session/acpmux/changes/gitWrite";
import { keptChips } from "../src/agent-session/acpmux/composer/keptAttachments";
import {
  actionableFacts,
  memoryCardState,
  memoryOfferFromRecord,
  memoryRequestFailed,
  memoryRequestStarted,
  settleMemoryOffer,
} from "../src/agent-session/acpmux/conversation/memoryInbox";
import {
  answerClaim,
  answeredAsks,
  askKey,
  claimAnswer,
  claimedReply,
  dismissAsk,
  dismissedAsks,
  resetAnswerClaims,
  setAnswerState,
  shownAsks,
  withAnswered,
} from "../src/agent-session/acpmux/conversation/waitingAskStore";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";

function makeAskRow(id: string, at: number, question: string): AcpmuxRow {
  return {
    id,
    kind: "message",
    version: 1,
    at,
    role: "assistant",
    text: question,
    nextStep: {
      ask: {
        question,
        options: [{ label: "Yes" }, { label: "No" }],
      },
    },
  } as unknown as AcpmuxRow;
}

describe("wave 68 120Hz single-pass ask, memory, attachment, autosize & gitWrite helpers", () => {
  test("waitingAskStore avoids intermediate filter/map allocations in hot ask paths", () => {
    resetAnswerClaims();
    const rowA = makeAskRow("r1", 1000, "Deploy now?");
    const rowB = makeAskRow("r2", 2000, "Run migrations?");
    const asks = [rowA, rowB];

    const origFilter = Array.prototype.filter;
    const origMap = Array.prototype.map;
    let filterCalls = 0;
    let mapCalls = 0;
    Array.prototype.filter = function (this: unknown[], ...args: Parameters<typeof origFilter>) {
      filterCalls += 1;
      return origFilter.apply(this, args);
    };
    Array.prototype.map = function (this: unknown[], ...args: Parameters<typeof origMap>) {
      mapCalls += 1;
      return origMap.apply(this, args);
    } as typeof origMap;

    try {
      const otherDismissed = dismissAsk("chat-other", "999\u0000Old?");
      expect(shownAsks(asks, otherDismissed)).toBe(asks);

      const dismissed = dismissAsk("chat-1", askKey(rowA));
      expect(shownAsks(asks, dismissed)).toEqual([rowB]);
      expect(dismissedAsks("chat-1")).toBe(dismissed);

      setAnswerState(askKey(rowA), { sending: "Yes" });
      expect(answeredAsks().has(askKey(rowA))).toBe(true);
      setAnswerState(askKey(rowB), { sent: "No" });
      expect(answeredAsks().size).toBe(2);
      setAnswerState(askKey(rowA), { failed: true });
      expect(answeredAsks().has(askKey(rowA))).toBe(false);
      expect(answeredAsks().has(askKey(rowB))).toBe(true);

      const merged = withAnswered(dismissed, answeredAsks());
      expect(merged.has(askKey(rowA))).toBe(true);
      expect(merged.has(askKey(rowB))).toBe(true);

      for (let i = 0; i < 105; i += 1) {
        claimAnswer(`${i}\u0000Question ${i}?`, `Answer ${i}`, 1000 + i);
      }
      expect(answerClaim("0\u0000Question 0?")).toBeUndefined();
      expect(answerClaim("104\u0000Question 104?")?.text).toBe("Answer 104");
      expect(claimedReply("> Question 104?\n\nAnswer 104")).toBe("Answer 104");

      expect(filterCalls).toBe(0);
      expect(mapCalls).toBe(0);
    } finally {
      Array.prototype.filter = origFilter;
      Array.prototype.map = origMap;
      resetAnswerClaims();
    }
  });

  test("dismissAsk keeps numeric chat ids when evicting past CHATS_CAP", () => {
    resetAnswerClaims();
    try {
      for (let i = 0; i < 102; i += 1) {
        dismissAsk(`chat-${i}`, `k-${i}`);
      }
      const numeric = dismissAsk("123", "k-num");
      expect(numeric.has("k-num")).toBe(true);
      expect(dismissedAsks("123").has("k-num")).toBe(true);
      expect(dismissedAsks("chat-0").size).toBe(0);
      expect(dismissedAsks("chat-101").has("k-101")).toBe(true);
    } finally {
      resetAnswerClaims();
    }
  });

  test("memoryInbox computes offer, state, and actionable facts with zero filter/map calls", () => {
    const origFilter = Array.prototype.filter;
    const origMap = Array.prototype.map;
    let filterCalls = 0;
    let mapCalls = 0;
    Array.prototype.filter = function (this: unknown[], ...args: Parameters<typeof origFilter>) {
      filterCalls += 1;
      return origFilter.apply(this, args);
    };
    Array.prototype.map = function (this: unknown[], ...args: Parameters<typeof origMap>) {
      mapCalls += 1;
      return origMap.apply(this, args);
    } as typeof origMap;

    try {
      const offer = memoryOfferFromRecord({
        offerId: "o1",
        file: "CLAUDE.md",
        facts: [" a ", "a", "", 42, "b", "c", "d"],
        heading: " ## Notes ",
        created: true,
      })!;
      expect(offer.facts).toEqual(["a", "b", "c"]);
      expect(offer.heading).toBe("## Notes");

      const busy = memoryRequestStarted(offer, ["a", "b"]);
      const failed = memoryRequestFailed(busy, ["b"], "disk full");
      const settled = settleMemoryOffer(failed, { offerId: "o1", accepted: ["a"], dismissed: ["c"] });
      const card = memoryCardState(settled);
      expect(card.accepted).toBe(1);
      expect(card.pending).toBe(1);
      expect(card.settled).toBe(false);
      expect(actionableFacts(card)).toEqual(["b"]);

      expect(filterCalls).toBe(0);
      expect(mapCalls).toBe(0);
    } finally {
      Array.prototype.filter = origFilter;
      Array.prototype.map = origMap;
    }
  });

  test("keptChips strips shell runs and transient video/transcript fields without flatMap/filter/map", () => {
    const attachments: ComposerAttachment[] = [
      { id: "1", kind: "file", name: "a.ts", path: "/a.ts" } as unknown as ComposerAttachment,
      { id: "2", kind: "file", name: "run", shellRun: { id: "s1" } } as unknown as ComposerAttachment,
      {
        id: "3",
        kind: "file",
        name: "clip.mp4",
        path: "/clip.mp4",
        video: { poster: "data:..." },
        transcript: "hello",
      } as unknown as ComposerAttachment,
    ];

    const origFlatMap = Array.prototype.flatMap;
    const origFilter = Array.prototype.filter;
    const origMap = Array.prototype.map;
    let calls = 0;
    Array.prototype.flatMap = function (this: unknown[], ...args: Parameters<typeof origFlatMap>) {
      calls += 1;
      return origFlatMap.apply(this, args);
    } as typeof origFlatMap;
    Array.prototype.filter = function (this: unknown[], ...args: Parameters<typeof origFilter>) {
      calls += 1;
      return origFilter.apply(this, args);
    };
    Array.prototype.map = function (this: unknown[], ...args: Parameters<typeof origMap>) {
      calls += 1;
      return origMap.apply(this, args);
    } as typeof origMap;

    try {
      const kept = keptChips(attachments);
      expect(kept).toHaveLength(2);
      expect(kept[0]).toBe(attachments[0]);
      expect(kept[1]!.id).toBe("3");
      expect((kept[1] as unknown as Record<string, unknown>).video).toBeUndefined();
      expect((kept[1] as unknown as Record<string, unknown>).transcript).toBeUndefined();
      expect(calls).toBe(0);
    } finally {
      Array.prototype.flatMap = origFlatMap;
      Array.prototype.filter = origFilter;
      Array.prototype.map = origMap;
    }
  });

  test("autoSizeRowsOf and gitWrite new-file helpers run single-pass without filter/map/every", () => {
    const origFilter = Array.prototype.filter;
    const origMap = Array.prototype.map;
    const origEvery = Array.prototype.every;
    let calls = 0;
    Array.prototype.filter = function (this: unknown[], ...args: Parameters<typeof origFilter>) {
      calls += 1;
      return origFilter.apply(this, args);
    };
    Array.prototype.map = function (this: unknown[], ...args: Parameters<typeof origMap>) {
      calls += 1;
      return origMap.apply(this, args);
    } as typeof origMap;
    Array.prototype.every = function (this: unknown[], ...args: Parameters<typeof origEvery>) {
      calls += 1;
      return origEvery.apply(this, args);
    } as typeof origEvery;

    try {
      expect(autoSizeRowsOf([])).toBeUndefined();
      expect(autoSizeRowsOf([{ bad: true }])).toBeUndefined();
      const parsed = autoSizeRowsOf([GREW_FOR_MEMORY, { bad: true }, SHRANK_IDLE]);
      expect(parsed).toHaveLength(2);
      expect(parsed![0]!.key).toBe(GREW_FOR_MEMORY.key);
      expect(parsed![1]!.key).toBe(SHRANK_IDLE.key);

      const newFiles = readNewFiles({
        files: [
          { path: "a.ts", status: "modified", additions: 1, deletions: 0 },
          { path: "b.ts", status: "untracked", additions: 5, deletions: 0 },
          { path: "c.ts", status: "untracked", additions: 2, deletions: 0 },
        ],
        untracked_skipped: 3,
      });
      expect(newFiles).toEqual({ paths: ["b.ts", "c.ts"], skipped: 3 });
      expect(sameNewFiles({ paths: [], skipped: 0 }, { paths: [], skipped: 0 })).toBe(true);
      expect(sameNewFiles({ paths: ["x.ts"], skipped: 0 }, { paths: ["x.ts"], skipped: 0 })).toBe(true);
      expect(sameNewFiles({ paths: ["b.ts", "c.ts"], skipped: 3 }, { paths: ["c.ts", "b.ts"], skipped: 3 })).toBe(true);
      expect(sameNewFiles({ paths: ["b.ts", "c.ts"], skipped: 3 }, { paths: ["c.ts", "d.ts"], skipped: 3 })).toBe(
        false,
      );

      expect(calls).toBe(0);
    } finally {
      Array.prototype.filter = origFilter;
      Array.prototype.map = origMap;
      Array.prototype.every = origEvery;
    }
  });
});
