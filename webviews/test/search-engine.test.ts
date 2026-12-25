// l10n-allow-file: unit test fixtures, not shipped UI.
import { describe, expect, test } from "bun:test";
import { SearchIndex, matchRanges, type SearchConfig } from "../src/search/engine";

type Item = { id: string; name: string; path: string; group: string; boost?: number };

const CONFIG: SearchConfig<Item> = {
  key: (item) => item.id,
  fields: (item) => [item.name, item.path, item.id, item.group],
  weights: [1, 0.8, 0.7, 0.4],
};

const CONFIG_WITH_BOOST: SearchConfig<Item> = {
  ...CONFIG,
  boost: (item) => item.boost ?? 0,
};

function makeItems(count: number, withBoosts = false): Item[] {
  const words = ["opus", "sonnet", "gpt", "gemini", "llama", "qwen", "deepseek", "mistral", "grok", "kimi", "fable"];
  const dirs = ["src", "lib", "test", "agent-session", "acpmux", "pages", "settings", "search", "components", "ui"];
  return Array.from({ length: count }, (_, index) => {
    const word = words[index % words.length]!;
    const dir = `${dirs[index % dirs.length]}/${dirs[(index * 7) % dirs.length]}`;
    return {
      id: `${word}-${index % 13}-${index}`,
      name: `${word[0]!.toUpperCase()}${word.slice(1)} ${index % 9}.${index % 7} ${index % 3 ? "mini" : "pro"}`,
      path: `${dir}/${word}${index}.tsx`,
      group: `Group ${index % 17}`,
      ...(withBoosts && { boost: ((index * 37) % 101) - 50 }),
    };
  });
}

describe("SearchIndex", () => {
  test("narrowed multi-word typing matches cold search identically (with and without boosts)", () => {
    for (const withBoosts of [false, true]) {
      const list = makeItems(400, withBoosts);
      const cfg = withBoosts ? CONFIG_WITH_BOOST : CONFIG;
      const warm = SearchIndex.build(list, cfg);
      const sequences = [
        "opus 5.5",
        "5.5 opus",
        "opus 5.5 mini",
        "snt pro",
        "snt pro group",
        "gemni",
        "acpmux/search",
        "acpmux/settings",
        "zzzq",
        "gpm",
      ];
      for (const typed of sequences) {
        for (let at = 1; at <= typed.length; at += 1) {
          const q = typed.slice(0, at);
          const cold = SearchIndex.build(list, cfg);
          const warmHits = warm.search(q);
          const coldHits = cold.search(q);
          expect(warmHits.length).toBe(coldHits.length);
          for (let i = 0; i < warmHits.length; i += 1) {
            expect(warmHits[i]!.index).toBe(coldHits[i]!.index);
            expect(warmHits[i]!.score).toBeCloseTo(coldHits[i]!.score, 10);
          }
          expect(warm.filter(q)).toEqual(cold.filter(q));
          const warmFH = warm.filterWithHolds(q);
          const coldFH = cold.filterWithHolds(q);
          expect(warmFH.items).toEqual(coldFH.items);
          expect(warmFH.held).toEqual(coldFH.held);
        }
      }
    }
  });

  test("filter() followed by search() lazily populates identical scores and wordScores", () => {
    const list = makeItems(250, true);
    const filteredFirst = SearchIndex.build(list, CONFIG_WITH_BOOST);
    const direct = SearchIndex.build(list, CONFIG_WITH_BOOST);
    for (const q of ["s", "sn", "snt", "snt p", "snt pr", "snt pro", "opus 5", "opus 5.", "opus 5.5"]) {
      filteredFirst.filter(q);
      expect(filteredFirst.search(q)).toEqual(direct.search(q));
    }
  });

  test("previous rebuild handles in-place edits, reordering, insertions, deletions, and duplicate keys", () => {
    const base = makeItems(120);
    const first = SearchIndex.build(base, CONFIG);

    // 1) In-place 5% edit (positional fast path)
    const edited = base.map((item, i) => (i % 20 === 0 ? { ...item, name: `Zebra ${i}` } : item));
    const afterEdit = SearchIndex.build(edited, CONFIG, first);
    const freshEdit = SearchIndex.build(edited, CONFIG);
    for (const q of ["zebra", "opus", "snt", "gemni"]) {
      expect(afterEdit.search(q)).toEqual(freshEdit.search(q));
    }

    // 2) Reordered + inserted + deleted (lazy byKeyMap fallback)
    const reordered = [
      { id: "new-item", name: "Hyperion 9", path: "src/hyperion.ts", group: "Group 0" },
      ...edited.slice(10).reverse(),
    ];
    const afterReorder = SearchIndex.build(reordered, CONFIG, afterEdit);
    const freshReorder = SearchIndex.build(reordered, CONFIG);
    for (const q of ["hyperion", "zebra", "opus 5", "snt"]) {
      expect(afterReorder.search(q)).toEqual(freshReorder.search(q));
    }

    // 3) Duplicate keys with different fields
    const dupes: Item[] = [
      { id: "dup", name: "Alpha One", path: "a", group: "g" },
      { id: "dup", name: "Beta Two", path: "b", group: "g" },
    ];
    const firstDupes = SearchIndex.build(dupes, CONFIG);
    const dupesChanged: Item[] = [
      { id: "dup", name: "Beta Two", path: "b", group: "g" },
      { id: "dup", name: "Gamma Three", path: "c", group: "g" },
    ];
    const rebuiltDupes = SearchIndex.build(dupesChanged, CONFIG, firstDupes);
    const freshDupes = SearchIndex.build(dupesChanged, CONFIG);
    for (const q of ["alpha", "beta", "gamma"]) {
      expect(rebuiltDupes.search(q)).toEqual(freshDupes.search(q));
    }

    // 4) In-place field mutation on the same object reference must not reuse stale prepared fields
    const mutable = [{ id: "m1", name: "Before", path: "p", group: "g" }];
    const idx1 = SearchIndex.build(mutable, CONFIG);
    mutable[0]!.name = "After";
    const idx2 = SearchIndex.build(mutable, CONFIG, idx1);
    expect(idx2.search("before")).toHaveLength(0);
    expect(idx2.search("after")).toHaveLength(1);
  });

  test("radix and counting sort regimes preserve descending score and list-order ties", () => {
    const verify = (boosts: number[]) => {
      const list = boosts.map((boost, i) => ({
        id: `item-${i}`,
        name: "Alpha",
        path: "p",
        group: "g",
        boost,
      }));
      const index = SearchIndex.build(list, CONFIG_WITH_BOOST);
      const hits = index.search("alpha");
      expect(hits.length).toBe(list.length);
      for (let i = 1; i < hits.length; i += 1) {
        const prev = hits[i - 1]!;
        const curr = hits[i]!;
        const prevStep = Math.round(prev.score * 1024);
        const currStep = Math.round(curr.score * 1024);
        expect(prevStep >= currStep).toBe(true);
        if (prevStep === currStep) {
          expect(prev.index < curr.index).toBe(true);
        }
      }
    };

    // Already sorted (uniform score, > 64 items)
    verify(Array.from({ length: 120 }, () => 0));
    // 1-pass counting sort (span < 2048 steps = < 2.0 score span, with ties)
    verify(Array.from({ length: 200 }, (_, i) => ((i * 7) % 10) * 0.1));
    // 2-pass 11-bit radix sort (2048 <= span < 2^22 steps, i.e. score span ~500)
    verify(Array.from({ length: 300 }, (_, i) => ((i * 97) % 500) - 250));
    // 3-pass 11-bit radix sort (span >= 2^22 steps, extreme positive/negative boosts + non-finite)
    verify(
      Array.from({ length: 300 }, (_, i) =>
        i === 0 ? Number.NaN : i === 1 ? Number.POSITIVE_INFINITY : i % 2 === 0 ? 500_000 - i * 17 : -500_000 + i * 23,
      ),
    );
  });

  test("handles Unicode, Turkish dotted I, astral code points, camelCase, and typo rules", () => {
    const list: Item[] = [
      { id: "1", name: "İstanbul Café", path: "tr/istanbul", group: "Locale" },
      { id: "2", name: "camelCaseWord5", path: "src/camel.ts", group: "Code" },
      { id: "3", name: "GPT-5 Mini", path: "openai/gpt-5", group: "Models" },
      { id: "4", name: "𐐀𐐨𐐰 Test", path: "astral", group: "Unicode" },
      { id: "5", name: "OpenRouter", path: "router", group: "Providers" },
    ];
    const idx = SearchIndex.build(list, CONFIG);
    expect(idx.search("istanbul").map((h) => h.item.id)).toEqual(["1"]);
    expect(matchRanges("İstanbul Café", "istanbul")).toEqual([[0, 8]]);
    // camelCase word boundaries and digit transition
    expect(idx.search("ccw").map((h) => h.item.id)).toEqual(["2"]);
    expect(idx.search("w5").map((h) => h.item.id)).toEqual(["2"]);
    // flat match and fuzzy abbreviation
    expect(idx.search("gpt5").map((h) => h.item.id)).toEqual(["3"]);
    expect(idx.search("gpm").map((h) => h.item.id)).toEqual(["3"]);
    // "opu" must not match "OpenRouter" (u is mid-word in Router)
    expect(idx.search("opu")).toHaveLength(0);
    // Digit is never edited by typo fallback
    expect(idx.search("gpt4")).toHaveLength(0);
    // Typo fallback finds 1-edit transposition/substitution at word start
    expect(idx.search("camle").map((h) => h.item.id)).toEqual(["2"]);
    // Astral Unicode folding & match
    expect(idx.search("𐐨").map((h) => h.item.id)).toEqual(["4"]);
    // typos: false disables typo fallback
    const noTypo = SearchIndex.build(list, { ...CONFIG, typos: false });
    expect(noTypo.search("camle")).toHaveLength(0);
  });

  test("3-char and 2-char inOrder fast paths match general DP path reconstruction", () => {
    const samples = [
      "Sonnet 4.5 Pro",
      "src/agent-session/acpmux/settings.tsx",
      "CamelCaseHelperTest",
      "fooBarBazQux",
      "a-b-c-a-b-c",
      "ssssnnnnnttttt",
      "GPT-5 Mini Turbo",
    ];
    const queries = ["sn", "sp", "snt", "snp", "cch", "fbb", "abc", "gpm", "gmt", "aas", "sat"];
    for (const field of samples) {
      const idx = SearchIndex.build([{ id: "1", name: field, path: "", group: "" }], CONFIG);
      for (const q of queries) {
        const hits = idx.search(q);
        const ranges = matchRanges(field, q);
        if (hits.length > 0) {
          expect(ranges.length).toBeGreaterThan(0);
        } else {
          expect(ranges.length).toBe(0);
        }
      }
    }
  });

  test("handles variable field counts per item including empty fields and previous rebuilds", () => {
    type VarItem = { id: string; fields: string[] };
    const cfg: SearchConfig<VarItem> = {
      key: (item) => item.id,
      fields: (item) => item.fields,
      weights: [1, 0.7, 0.5],
    };
    const items: VarItem[] = [
      { id: "a", fields: [] },
      { id: "b", fields: ["Opus 5.5"] },
      { id: "c", fields: ["Sonnet", "src/sonnet.ts", "Claude Code"] },
      { id: "d", fields: ["GPT-5 Mini", "codex"] },
    ];
    const idx1 = SearchIndex.build(items, cfg);
    expect(idx1.search("opus").map((h) => h.item.id)).toEqual(["b"]);
    expect(idx1.search("snt").map((h) => h.item.id)).toEqual(["c"]);
    expect(idx1.search("gpt5").map((h) => h.item.id)).toEqual(["d"]);
    const updated: VarItem[] = [
      { id: "d", fields: ["GPT-5 Mini", "codex"] },
      { id: "b", fields: ["Opus 5.5", "extra"] },
      { id: "a", fields: [] },
      { id: "c", fields: ["Sonnet", "src/sonnet.ts", "Claude Code"] },
    ];
    const idx2 = SearchIndex.build(updated, cfg, idx1);
    const fresh = SearchIndex.build(updated, cfg);
    for (const q of ["opus", "extra", "snt", "gpt5", "claude"]) {
      expect(idx2.search(q)).toEqual(fresh.search(q));
    }
  });
});
