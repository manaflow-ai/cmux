import { describe, expect, test } from "bun:test";
import { newTabChipSnapshot, newTabStart } from "../src/agent-session/acpmux/newtab/chipDefaults";
import { answerFromOutcome } from "../src/agent-session/acpmux/question/record";
import { firstLoadFields } from "../src/agent-session/acpmux/firstLoadWatch";
import { Stabilizer } from "../src/agent-session/acpmux/stableProps";
import { dedupeAccountsByEmail } from "../src/pages/shared/dedupeAccountsByEmail";
import {
  dedupe as dedupeStatus,
  hostRecoveryItem,
  nextWake,
  readComposerStatus,
  shown as shownStatus,
  withPauseReason,
  worstLevel,
} from "../src/agent-session/acpmux/composerStatusModel";
import { insetCrop, sampleBoxes, targetList } from "../src/layout/boxSample";
import {
  configureAgentSignature,
  resetAgentSignatures,
} from "../src/agent-session/acpmux/conversation/agentSignatureModel";
import { ScheduledBook } from "../src/pages/home-channels/scheduled";
import type { PageClient } from "../src/pages/shared/pageClient";
import { fuzzyFilter } from "../src/viewer-empty/fuzzy";
import { JSDOM } from "jsdom";

describe("Wave 7C runtime hot-path optimizations", () => {
  test("chipDefaults indexed lookups resolve newTabStart and newTabChipSnapshot", () => {
    const baseSnapshot = {
      catalog: [{ id: "claude", name: "Claude Code", models: [{ id: "opus", name: "Opus" }] }],
      rows: [],
      summary: { sessionId: "", turnCount: 0, harness: "claude", model: "default" },
    } as never;
    const started = newTabStart(
      { catalog: [{ id: "claude", name: "Claude Code", models: [] }], rows: [] } as never,
      [{ id: "claude", name: "Claude Code" }] as never,
      undefined,
      undefined,
      { harness: "claude", model: "opus" },
      true,
    );
    expect(started.harness).toBe("claude");

    const chipped = newTabChipSnapshot(baseSnapshot, {
      provisional: false,
      harnesses: [
        {
          id: "claude",
          name: "Claude Code",
          brand: "claude",
          acpmuxHarness: "claude",
          installed: true,
          pickable: true,
          defaultModel: "opus-next",
          models: [{ id: "opus-next", name: "Opus Next" } as never],
        },
      ],
    });
    expect(chipped.summary?.model).toBe("opus-next");
  });

  test("question/record answerFromOutcome indexed checks handle ACP and Codex answers", () => {
    const acpQuestion = {
      source: { harness: "acp" },
      items: [{ id: "q1", prompt: "Allow?", options: [{ id: "allow", label: "Allow" }] }],
    } as never;
    expect(answerFromOutcome(acpQuestion, { outcome: "selected", optionId: "allow" })).toEqual({
      selections: { q1: { optionIDs: ["allow"] } },
    });
    expect(answerFromOutcome(acpQuestion, { outcome: "selected", optionId: "nope" })).toBeUndefined();

    const codexQuestion = {
      source: { harness: "codex" },
      items: [{ id: "q1", prompt: "Pick", options: [{ id: "o1", label: "Yes" }] }],
    } as never;
    expect(
      answerFromOutcome(codexQuestion, {
        outcome: "selected",
        _meta: { updatedInput: { answers: { q1: { answers: ["Yes", 42] } } } },
      }),
    ).toEqual({
      selections: { q1: { optionIDs: ["o1"] } },
    });
  });

  test("firstLoadFields indexed scan computes seen shifts and copy flag", () => {
    const fields = firstLoadFields(
      [
        {
          t: 100,
          copyShown: true,
          rows: [{ id: "r1", top: 10, key: "a" }],
          composer: { top: 500, height: 60 },
          scrollTop: 0,
        },
        {
          t: 220,
          copyShown: false,
          rows: [{ id: "r1", top: 30, key: "a" }],
          composer: { top: 520, height: 60 },
          scrollTop: 0,
        },
      ],
      150,
    );
    expect(fields?.copy).toBe(true);
    expect(fields?.seen).toBeGreaterThanOrEqual(1);
    expect(fields?.seenAt).toBe(70);
  });

  test("Stabilizer preserves array identity with indexed sameList", () => {
    const stabilizer = new Stabilizer();
    const first = stabilizer.run({
      list: [
        { id: "a", fn: () => 1 },
        { id: "b", fn: () => 2 },
      ],
    });
    const second = stabilizer.run({
      list: [
        { id: "a", fn: () => 10 },
        { id: "b", fn: () => 20 },
      ],
    });
    expect(second.list).toBe(first.list);
    expect((second.list as { fn: () => number }[])[0]!.fn()).toBe(10);
  });

  test("dedupeAccountsByEmail fast-paths empty and singleton inputs", () => {
    expect(dedupeAccountsByEmail([])).toEqual([]);
    const single = dedupeAccountsByEmail([{ item: "acc-1", email: "User@Example.com", signedIn: true, plan: "Pro" }]);
    expect(single).toEqual([
      {
        email: "user@example.com",
        primary: "acc-1",
        members: ["acc-1"],
        anyActive: false,
        anySignedIn: true,
        anyEnabled: true,
        bestPlan: "Pro",
      },
    ]);
  });

  test("composerStatusModel fast paths for single-item dedupe, pause reason, and wake", () => {
    const parsed = readComposerStatus({
      items: [{ kind: "queuePaused", level: "attention", words: "status.queuePaused.paused", since: 100 }],
      facts: [{ kind: "queued", count: 2, live: true }],
    });
    expect(parsed?.items.length).toBe(1);
    const reasoned = withPauseReason(parsed!.items, "network error");
    expect(reasoned[0]!.words).toBe("status.queuePaused.why");
    expect(dedupeStatus(reasoned).length).toBe(1);
    expect(shownStatus(reasoned, 200).length).toBe(1);
    expect(worstLevel(reasoned)).toBe("attention");
    expect(nextWake([undefined, 150, 120, 90], 100)).toBe(120);
    expect(hostRecoveryItem(undefined, 100)).toEqual({});
  });

  test("boxSample insetCrop parses without split array and sampleBoxes handles empty animations", () => {
    expect(insetCrop("inset(10px 20px 30px 40px round 8px)")).toEqual([10, 20, 30, 40]);
    expect(insetCrop("inset(12px)")).toEqual([12, 12, 12, 12]);
    expect(insetCrop("none")).toBeNull();
    expect(targetList(null).length).toBe(0);

    const dom = new JSDOM('<!doctype html><html><body><div data-row-id="r1">hi</div></body></html>');
    try {
      const frame = sampleBoxes(dom.window.document, null);
      expect(frame.size).toBe(0);
    } finally {
      dom.window.close();
    }
  });

  test("agentSignatureModel configure/reset runs cleanly", () => {
    resetAgentSignatures();
    configureAgentSignature(true);
    configureAgentSignature(false);
    resetAgentSignatures();
  });

  test("ScheduledBook put/remove fast paths for empty and single-item lists", async () => {
    const entry = { id: "s1", conversation: "c1", text: "hi", sendAt: 2000 };
    let mode: "create" | "cancel" = "create";
    const client = {
      call: async (op: string) => {
        if (op.endsWith("scheduled")) return { scheduled: [] };
        return mode === "create" ? { scheduled: entry } : {};
      },
      subscribe: async () => () => {},
    } as unknown as PageClient;
    const book = new ScheduledBook(client, () => {});
    book.watch("c1");
    expect(await book.create("c1", "hi", 2000)).toBe(true);
    expect(book.list("c1").length).toBe(1);
    mode = "cancel";
    expect(await book.cancel(entry as never)).toBe(true);
    expect(book.list("c1").length).toBe(0);
  });

  test("fuzzyFilter skips sort for <=1 non-prefix match and copies via slice on empty query", () => {
    const items = ["alpha", "beta", "gamma"];
    const copy = fuzzyFilter(items, "", (x) => x);
    expect(copy).toEqual(items);
    expect(copy).not.toBe(items);
    expect(fuzzyFilter(items, "bt", (x) => x)).toEqual(["beta"]);
  });
});
