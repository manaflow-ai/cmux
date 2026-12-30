import { describe, expect, test } from "bun:test";
import { cardFitProblems } from "../src/agent-session/acpmux/cardFitCheck";

describe("Wave 140 120Hz perf optimizations", () => {
  test("cardFitProblems stays self-contained and returns no problems on an empty document", () => {
    const fakeDoc = {
      defaultView: {},
      querySelectorAll: () => [],
    } as unknown as Document;
    expect(cardFitProblems(fakeDoc)).toEqual([]);
    // Verify serialized function remains self-contained (used via Function/eval in browser tests)
    const src = cardFitProblems.toString();
    expect(src).toContain("CARD_CLASSES");
    expect(src).not.toContain("CARDS.split");
  });
});
