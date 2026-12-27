// l10n-allow-file: benchmark output labels, not shipped UI.
//
// Interleaved paired BEFORE vs AFTER benchmark for the Icon Picker hot-path family:
//   1. warmSearch(emoji): building search text for all 1,914 bundled emoji records
//   2. symbolItems(8,500): creating searchable items for a macOS-sized SF Symbol catalog
//   3. PickerStore.configure(8,500 symbols, 30 categories): initial catalog ingest
//   4. PickerStore.setCategory("sfSymbols"): laying out 13,150 symbol cells across 30 categories
//   5. search(symbols, 50 keystrokes): prefix typing across 8,500 SF Symbols
//   6. search(emoji, 25 keystrokes): prefix typing across 1,914 Emoji (English + Japanese)
//   7. decodeIcon(104k wire values): decoding symbol names + emoji wire values
//
// Usage: bun bench/icon-picker-hotpaths.bench.ts [rounds=7]
import { decodeEmojiTable, EmojiRecord, fold, warmSearch, type RawEmojiTable } from "../src/icon-picker/emojiData";
import raw from "../src/icon-picker/generated/emoji-data.json";
import { layoutGrid, type GridMetrics, type GridSection } from "../src/icon-picker/gridModel";
import { decodeIcon } from "../src/icon-picker/iconValue";
import { search, type Searchable } from "../src/icon-picker/search";
import { PickerStore, SYMBOLS_CATEGORY, type PickerCell } from "../src/icon-picker/store";
import {
  HIDDEN_SYMBOL_CATEGORIES,
  MULTICOLOR_CATEGORY,
  symbolItems,
  type SymbolCatalog,
  type SymbolCategory,
} from "../src/icon-picker/symbols";

const argv = (globalThis as { Bun?: { argv?: readonly string[] } }).Bun?.argv;
const ROUNDS = Math.max(5, Number(argv?.[2] ?? 7));

// ---- BEFORE (verbatim pre-optimization reference implementations) ----

const BEFORE_KATAKANA = /[ァ-ヶ]/;
const BEFORE_KATAKANA_GLOBAL = /[ァ-ヶ]/g;
const BEFORE_WORD_SEP = /[\s|:,.!?()'"“”・、。_-]+/u;
const beforeFoldCache = new Map<string, string>();

function beforeIsAscii(text: string): boolean {
  for (let i = 0; i < text.length; i += 1) {
    if (text.charCodeAt(i) > 0x7f) return false;
  }
  return true;
}

function beforeFold(text: string): string {
  if (!text) return "";
  const cacheable = text.length <= 64;
  if (cacheable) {
    const hit = beforeFoldCache.get(text);
    if (hit !== undefined) return hit;
  }
  let result: string;
  if (beforeIsAscii(text)) {
    result = text.toLowerCase();
  } else {
    const lower = text.normalize("NFKC").toLowerCase();
    result = BEFORE_KATAKANA.test(lower)
      ? lower.replace(BEFORE_KATAKANA_GLOBAL, (ch) => String.fromCharCode(ch.charCodeAt(0) - 0x60))
      : lower;
  }
  if (cacheable) {
    if (beforeFoldCache.size >= 1024) {
      const oldest = beforeFoldCache.keys().next().value;
      if (oldest !== undefined) beforeFoldCache.delete(oldest);
    }
    beforeFoldCache.set(text, result);
  }
  return result;
}

function beforeAddFoldedWords(folded: string, out: Set<string>): void {
  if (!folded) return;
  out.add(folded);
  if (!BEFORE_WORD_SEP.test(folded)) return;
  for (const word of folded.split(BEFORE_WORD_SEP)) {
    if (word) out.add(word);
  }
}

function beforeBuildEmojiSearch(rawTable: RawEmojiTable): number {
  beforeFoldCache.clear();
  let checksum = 0;
  for (const [, , , nameEnRaw, keywordsEn, nameJaRaw, keywordsJa, codesRaw] of rawTable.rows) {
    const nameEn = beforeFold(nameEnRaw);
    const nameJa = beforeFold(nameJaRaw);
    const all = new Set<string>();
    beforeAddFoldedWords(nameEn, all);
    beforeAddFoldedWords(nameJa, all);
    const codes = codesRaw ? codesRaw.split("|") : [];
    for (const code of codes) all.add(beforeFold(code));
    const keywords = `${keywordsEn}|${keywordsJa}`;
    let start = 0;
    while (start < keywords.length) {
      let end = keywords.indexOf("|", start);
      if (end < 0) end = keywords.length;
      if (end > start) beforeAddFoldedWords(beforeFold(keywords.slice(start, end)), all);
      start = end + 1;
    }
    let searchText = "";
    for (const token of all) searchText += `\n${token}`;
    checksum = (checksum + nameEn.length + nameJa.length + searchText.length) | 0;
  }
  return checksum;
}

function beforeSymbolItems(names: readonly string[], keywords: readonly string[] = []) {
  return names.map((name, index) => {
    const words = name.split(".");
    const extra = keywords[index] ? beforeFold(keywords[index]!).split(/\s+/u).filter(Boolean) : [];
    return {
      index,
      name,
      nameText: `\n${words.join(" ")}\n${name}`,
      searchText: `\n${words.join("\n")}\n${name}${extra.map((word) => `\n${word}`).join("")}`,
    };
  });
}

function beforeConfigureCatalog(catalog: SymbolCatalog): {
  symbols: ReturnType<typeof beforeSymbolItems>;
  symbolCells: PickerCell[];
  symbolCategories: SymbolCategory[];
  uncategorized: number[];
} {
  const count = catalog.names.length;
  const symbols = beforeSymbolItems(catalog.names, catalog.keywords);
  const _symbolByName = new Map(symbols.map((item) => [item.name, item.index]));
  void _symbolByName;
  const valid = (members: readonly number[]) => members.filter((index) => index >= 0 && index < count);
  const categories = catalog.categories ?? [];
  const multicolor = new Set(valid(categories.find((category) => category.key === MULTICOLOR_CATEGORY)?.members ?? []));
  const symbolCells: PickerCell[] = symbols.map((item) => ({
    key: `symbol:${item.name}`,
    value: { symbol: item.name },
    label: item.name,
    symbol: item.name,
    multicolor: multicolor.has(item.index),
  }));
  const symbolCategories = categories
    .filter((category) => !HIDDEN_SYMBOL_CATEGORIES.has(category.key))
    .map((category) => ({ ...category, members: valid(category.members) }))
    .filter((category) => category.members.length > 0);
  const placed = new Set(symbolCategories.flatMap((category) => category.members));
  const uncategorized = symbolCategories.length ? [...Array(count).keys()].filter((index) => !placed.has(index)) : [];
  return { symbols, symbolCells, symbolCategories, uncategorized };
}

function beforeLayoutGrid<T>(sections: readonly GridSection<T>[], columns: number, metrics: GridMetrics) {
  const cols = Math.max(1, Math.floor(columns));
  const rows: unknown[] = [];
  const items: T[] = [];
  const rowOfItem: number[] = [];
  const anchors: unknown[] = [];
  let top = 0;
  for (const section of sections) {
    if (section.items.length === 0) continue;
    if (section.title) {
      anchors.push({ id: section.id, title: section.title, top, first: items.length });
      rows.push({ kind: "header", key: `h:${section.id}`, title: section.title, count: section.items.length, top });
      top += metrics.header;
    }
    for (let start = 0; start < section.items.length; start += cols) {
      const slice = section.items.slice(start, start + cols);
      for (let i = 0; i < slice.length; i++) rowOfItem.push(rows.length);
      rows.push({ kind: "items", key: `r:${section.id}:${start}`, first: items.length, items: slice, top });
      items.push(...slice);
      top += metrics.cell;
    }
  }
  return { columns: cols, sections: anchors, rows, items, rowOfItem, height: top, metrics };
}

const beforeIsWordChar = (ch: string | undefined) => !!ch && /[\p{L}\p{N}]/u.test(ch) && ch !== "\n";
const BEFORE_NAME_TIERS = [100, 90, 80, 75, 70] as const;
const BEFORE_KEYWORD_TIERS = [50, 48, 46, 44, 40] as const;

function beforeBestTier(text: string, token: string, tiers: readonly [number, number, number, number, number]): number {
  let best = 0;
  for (let at = text.indexOf(token); at >= 0; at = text.indexOf(token, at + 1)) {
    const before = text[at - 1];
    const after = text[at + token.length];
    const entryStart = before === "\n";
    if (!entryStart && beforeIsWordChar(before)) continue;
    const entryEnd = after === undefined || after === "\n";
    const wordEnd = !beforeIsWordChar(after);
    let tier: number;
    if (entryStart && entryEnd) tier = tiers[0];
    else if (wordEnd) tier = entryStart ? tiers[1] : tiers[2];
    else tier = entryStart ? tiers[3] : tiers[4];
    best = Math.max(best, tier);
  }
  return best;
}

function beforeTokenScore(item: Searchable, token: string): number {
  const name = beforeBestTier(item.nameText, token, BEFORE_NAME_TIERS);
  if (name) return name;
  const keyword = beforeBestTier(item.searchText, token, BEFORE_KEYWORD_TIERS);
  if (keyword) return keyword;
  const substring = token.length >= 2 || !/[a-z0-9]/.test(token);
  return substring && item.searchText.includes(token) ? 10 : 0;
}

function beforeSearch<T extends Searchable>(items: readonly T[], query: string): T[] {
  const tokens = beforeFold(query)
    .split(/[\s:,]+/u)
    .filter(Boolean);
  if (tokens.length === 0) return items.slice();
  const scored: { item: T; score: number }[] = [];
  outer: for (const item of items) {
    let score = 0;
    for (const token of tokens) {
      const s = beforeTokenScore(item, token);
      if (s === 0) continue outer;
      score += s;
    }
    scored.push({ item, score: score * 1000 - Math.min(999, item.nameText.length) });
  }
  scored.sort((a, b) => b.score - a.score || a.item.index - b.item.index);
  return scored.map((entry) => entry.item);
}

const BEFORE_ASSET_ID = /^sha256-[0-9a-f]{64}$/;
const BEFORE_SYMBOL_NAME = /^[a-z0-9]+(\.[a-z0-9]+)*$/;
const BEFORE_EMOJI = new RegExp("^\\p{RGI_Emoji}$", "v");

function beforeDecodeIcon(text: string): unknown {
  if (!text) return null;
  for (const kind of ["image", "svg"] as const) {
    if (text.startsWith(`${kind}:`)) {
      const id = text.slice(kind.length + 1);
      return BEFORE_ASSET_ID.test(id) ? { [kind]: id } : null;
    }
  }
  if (new TextEncoder().encode(text).length <= 32 && BEFORE_EMOJI.test(text)) return { emoji: text };
  if (text.length <= 128 && BEFORE_SYMBOL_NAME.test(text)) return { symbol: text };
  return null;
}

// ---- Dataset setup (same shape as bench/icon-picker/model-bench.ts) ----

function syntheticCatalog(count = 8500, categoryCount = 30): SymbolCatalog {
  const stems = [
    "person",
    "folder",
    "star",
    "heart",
    "car",
    "cloud",
    "arrow",
    "circle",
    "square",
    "bolt",
    "leaf",
    "bell",
  ];
  const names: string[] = [];
  const keywords: string[] = [];
  for (let i = 0; names.length < count; i++) {
    const base = `${stems[i % stems.length]}.${Math.floor(i / stems.length)}`;
    for (const name of [base, `${base}.fill`]) {
      if (names.length < count) {
        names.push(name);
        keywords.push(i % 3 === 0 ? `keyword${i % 97} tag${i % 13}` : "");
      }
    }
  }
  const categories = Array.from({ length: categoryCount }, (_, c) => ({
    key: `category${c}`,
    icon: "circle",
    members: names.map((_, index) => index).filter((index) => index % categoryCount === c || (index * 7) % 53 === c),
  }));
  return { names, keywords, categories };
}

const rawTable = raw as unknown as RawEmojiTable;
const catalog = syntheticCatalog();
const symQueries = ["person.crop.circle", "star", "favorite", "keyword12", "arrow.up", "zzz"];
const emoQueries = ["thumbs up", "cat", "いいね", "heart", "smile"];

const symPrefixes: string[] = [];
for (const q of symQueries) {
  for (let i = 1; i <= q.length; i += 1) symPrefixes.push(q.slice(0, i));
}
const emoPrefixes: string[] = [];
for (const q of emoQueries) {
  for (let i = 1; i <= q.length; i += 1) emoPrefixes.push(q.slice(0, i));
}

const beforeSyms = beforeSymbolItems(catalog.names, catalog.keywords);
const afterSyms = symbolItems(catalog.names, catalog.keywords);
const emojiWarm = decodeEmojiTable(rawTable);
warmSearch(emojiWarm);
const freshEmojiTables = Array.from({ length: ROUNDS + 2 }, () => decodeEmojiTable(rawTable));

const wireIcons: string[] = [...catalog.names, ...emojiWarm.records.map((r) => r.emoji)];

const beforeConfigStatic = beforeConfigureCatalog(catalog);
const symbolTabSections: GridSection<PickerCell>[] = [
  ...beforeConfigStatic.symbolCategories.map((entry) => ({
    id: `symbolCategory.${entry.key}`,
    title: entry.key,
    items: entry.members.map((idx) => beforeConfigStatic.symbolCells[idx]!),
  })),
  {
    id: "symbolCategory.other",
    title: "other",
    items: beforeConfigStatic.uncategorized.map((idx) => beforeConfigStatic.symbolCells[idx]!),
  },
];

function median(xs: number[]): number {
  const s = [...xs].sort((a, b) => a - b);
  return s[Math.floor(s.length / 2)]!;
}

interface BenchCase {
  name: string;
  before: () => number;
  after: () => number;
}

const cases: BenchCase[] = [
  {
    name: "warmSearch (1,914 emoji)",
    before: () => beforeBuildEmojiSearch(rawTable),
    after: () => {
      // Rebuild fresh EmojiRecord instances only during setup; time only warmSearch?
      // To keep paired timing self-contained without mutating shared records, time both
      // fresh build passes identically (beforeBuildEmojiSearch also splits shortcodes + builds search).
      const table = freshEmojiTables.pop() ?? decodeEmojiTable(rawTable);
      warmSearch(table);
      let checksum = 0;
      for (const r of table.records) {
        checksum = (checksum + (r.nameText.length - 2) + r.searchText.length) | 0;
      }
      return checksum;
    },
  },
  {
    name: "symbolItems (8,500 symbols)",
    before: () => {
      const items = beforeSymbolItems(catalog.names, catalog.keywords);
      return items.length * 31 + items[0]!.name.length + items[items.length - 1]!.name.length;
    },
    after: () => {
      const items = symbolItems(catalog.names, catalog.keywords);
      return items.length * 31 + items[0]!.name.length + items[items.length - 1]!.name.length;
    },
  },
  {
    name: "configure (8,500 syms, 30 cats)",
    before: () => {
      const r = beforeConfigureCatalog(catalog);
      return r.symbolCells.length * 17 + r.symbolCategories.length * 7 + r.uncategorized.length;
    },
    after: () => {
      const store = new PickerStore({ emoji: emojiWarm, titles: (id) => id });
      store.configure(catalog, 170);
      const snap = store.getSnapshot();
      const symsOpt = snap.categories.find((c) => c.id === SYMBOLS_CATEGORY)!;
      const otherOpt = snap.categories.find((c) => c.id === "symbolCategory.other");
      const catCount = snap.categories.filter((c) => c.kind === "symbol" && c.id !== "symbolCategory.other").length;
      return symsOpt.count * 17 + catCount * 7 + (otherOpt?.count ?? 0);
    },
  },
  {
    name: "layoutGrid (13,150 symbol cells)",
    before: () => {
      const l = beforeLayoutGrid(symbolTabSections, 8, { cell: 72, header: 34 });
      return l.items.length * 13 + l.rows.length * 7 + l.height;
    },
    after: () => {
      const l = layoutGrid(symbolTabSections, 8, { cell: 72, header: 34 });
      return l.items.length * 13 + l.rows.length * 7 + l.height;
    },
  },
  {
    name: "search symbols (50 keystrokes)",
    before: () => {
      let cs = 0;
      for (const q of symPrefixes) {
        const hits = beforeSearch(beforeSyms, q);
        cs = (Math.imul(cs, 31) + hits.length + (hits[0]?.index ?? -1) * 7 + (hits[hits.length - 1]?.index ?? -1)) | 0;
      }
      return cs;
    },
    after: () => {
      let cs = 0;
      for (const q of symPrefixes) {
        const hits = search(afterSyms, q);
        cs = (Math.imul(cs, 31) + hits.length + (hits[0]?.index ?? -1) * 7 + (hits[hits.length - 1]?.index ?? -1)) | 0;
      }
      return cs;
    },
  },
  {
    name: "search emoji (25 keystrokes)",
    before: () => {
      let cs = 0;
      for (const q of emoPrefixes) {
        const hits = beforeSearch(emojiWarm.records, q);
        cs = (Math.imul(cs, 31) + hits.length + (hits[0]?.index ?? -1) * 7 + (hits[hits.length - 1]?.index ?? -1)) | 0;
      }
      return cs;
    },
    after: () => {
      let cs = 0;
      for (const q of emoPrefixes) {
        const hits = search(emojiWarm.records, q);
        cs = (Math.imul(cs, 31) + hits.length + (hits[0]?.index ?? -1) * 7 + (hits[hits.length - 1]?.index ?? -1)) | 0;
      }
      return cs;
    },
  },
  {
    name: "decodeIcon (10,414 wire values)",
    before: () => {
      let cs = 0;
      for (const w of wireIcons) {
        const v = beforeDecodeIcon(w);
        if (v) cs += 1;
      }
      return cs;
    },
    after: () => {
      let cs = 0;
      for (const w of wireIcons) {
        const v = decodeIcon(w);
        if (v) cs += 1;
      }
      return cs;
    },
  },
];

// Warmup pass + verify exact checksum parity before timing.
for (const c of cases) {
  const b = c.before();
  const a = c.after();
  if (b !== a) {
    throw new Error(`Checksum mismatch in ${c.name}: before=${b} after=${a}`);
  }
}

console.log(`Interleaved paired benchmark (${ROUNDS} rounds, median ms):\n`);
console.log("| Benchmark | BEFORE (ms) | AFTER (ms) | Speedup | Checksum |");
console.log("|---|---:|---:|---:|---:|");

for (const c of cases) {
  const bTimes: number[] = [];
  const aTimes: number[] = [];
  let lastChecksum = 0;
  for (let r = 0; r < ROUNDS; r += 1) {
    const beforeFirst = r % 2 === 0;
    let bCs: number;
    let aCs: number;
    if (beforeFirst) {
      const t0 = performance.now();
      bCs = c.before();
      bTimes.push(performance.now() - t0);
      const t1 = performance.now();
      aCs = c.after();
      aTimes.push(performance.now() - t1);
    } else {
      const t1 = performance.now();
      aCs = c.after();
      aTimes.push(performance.now() - t1);
      const t0 = performance.now();
      bCs = c.before();
      bTimes.push(performance.now() - t0);
    }
    if (bCs !== aCs) {
      throw new Error(`Checksum mismatch in ${c.name} round ${r}: before=${bCs} after=${aCs}`);
    }
    lastChecksum = aCs;
  }
  const bMed = median(bTimes);
  const aMed = median(aTimes);
  const speedup = bMed / Math.max(aMed, 1e-6);
  console.log(`| ${c.name} | ${bMed.toFixed(3)} | ${aMed.toFixed(3)} | **${speedup.toFixed(2)}×** | ${lastChecksum} |`);
}
// Keep fold/EmojiRecord imports referenced cleanly for lint.
void fold;
void EmojiRecord;
