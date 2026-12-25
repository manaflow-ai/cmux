import { describe, expect, test } from "bun:test";
import {
  continuationStart,
  liveClock,
  liveTurnShapes,
  turnViewFrom,
} from "../src/agent-session/acpmux/conversation/turns";
import { isBareAgentText, isVisiblyEmptyText } from "../src/agent-session/acpmux/conversation/visibleMessage";
import { isDefaultChoiceName } from "../src/agent-session/acpmux/defaultChoice";
import { compareVersions, newestFirst, newestFirstBySection, versionKey } from "../src/agent-session/acpmux/modelRank";
import { foldFind } from "../src/find/fold";
import { SearchIndex, matchRanges } from "../src/search/engine";
import { activity, assistant, tool, user } from "../src/gallery/fixtures/acpmux";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";

describe("hot-path fast paths preserve exact semantics", () => {
  test("incremental liveClock and continuationStart match fresh scans across appends and middle mutations", () => {
    const start = 1_000_000;
    const rows: AcpmuxRow[] = [];
    for (let i = 0; i < 60; i += 1) {
      const at = start + (i + 1) * 1_000;
      if (i % 10 === 9) {
        rows.push(
          user(`msg ${i}`, 0, {
            id: `u-${i}`,
            at,
            incoming: { kind: "message", message: { name: `peer-${i}`, text: `msg ${i}`, raw: `msg ${i}` } },
            continues: true,
          }),
        );
      } else if (i % 5 === 4) {
        rows.push(assistant(`reply ${i}`, 0, { id: `a-${i}`, at }));
      } else if (i % 7 === 0) {
        rows.push(
          activity([{ kind: "thought", text: `thinking ${i}`, startedAt: at, endedAt: at + 400 }], 0, {
            id: `th-${i}`,
            at,
          }),
        );
      } else {
        rows.push(
          activity(
            [tool(`cmd ${i}`, "execute", "completed", { command: `echo ${i}`, startedAt: at, endedAt: at + 100 })],
            0,
            { id: `c-${i}`, at },
          ),
        );
      }
      // Prefix append path:
      const incClock = liveClock(rows, start, 50);
      const incCont = continuationStart(rows, start);
      // Force a cold scan via a different start, then re-read with `start` on a fresh copy:
      liveClock([], start + 1, 0);
      continuationStart([], start + 1);
      const freshClock = liveClock(rows.slice(), start, 50);
      const freshCont = continuationStart(rows.slice(), start);
      expect(incClock).toEqual(freshClock);
      expect(incCont).toEqual(freshCont);
    }

    // Mutate a row in the middle of a same-length array: prefix cache must detect the change and rescan.
    const mutated = rows.slice();
    const bumpAt = start + 500_000;
    mutated[10] = assistant("late reply", 0, { id: "a-mut", at: bumpAt });
    const mutClock = liveClock(mutated, start, 50);
    liveClock([], start + 1, 0);
    expect(mutClock).toEqual(liveClock(mutated.slice(), start, 50));

    mutated[20] = user("notice", 0, {
      id: "u-mut",
      at: bumpAt + 1_000,
      incoming: { kind: "message", message: { name: "peer", text: "notice", raw: "notice" } },
      continues: true,
    });
    const mutCont = continuationStart(mutated, start);
    continuationStart([], start + 1);
    expect(mutCont).toEqual(continuationStart(mutated.slice(), start));
  });

  test("lazy liveTurnShapes.last().shaped yields the drawn rows on demand", () => {
    liveTurnShapes.reset();
    const start = 1_000_000;
    const rows: AcpmuxRow[] = [
      user("run checks", 0, { id: "u0", at: start }),
      activity([tool("echo hi", "execute", "completed", { command: "echo hi" })], 0, { id: "a1", at: start + 1_000 }),
      assistant("Working on it.", 0, { id: "r1", at: start + 2_000 }),
    ];
    turnViewFrom(rows, new Set(), { working: true, turnStartedAtMs: start, now: start + 5_000 });
    const shape = liveTurnShapes.last();
    expect(shape).toBeDefined();
    const firstRead = shape!.shaped;
    expect(firstRead.length).toBeGreaterThan(0);
    // Repeated reads return the same memoized array.
    expect(shape!.shaped).toBe(firstRead);
    expect(liveTurnShapes.reshape(shape!, shape!.turn)).toEqual([...firstRead]);
  });

  test("visibleMessage ASCII fast path matches edge cases (empty, zero-width, dot, unicode)", () => {
    const emptyCases = [undefined, "", " ", "\t\n\r", "\u200B", "\u200C\u200D\uFEFF\u2060", "  \u200B  \n "];
    for (const text of emptyCases) {
      expect(isVisiblyEmptyText(text)).toBe(true);
      expect(isBareAgentText(text)).toBe(true);
    }
    const bareDotCases = [".", " . ", "\n.\t"];
    for (const text of bareDotCases) {
      expect(isVisiblyEmptyText(text)).toBe(false);
      expect(isBareAgentText(text)).toBe(true);
    }
    const visibleCases = ["a", "...", ".a", "a.", "  hello  ", "\u200B.", "\u200Ba", "こんにちは", "🚀"];
    for (const text of visibleCases) {
      expect(isVisiblyEmptyText(text)).toBe(false);
      expect(isBareAgentText(text)).toBe(false);
    }
  });

  test("foldFind handles ASCII fast path and Turkish dotted I identically", () => {
    expect(foldFind("Claude Opus 5.5")).toBe("claude opus 5.5");
    expect(foldFind("İSTANBUL \u0130zmir")).toBe("istanbul izmir");
    expect(foldFind("İSTANBUL").length).toBe("İSTANBUL".length);
    expect(foldFind("")).toBe("");
  });

  test("isDefaultChoiceName fast guard preserves exact semantics", () => {
    expect(isDefaultChoiceName("Default")).toBe(true);
    expect(isDefaultChoiceName("default")).toBe(true);
    expect(isDefaultChoiceName("  DEFAULT  ")).toBe(false);
    expect(isDefaultChoiceName("Default (Opus)")).toBe(true);
    expect(isDefaultChoiceName("Default · Auto")).toBe(true);
    expect(isDefaultChoiceName("DefaultModel")).toBe(false);
    expect(isDefaultChoiceName("Claude Opus 5.5")).toBe(false);
    expect(isDefaultChoiceName("")).toBe(false);
  });

  test("SearchIndex lazy detail, 2-char in-order, exact rebuild reuse, and flat narrowing", () => {
    // 1. Rebuild reuse must distinguish ["a\0b"] from ["a", "b"] (no NUL-joined signature collision).
    const first = SearchIndex.build([{ id: "1", fields: ["a\u0000b"] }], {
      key: (x) => x.id,
      fields: (x) => x.fields,
    });
    const second = SearchIndex.build(
      [{ id: "1", fields: ["a", "b"] }],
      { key: (x) => x.id, fields: (x) => x.fields },
      first,
    );
    expect(second.search("a\u0000b")).toEqual([]);
    expect(second.search("b").map((h) => h.item.id)).toEqual(["1"]);

    // 2. isWordStartAt (camelCase, digit change, surrogate) & 2-char inOrderScore vs matchRanges.
    const items = [
      { id: "camel", title: "camelCase5Word", group: "alpha" },
      { id: "gpt5", title: "GPT-5 Mini", group: "beta" },
      { id: "opus", title: "Claude Opus 5.5", group: "delta" },
      { id: "opus50", title: "Claude Opus model 50 v5", group: "delta" },
    ];
    const config = {
      key: (x: (typeof items)[number]) => x.id,
      fields: (x: (typeof items)[number]) => [x.title, x.group],
    };
    const index = SearchIndex.build(items, config);
    // Word start on camelCase "Case" and digit transition "5":
    expect(index.score(0, "case")).toBeGreaterThan(index.score(0, "amel"));
    expect(index.score(0, "5")).toBeGreaterThan(index.score(0, "el"));
    // 2-char in-order ("gm" -> GPT Mini, "55" -> 50 v5):
    expect(index.search("gm").map((h) => h.item.id)).toEqual(["gpt5"]);
    expect(matchRanges("GPT-5 Mini", "gm")).toEqual([
      [0, 1],
      [6, 7],
    ]);
    // Flat-word narrowing ("opus 5" -> "opus 5." -> "opus 5.5") matches fresh index + lazy search scores:
    const f1 = index.filterWithHolds("opus 5", false);
    const f2 = index.filterWithHolds("opus 5.", false);
    const f3 = index.filterWithHolds("opus 5.5", false);
    expect(f1.items.map((x) => x.id)).toEqual(["opus", "opus50"]);
    expect(f2.items.map((x) => x.id)).toEqual(["opus", "opus50"]);
    expect(f3.items.map((x) => x.id)).toEqual(["opus", "opus50"]);
    expect(Array.from(f3.held!)).toEqual([1, 0]);
    const fresh = SearchIndex.build(items, config);
    expect(index.search("opus 5.")).toEqual(fresh.search("opus 5."));
    expect(index.search("opus 5.5")).toEqual(fresh.search("opus 5.5"));
  });

  test("newestFirst and newestFirstBySection preserve version, strength, default, and section order", () => {
    expect(compareVersions(versionKey("Opus 5.10"), versionKey("Opus 5.9"))).toBeLessThan(0);
    expect(compareVersions(versionKey("Sonnet 4 2025-09-29"), versionKey("Sonnet 4 2025-05-14"))).toBeLessThan(0);
    expect(compareVersions(versionKey("Opus 5"), versionKey("Opus Latest"))).toBeLessThan(0);

    const rows = [
      { s: "A", name: "Default", str: 1 },
      { s: "A", name: "Fable 5", str: 1 },
      { s: "A", name: "Fable Latest", str: 1 },
      { s: "A", name: "Fable 5.10", str: 1 },
      { s: "A", name: "Fable 5.9", str: 2 },
      { s: "B", name: "Opus 4", str: 1.5 },
      { s: "B", name: "Opus 5", str: -0.5 },
    ];
    const ranked = newestFirstBySection(
      rows,
      (r) => r.s,
      (r) => r.name,
      (r) => r.str,
    );
    expect(ranked.map((r) => r.name)).toEqual([
      "Default",
      "Fable 5.10",
      "Fable 5",
      "Fable Latest",
      "Fable 5.9",
      "Opus 5",
      "Opus 4",
    ]);
    // Already-ordered input returns the exact same array reference.
    expect(
      newestFirst(
        ranked.slice(0, 5),
        (r) => r.name,
        (r) => r.str,
      ),
    ).toEqual(ranked.slice(0, 5));
    const ordered = [{ name: "Opus 5.2" }, { name: "Opus 5.1" }];
    expect(newestFirst(ordered, (r) => r.name)).toBe(ordered);
  });
});
