import { describe, expect, test } from "bun:test";
import {
  isMixedToolRun,
  mainToolRunCategory,
  toolRunCategories,
  toolRunPhrases,
  toolRunSummary,
} from "../src/agent-session/acpmux/conversation/toolRunSummary";
import type { Translate } from "../src/agent-session/acpmux/i18n";
import type { AcpmuxActivity } from "../src/agent-session/acpmux/model";
import { cardAnswer, cardState, nextUnanswered, unansweredItems } from "../src/agent-session/acpmux/question/cardState";
import type { AgentQuestion } from "../src/agent-session/acpmux/question/model";
import { normalizeRunSnapshot, type RunApiSnapshot } from "../src/agent-session/acpmux/run-board/runApi";

const t = ((key: string, params?: Record<string, string | number>) => {
  if (key === "toolRun.and") return " and ";
  if (key === "toolRun.separator") return ", ";
  if (key === "toolRun.serialAnd") return ", and ";
  const n = params?.n;
  return n !== undefined ? `${key}(${n})` : key;
}) as Translate;

function toolActivity(id: string, kind: string, path?: string): AcpmuxActivity {
  return {
    kind: "tool",
    text: "Step",
    tool: {
      id,
      title: "Step",
      kind,
      status: "completed",
      ...(path ? { locations: [{ path }] } : {}),
    },
  } as AcpmuxActivity;
}

describe("Wave 63 — Single-pass toolRunSummary, O(A+F) runApi, and allocation-free question cardState", () => {
  test("toolRunSummary: single-pass categories/main/mixed/summary/phrases with 0 Array.filter calls", () => {
    const items: AcpmuxActivity[] = [
      toolActivity("t1", "read", "a.ts"),
      toolActivity("t2", "read", "b.ts"),
      toolActivity("t3", "execute"),
      toolActivity("t4", "execute"),
      toolActivity("t5", "search"),
      toolActivity("t6", "fetch"),
      toolActivity("t7", "edit", "c.ts"),
    ];
    const origFilter = Array.prototype.filter;
    const origMap = Array.prototype.map;
    let filters = 0;
    let maps = 0;
    Array.prototype.filter = function (this: unknown[], cb: Parameters<typeof origFilter>[0], thisArg?: unknown) {
      filters += 1;
      return origFilter.call(this, cb, thisArg);
    } as typeof Array.prototype.filter;
    Array.prototype.map = function (this: unknown[], cb: Parameters<typeof origMap>[0], thisArg?: unknown) {
      maps += 1;
      return origMap.call(this, cb, thisArg);
    } as typeof Array.prototype.map;
    try {
      expect(toolRunCategories(items)).toEqual(["read", "ran", "searched", "web", "edited"]);
      expect(mainToolRunCategory(items)).toBe("edited");
      expect(isMixedToolRun(items)).toBe(true);
      expect(isMixedToolRun([items[0]!, items[4]!])).toBe(false);
      expect(maps).toBe(0);
      expect(filters).toBe(0);

      const summary = toolRunSummary(t, items);
      expect(summary).toContain("ToolRun.ran.other(2)");
      expect(summary).toContain("toolRun.edited.one");
      expect(summary).toContain("toolRun.otherActions(4)");
      const phrases = toolRunPhrases(t, items);
      expect(phrases.length).toBe(5);
      expect(filters).toBe(0);
    } finally {
      Array.prototype.filter = origFilter;
      Array.prototype.map = origMap;
    }
  });

  test("runApi.normalizeRunSnapshot: groups artifacts in O(A+F) with 0 Array.filter calls", () => {
    const attempts = Array.from({ length: 20 }, (_, i) => ({
      id: `att-${i}`,
      ordinal: i,
      status: "completed",
      result: { label: `Attempt ${i}` },
    }));
    const artifacts = Array.from({ length: 60 }, (_, i) => ({
      id: `art-${i}`,
      attemptId: `att-${i % 20}`,
      name: `artifact-${i}.patch`,
      sizeBytes: 128,
      digest: `sha256:${i}`,
      uri: `https://example.com/art-${i}`,
    }));
    const snapshot: RunApiSnapshot = {
      run: {
        id: "run-12345678",
        recipe: "review",
        desiredAttempts: 20,
        status: "completed",
        source: { repository: "manaflow-ai/cmux" },
      },
      attempts,
      artifacts,
    };
    const origFilter = Array.prototype.filter;
    let filters = 0;
    Array.prototype.filter = function (this: unknown[], cb: Parameters<typeof origFilter>[0], thisArg?: unknown) {
      filters += 1;
      return origFilter.call(this, cb, thisArg);
    } as typeof Array.prototype.filter;
    try {
      const board = normalizeRunSnapshot(snapshot);
      expect(filters).toBe(0);
      expect(board.attempts.length).toBe(20);
      expect(board.attempts[0]!.artifacts.length).toBe(3);
      expect(board.attempts[19]!.artifacts.length).toBe(3);
    } finally {
      Array.prototype.filter = origFilter;
    }
  });

  test("question/cardState: unansweredItems and nextUnanswered run with 0 .map/.filter/.flatMap calls and cardAnswer preserves option order", () => {
    const question: AgentQuestion = {
      id: "q-1",
      source: { harness: "claude", session: "s-1" },
      state: { kind: "pending" },
      items: [
        {
          id: "i-0",
          prompt: "First?",
          multiSelect: true,
          allowsOther: true,
          options: Array.from({ length: 8 }, (_, k) => ({ id: `o-${k}`, label: `Option ${k}` })),
        },
        {
          id: "i-1",
          prompt: "Second?",
          multiSelect: false,
          allowsOther: true,
          options: [{ id: "yes", label: "Yes" }],
        },
        {
          id: "i-2",
          prompt: "Third?",
          multiSelect: false,
          allowsOther: false,
          options: [{ id: "a", label: "A" }],
        },
      ],
    };
    const base = cardState(question);
    const state = {
      ...base,
      activeItem: 1,
      chosen: { "i-0": ["o-6", "o-1", "o-3", "o-5", "o-7", "missing"] },
      otherDrafts: { "i-1": "   " },
    };
    const answer = cardAnswer(state);
    expect(answer.selections["i-0"]?.optionIDs).toEqual(["o-1", "o-3", "o-5", "o-6", "o-7"]);

    const origMap = Array.prototype.map;
    const origFilter = Array.prototype.filter;
    const origFlatMap = Array.prototype.flatMap;
    let calls = 0;
    Array.prototype.map = function (this: unknown[], cb: Parameters<typeof origMap>[0], thisArg?: unknown) {
      calls += 1;
      return origMap.call(this, cb, thisArg);
    } as typeof Array.prototype.map;
    Array.prototype.filter = function (this: unknown[], cb: Parameters<typeof origFilter>[0], thisArg?: unknown) {
      calls += 1;
      return origFilter.call(this, cb, thisArg);
    } as typeof Array.prototype.filter;
    Array.prototype.flatMap = function (this: unknown[], cb: Parameters<typeof origFlatMap>[0], thisArg?: unknown) {
      calls += 1;
      return origFlatMap.call(this, cb, thisArg);
    } as typeof Array.prototype.flatMap;
    try {
      expect(unansweredItems(state)).toEqual([1, 2]);
      expect(nextUnanswered(state)).toBe(2);
      expect(nextUnanswered({ ...state, activeItem: 2 })).toBe(1);
      expect(calls).toBe(0);
    } finally {
      Array.prototype.map = origMap;
      Array.prototype.filter = origFilter;
      Array.prototype.flatMap = origFlatMap;
    }
  });
});
