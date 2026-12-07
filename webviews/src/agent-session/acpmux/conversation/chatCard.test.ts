import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { chatCardFallback, chatCardMarkdown, isChatCardFence, parseChatCard } from "./chatCard";

type Vector = { name: string; body: string; card: string | null; fallback?: string; refusal?: string };
const vectors: { cases: Vector[] } = JSON.parse(
  readFileSync(join(import.meta.dir, "../../../../../schemas/chat-card/vectors.json"), "utf8"),
);

describe("chat card", () => {
  test("reads every shared vector as the Mac, the iPhone and the CLI do", () => {
    expect(vectors.cases.length).toBeGreaterThanOrEqual(20);
    for (const vector of vectors.cases) {
      const result = parseChatCard(vector.body);
      if (vector.card === null) {
        expect({ name: vector.name, refusal: result.ok ? "accepted" : result.refusal }).toEqual({
          name: vector.name,
          refusal: vector.refusal!,
        });
      } else {
        expect(result.ok).toBe(true);
        if (!result.ok) continue;
        expect(result.card.card).toBe(vector.card as typeof result.card.card);
        expect({ name: vector.name, fallback: chatCardMarkdown(result.card) }).toEqual({
          name: vector.name,
          fallback: vector.fallback!,
        });
      }
    }
  });

  test("only the exact info string is a card fence", () => {
    expect(isChatCardFence("cmux-card")).toBe(true);
    expect(isChatCardFence(" cmux-card ")).toBe(true);
    expect(isChatCardFence("json")).toBe(false);
    expect(isChatCardFence("cmux-cards")).toBe(false);
  });

  test("a refused body has no fallback, so it stays code", () => {
    expect(
      chatCardFallback(
        '{"card":"question","id":"q","question":"Which color?","reason":"taste","options":[{"label":"Red"},{"label":"Blue"}]}',
      ),
    ).toBeUndefined();
  });
});
