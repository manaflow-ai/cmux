import { expect, test } from "bun:test";
import { effortWords, fitsQuery, matchingModels, parseQuery, settledWords, type ParsedQuery } from "./modelQuery";
import { matchStrength, newestFirstBySection } from "./modelRank";
import { ModelSearchIndex } from "./modelSearch";

type Model = { id: string; name: string; efforts?: string[]; fast?: boolean };
type Entry = { name: string; models: Model[] };

const entries: Entry[] = [
  {
    name: "Claude Code",
    models: [
      { id: "claude-opus-5-5", name: "Opus 5.5", efforts: ["low", "medium", "high"] },
      { id: "claude-sonnet-5", name: "Sonnet 5", efforts: ["low", "high"], fast: false },
      { id: "claude-haiku-4-5", name: "Haiku 4.5" },
    ],
  },
  {
    name: "Codex",
    models: [
      { id: "gpt-5-mini", name: "GPT-5 mini", efforts: ["minimal", "low", "medium", "high"] },
      { id: "gpt-5.5", name: "GPT-5.5", efforts: ["low", "medium", "high"], fast: true },
      ...Array.from({ length: 200 }, (_, index) => ({ id: `router/m-${index}`, name: `Model ${index} hi-fi` })),
    ],
  },
];
const efforts = effortWords(entries.flatMap((entry) => entry.models));
// The full pass the picker made before the index: matchingModels over every model, with its
// fallback for an effort word still being typed, then each harness's rows in the picker's order
// (modelRank.ts) by the words they were found with.
const full = (query: string) => {
  const parsed = parseQuery(query, efforts);
  const fits = ({ model, entry }: { model: Model; entry: Entry }, words: ParsedQuery) =>
    fitsQuery(model, entry.name, words);
  const found = matchingModels(
    entries.flatMap((entry) => entry.models.map((model) => ({ model, entry }))),
    parsed,
    fits,
  );
  const words = found[0] && !fits(found[0], parsed) ? settledWords(parsed) : parsed.words;
  return newestFirstBySection(
    found,
    (row) => row.entry,
    (row) => row.model.name,
    (row) => matchStrength(row.model.name, words),
  ).map(({ model }) => model.id);
};

test("the index finds what a fresh index finds however the query was reached, and keeps every match of the full pass in its order", () => {
  const index = new ModelSearchIndex(
    entries,
    (entry) => entry.models,
    (entry) => entry.name,
  );
  // Typing on, deleting, an effort word ("h" then "hi" then "high"), fast mode, punctuation and
  // spaces ignored, a word that only its compact form matches, and back again.
  const steps = [
    "o",
    "op",
    "opu",
    "opus",
    "opus ",
    "opus 5",
    "opus 5.",
    "opus 5.5",
    "opus 5.",
    "opus",
    "o",
    "",
    "g",
    "gp",
    "gpt",
    "gpt5",
    "gpt5 h",
    "gpt5 hi",
    "gpt5 hig",
    "gpt5 high",
    "gpt5 high fast",
    "gpt5 high",
    "m",
    "mo",
    "model 1",
    "model 12",
    "model 1",
    "hi",
    "hi-",
    "hi-f",
    "hi-fi",
    "hifi",
    "-",
    "-f",
    "c",
    "co",
    "cod",
    "code",
    "codex",
    "codex m",
    "codex mi",
    "codex min",
    "codex mini",
    "codex mi",
    // Fuzzy: letters in order from a word's start, and one typo.
    "snt",
    "snt 5",
    "opsu",
    "haiku 45",
  ];
  for (const query of steps) {
    const found = index.find(parseQuery(query, efforts)).map((row) => row.model.id);
    // Narrowing and kept answers never change an answer: a fresh index, asked once, agrees.
    const fresh = new ModelSearchIndex(
      entries,
      (entry) => entry.models,
      (entry) => entry.name,
    );
    expect(found, `${JSON.stringify(query)} against a fresh index`).toEqual(
      fresh.find(parseQuery(query, efforts)).map((row) => row.model.id),
    );
    // What the full substring pass found is still found, in its order, ahead of any match found only
    // by letters in order or a typo in the same harness.
    const plain = full(query);
    const kept = new Set(plain);
    expect(
      found.filter((id) => kept.has(id)),
      `${JSON.stringify(query)} keeps the full pass's matches`,
    ).toEqual(plain);
  }
  const ids = (query: string) => index.find(parseQuery(query, efforts)).map((row) => row.model.id);
  expect(ids("snt")[0]).toBe("claude-sonnet-5");
  expect(ids("opsu")).toEqual(["claude-opus-5-5"]);
  // Letters in order stay inside a word or jump to a later word's start: "opu" is Opus, not every
  // model of a harness whose name has "Op" and a "u" in a later word ("OpenRouter").
  const router = new ModelSearchIndex(
    [
      { name: "OpenRouter", models: [{ id: "google/gemini-pro", name: "Gemini Pro" }] },
      {
        name: "Claude",
        models: [
          { id: "claude-opus-5-5", name: "Opus 5.5" },
          { id: "gpt-mini", name: "GPT Mini" },
        ],
      },
    ],
    (entry) => entry.models,
    (entry) => entry.name,
  );
  const routed = (query: string) => router.find(parseQuery(query, efforts)).map((row) => row.model.id);
  expect(routed("opu")).toEqual(["claude-opus-5-5"]);
  expect(routed("gpm")).toEqual(["gpt-mini"]);
});

test("a family-version word finds the model its reversed id names, as it is typed", () => {
  const index = new ModelSearchIndex(
    [{ name: "Codex", models: [{ id: "gpt-6.2-astra", name: "Astra" }] }],
    (entry) => entry.models,
    (entry) => entry.name,
  );
  const ids = (query: string) => index.find(parseQuery(query, efforts)).map((row) => row.model.id);
  expect(ids("astra-6")).toEqual(["gpt-6.2-astra"]);
  expect(ids("astra-6.2")).toEqual(["gpt-6.2-astra"]);
  expect(ids("astra-7")).toEqual([]);
});

test("an effort word still being typed keeps the models the rest of the query finds", () => {
  const index = new ModelSearchIndex(
    entries,
    (entry) => entry.models,
    (entry) => entry.name,
  );
  const ids = (query: string) => index.find(parseQuery(query, efforts)).map((row) => row.model.id);
  // "m" on the way to "medium": Opus stays listed while it is typed, as the full picker kept it.
  expect(ids("opus 5.5 m")).toEqual(["claude-opus-5-5"]);
  expect(ids("opus 5.5 med")).toEqual(["claude-opus-5-5"]);
  expect(ids("opus 5.5 medium")).toEqual(["claude-opus-5-5"]);
});

// Lawrence 2026-12-03 ("make search heuristic put bigger numbers first"): the full picker's search
// lists each harness's matches with a line's higher versions first, however the query was reached.
test("the index lists each harness's bigger versions first, harnesses in catalog order", () => {
  const fable: Entry[] = [
    {
      name: "Claude Code",
      models: [
        { id: "claude-fable-5-1", name: "Fable 5.1" },
        { id: "claude-fable-5-2", name: "Fable 5.2" },
        { id: "claude-fable-5", name: "Fable 5" },
      ],
    },
    {
      name: "OpenCode",
      models: [
        { id: "openrouter/anthropic/claude-fable-5", name: "Claude Fable 5" },
        { id: "openrouter/anthropic/claude-fable-5.1", name: "Claude Fable 5.1" },
        { id: "openrouter/anthropic/claude-fable-5.2", name: "Claude Fable 5.2" },
        { id: "fable-5-9", name: "Fable 5.9" },
        { id: "fable-5-10", name: "Fable 5.10" },
      ],
    },
  ];
  const index = new ModelSearchIndex(
    fable,
    (entry) => entry.models,
    (entry) => entry.name,
  );
  const names = (query: string) =>
    index.find(parseQuery(query, effortWords([]))).map((row) => `${row.entry.name}: ${row.model.name}`);
  const expected = [
    "Claude Code: Fable 5.2",
    "Claude Code: Fable 5.1",
    "Claude Code: Fable 5",
    "OpenCode: Claude Fable 5.2",
    "OpenCode: Claude Fable 5.1",
    "OpenCode: Claude Fable 5",
    "OpenCode: Fable 5.10",
    "OpenCode: Fable 5.9",
  ];
  for (const step of ["f", "fa", "fab", "fabl"]) names(step);
  expect(names("fable")).toEqual(expected);
  // The same order typed at once, and the same array for the same query.
  const fresh = new ModelSearchIndex(
    fable,
    (entry) => entry.models,
    (entry) => entry.name,
  );
  expect(fresh.find(parseQuery("fable", effortWords([]))).map((row) => `${row.entry.name}: ${row.model.name}`)).toEqual(
    expected,
  );
  expect(index.find(parseQuery("fable", effortWords([])))).toBe(index.find(parseQuery("fable", effortWords([]))));
  // The whole name typed stays first.
  expect(names("fable 5").slice(0, 3)).toEqual([
    "Claude Code: Fable 5",
    "Claude Code: Fable 5.2",
    "Claude Code: Fable 5.1",
  ]);
});

test("cached results do not cross entry boundaries", () => {
  const models = [
    { id: "fable-5", name: "Fable 5" },
    { id: "fable-5-2", name: "Fable 5.2" },
  ];
  const first = new ModelSearchIndex(
    [{ name: "OpenCode", models }],
    (entry) => entry.models,
    (entry) => entry.name,
  );
  expect(first.find(parseQuery("fable", efforts)).map((row) => row.model.id)).toEqual(["fable-5-2", "fable-5"]);

  const split = new ModelSearchIndex(
    [
      { name: "OpenCode", models: [models[0]!] },
      { name: "OpenCode", models: [models[1]!] },
    ],
    (entry) => entry.models,
    (entry) => entry.name,
  );
  expect(split.find(parseQuery("fable", efforts)).map((row) => row.model.id)).toEqual(["fable-5", "fable-5-2"]);
});

test("cached rankings invalidate when effort or Fast support changes", () => {
  const local = { id: "fable-5", name: "Fable 5", efforts: ["medium"], fast: true };
  const router = { id: "router/fable-5", name: "Fable 5", efforts: ["low"], fast: false };
  const catalog = [
    { name: "Local", models: [local] },
    { name: "Router", models: [router] },
  ];
  const query = parseQuery("fable medium fast", effortWords(catalog.flatMap((entry) => entry.models)));
  const first = new ModelSearchIndex(
    catalog,
    (entry) => entry.models,
    (entry) => entry.name,
  );
  expect(first.find(query).map((row) => row.entry.name)).toEqual(["Local", "Router"]);

  local.efforts = ["low"];
  router.efforts = ["medium"];
  local.fast = false;
  router.fast = true;
  const swapped = new ModelSearchIndex(
    catalog,
    (entry) => entry.models,
    (entry) => entry.name,
  );
  expect(swapped.find(query).map((row) => row.entry.name)).toEqual(["Router", "Local"]);
});

test("SearchIndex filterWithHolds matches holdsWords across typed, fuzzy, typo, and narrowed passes, and search lazily scores identically", async () => {
  const { SearchIndex } = await import("../../search/engine");
  const items = [
    { id: "claude-opus-5-5", name: "Opus 5.5", group: "Claude Code" },
    { id: "claude-sonnet-4-5", name: "Sonnet 4.5", group: "Claude Code" },
    { id: "gpt-5-mini", name: "GPT-5 Mini", group: "Codex" },
    { id: "openrouter/nemotron-4", name: "Nemotron 4", group: "OpenRouter" },
  ];
  const config = {
    key: (item: (typeof items)[number]) => item.id,
    fields: (item: (typeof items)[number]) => [item.name, item.id, item.group],
    weights: [1, 0.85, 0.5],
  };
  const filteredFirst = SearchIndex.build(items, config);
  const directSearch = SearchIndex.build(items, config);
  for (const q of ["o", "op", "opu", "opus", "opus 5", "opus 5.", "opus 5.5", "snt", "gpm", "gpt5", "opsu"]) {
    const { items: matched, held } = filteredFirst.filterWithHolds(q);
    expect(matched.length).toBe(filteredFirst.filter(q).length);
    for (let i = 0; i < matched.length; i += 1) {
      const idx = items.indexOf(matched[i]!);
      const expectedHeld = filteredFirst.holdsWords(idx, q);
      expect(held === undefined ? true : held[i] === 1).toBe(expectedHeld);
    }
    expect(filteredFirst.search(q)).toEqual(directSearch.search(q));
  }
});
