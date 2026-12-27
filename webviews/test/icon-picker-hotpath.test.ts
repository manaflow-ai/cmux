import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import rawEmoji from "../src/icon-picker/generated/emoji-data.json";
import {
  decodeEmojiTable,
  EmojiRecord,
  fold,
  isWhitespaceCode,
  warmSearch,
  type RawEmojiTable,
} from "../src/icon-picker/emojiData";
import { layoutGrid, sectionAt, type GridMetrics, type GridSection } from "../src/icon-picker/gridModel";
import { decodeIcon, isAssetID, isEmoji, utf8ByteLengthExceeds, type IconValue } from "../src/icon-picker/iconValue";
import { queryTokens, search, type Searchable } from "../src/icon-picker/search";
import { ALL_CATEGORIES, PickerStore, RECENT_CATEGORY, SYMBOLS_CATEGORY } from "../src/icon-picker/store";
import { sanitizeSVG } from "../src/icon-picker/svgSanitize";
import { symbolItems, type SymbolCatalog } from "../src/icon-picker/symbols";

// Reference implementations mirroring the pre-optimization logic verbatim.
function refFold(text: string): string {
  return text
    .normalize("NFKC")
    .toLowerCase()
    .replace(/[ァ-ヶ]/g, (ch) => String.fromCharCode(ch.charCodeAt(0) - 0x60));
}

function refQueryTokens(query: string): string[] {
  return refFold(query)
    .split(/[\s:,]+/u)
    .filter(Boolean);
}

const refIsWordChar = (ch: string | undefined) => !!ch && /[\p{L}\p{N}]/u.test(ch) && ch !== "\n";
const REF_NAME_TIERS = [100, 90, 80, 75, 70] as const;
const REF_KEYWORD_TIERS = [50, 48, 46, 44, 40] as const;

function refBestTier(text: string, token: string, tiers: readonly [number, number, number, number, number]): number {
  let best = 0;
  for (let at = text.indexOf(token); at >= 0; at = text.indexOf(token, at + 1)) {
    const before = text[at - 1];
    const after = text[at + token.length];
    const entryStart = before === "\n";
    if (!entryStart && refIsWordChar(before)) continue;
    const entryEnd = after === undefined || after === "\n";
    const wordEnd = !refIsWordChar(after);
    let tier: number;
    if (entryStart && entryEnd) tier = tiers[0];
    else if (wordEnd) tier = entryStart ? tiers[1] : tiers[2];
    else tier = entryStart ? tiers[3] : tiers[4];
    best = Math.max(best, tier);
  }
  return best;
}

function refTokenScore(item: Searchable, token: string): number {
  const name = refBestTier(item.nameText, token, REF_NAME_TIERS);
  if (name) return name;
  const keyword = refBestTier(item.searchText, token, REF_KEYWORD_TIERS);
  if (keyword) return keyword;
  const substring = token.length >= 2 || !/[a-z0-9]/.test(token);
  return substring && item.searchText.includes(token) ? 10 : 0;
}

function refSearch<T extends Searchable>(
  items: readonly T[],
  query: string,
  boost: ReadonlyMap<number, number> = new Map(),
  limit = Infinity,
): T[] {
  const tokens = refQueryTokens(query);
  if (tokens.length === 0) return items.slice(0, limit);
  const scored: { item: T; score: number }[] = [];
  outer: for (const item of items) {
    let score = 0;
    for (const token of tokens) {
      const s = refTokenScore(item, token);
      if (s === 0) continue outer;
      score += s;
    }
    scored.push({ item, score: (score + (boost.get(item.index) ?? 0)) * 1000 - Math.min(999, item.nameText.length) });
  }
  scored.sort((a, b) => b.score - a.score || a.item.index - b.item.index);
  const out: T[] = [];
  for (const { item } of scored) {
    if (out.length >= limit) break;
    out.push(item);
  }
  return out;
}

function refSymbolItems(names: readonly string[], keywords: readonly string[] = []) {
  return names.map((name, index) => {
    const words = name.split(".");
    const extra = keywords[index] ? refFold(keywords[index]!).split(/\s+/u).filter(Boolean) : [];
    return {
      index,
      name,
      nameText: `\n${words.join(" ")}\n${name}`,
      searchText: `\n${words.join("\n")}\n${name}${extra.map((word) => `\n${word}`).join("")}`,
    };
  });
}

function refLayoutGrid<T>(sections: readonly GridSection<T>[], columns: number, metrics: GridMetrics) {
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

function refSectionAt(layout: ReturnType<typeof layoutGrid>, top: number): string | null {
  const { sections } = layout;
  for (let index = sections.length - 1; index >= 0; index--) {
    if (sections[index]!.top <= top) return sections[index]!.id;
  }
  return sections[0]?.id ?? null;
}

function makeSyntheticCatalog(count = 1500, categoryCount = 12): SymbolCatalog {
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
  for (let i = 0; names.length < count; i += 1) {
    const base = `${stems[i % stems.length]}.${Math.floor(i / stems.length)}`;
    for (const name of [base, `${base}.fill`]) {
      if (names.length < count) {
        names.push(name);
        keywords.push(
          i % 5 === 0
            ? `Keyword${i % 97}  tag${i % 13}\tカタカナ`
            : i % 3 === 0
              ? `open paper speaker ${stems[(i + 3) % stems.length]}`
              : "",
        );
      }
    }
  }
  const categories = [
    { key: "multicolor", icon: "rainbow", members: names.map((_, i) => i).filter((i) => i % 11 === 0) },
    { key: "all", icon: "square", members: [0, 1, 2] },
    ...Array.from({ length: categoryCount }, (_, c) => ({
      key: `cat${c}`,
      icon: "circle",
      // Include one out-of-bounds index in category 0 to exercise member validation.
      members: [
        ...(c === 0 ? [-1, count + 5] : []),
        ...names.map((_, index) => index).filter((index) => index % categoryCount === c || (index * 7) % 31 === c),
      ],
    })),
  ];
  return { names, keywords, categories };
}

describe("icon-picker hot-path exhaustive parity", () => {
  test("isWhitespaceCode matches ECMAScript /\\s/ across all 65,536 UTF-16 code units", () => {
    const wsRe = /^\s$/;
    for (let code = 0; code <= 0xffff; code += 1) {
      expect(isWhitespaceCode(code)).toBe(wsRe.test(String.fromCharCode(code)));
    }
  });

  test("EmojiRecord handles fullwidth pipe U+FF5C and edge-case separators identically", () => {
    const rec = new EmojiRecord(
      0,
      "😀",
      "smileys-emotion",
      10,
      { en: "Smile-Face (Big!)", ja: "ニコニコ・スマイル「ＡＢＣ」" },
      "foo｜bar|baz_qux|カタカナ　テスト||trailing",
      ["SMILE_1", "grin"],
    );
    expect(rec.nameText).toBe(`\n${refFold("Smile-Face (Big!)")}\n${refFold("ニコニコ・スマイル「ＡＢＣ」")}`);
    const sepRe = /[\s|:,.!?()'"“”・、。_-]+/u;
    const expected = new Set<string>();
    const addRef = (s: string) => {
      const f = refFold(s);
      if (!f) return;
      expected.add(f);
      for (const w of f.split(sepRe)) if (w) expected.add(w);
    };
    addRef("Smile-Face (Big!)");
    addRef("ニコニコ・スマイル「ＡＢＣ」");
    expected.add(refFold("SMILE_1"));
    expected.add(refFold("grin"));
    for (const seg of "foo｜bar|baz_qux|カタカナ　テスト||trailing".split("|")) {
      if (seg) addRef(seg);
    }
    expect(new Set(rec.searchText.split("\n").filter(Boolean))).toEqual(expected);
  });

  test("symbolItems matches reference across edge-case names, whitespace, and Unicode keywords", () => {
    const names = [
      "",
      "star",
      "person.crop.circle.fill",
      ".leading.and.trailing.",
      "a..b",
      "1.circle.ar",
      "arrow.up.right.square",
      "UpperCase.Symbol",
    ];
    const keywords = [
      "",
      "  favorite   bookmark\t\nstar  ",
      "user\u3000カタカナ　ＡＢＣ",
      "   ",
      "one two three",
      "num-1",
      "",
      "MIXED case",
    ];
    const actual = symbolItems(names, keywords);
    const expected = refSymbolItems(names, keywords);
    expect(actual.length).toBe(expected.length);
    for (let i = 0; i < actual.length; i += 1) {
      expect(actual[i]!.index).toBe(expected[i]!.index);
      expect(actual[i]!.name).toBe(expected[i]!.name);
      expect(actual[i]!.nameText).toBe(expected[i]!.nameText);
      expect(actual[i]!.searchText).toBe(expected[i]!.searchText);
    }
  });

  test("queryTokens matches reference across ASCII, punctuation, fullwidth, and Japanese", () => {
    const samples = [
      "",
      "   ",
      ":::,,,",
      "thumbs up",
      "  :tada:,  party :  ",
      "person.crop.circle",
      "ＡＢＣ：１２３，カタカナ　ひらがな",
      "a,b:c\td\ne",
      "p",
      ".",
      "-",
    ];
    for (const q of samples) {
      expect(queryTokens(q)).toEqual(refQueryTokens(q));
    }
  });

  test("search matches reference across full emoji table, 1-char->2-char widening, Japanese, boost, and limits", () => {
    const table = decodeEmojiTable(rawEmoji as unknown as RawEmojiTable);
    warmSearch(table);
    const boost = new Map<number, number>([
      [table.records[0]!.index, 9],
      [table.records[15]!.index, 6],
      [table.records[100]!.index, 3],
    ]);

    // Specifically test 1-char ASCII -> 2-char widening ("p" -> "pe" -> "per", "a" -> "ap" -> "app"),
    // backspace narrowing, multi-token queries, Japanese prefixes, punctuation, and non-matching queries.
    const querySequences = [
      ["p", "pe", "per", "pers", "per", "pe", "p"],
      ["o", "op", "ope", "open"],
      ["a", "ap", "app", "appl", "apple"],
      ["t", "th", "thu", "thum", "thumb", "thumbs", "thumbs ", "thumbs u", "thumbs up"],
      ["い", "いい", "いいね", "いい", "い"],
      ["ス", "スマ", "スマイ", "スマイル"],
      ["h", "he", "hea", "hear", "heart", "heart r", "heart red"],
      ["c", "ca", "cat", "cat f", "cat face"],
      ["z", "zz", "zzz"],
      ["1", "10", "100"],
      [".", "-", "_", ":smile:", "smile, face"],
      ["", "   "],
    ];

    for (const seq of querySequences) {
      for (const q of seq) {
        const got = search(table.records, q);
        const want = refSearch(table.records, q);
        expect(got.map((r) => r.index)).toEqual(want.map((r) => r.index));

        const gotBoost = search(table.records, q, boost, 25);
        const wantBoost = refSearch(table.records, q, boost, 25);
        expect(gotBoost.map((r) => r.index)).toEqual(wantBoost.map((r) => r.index));
      }
    }
    expect(search(table.records, "heart", boost, 0)).toEqual([]);
  });

  test("search matches reference across 1,500 lazy SymbolRecords with zero mismatches on 150+ queries", () => {
    const catalog = makeSyntheticCatalog(1500, 12);
    const items = symbolItems(catalog.names, catalog.keywords);
    const refItems = refSymbolItems(catalog.names, catalog.keywords);

    const queries = [
      // Prefix typing sequences including 1->2 char widening (`p` -> `pe` matches `paper`/`speaker`/`open`)
      "p",
      "pe",
      "per",
      "pers",
      "person",
      "person.",
      "person.0",
      "person.0.fill",
      "person.crop.circle",
      "o",
      "op",
      "open",
      "a",
      "ap",
      "ap",
      "er",
      "k",
      "ke",
      "key",
      "keyword12",
      "keyword12 tag",
      "keyword12 tag1",
      "s",
      "st",
      "sta",
      "star",
      "star fill",
      "star.1",
      "f",
      "fi",
      "fil",
      "fill",
      "カタカナ",
      "かたかな",
      "かた",
      "z",
      "zz",
      "zzz",
      "0",
      "1",
      "9",
      "99",
      ".",
      ".fill",
    ];

    // Add deterministic pseudo-random queries for fuzz coverage.
    let seed = 0x517cc1b7;
    const nextInt = (max: number) => {
      seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
      return seed % max;
    };
    const alphabet = "abcdefghijklmnopqrstuvwxyz0123456789. ";
    for (let i = 0; i < 120; i += 1) {
      const len = 1 + nextInt(6);
      let q = "";
      for (let j = 0; j < len; j += 1) q += alphabet[nextInt(alphabet.length)]!;
      queries.push(q);
    }

    for (const q of queries) {
      const got = search(items, q);
      const want = refSearch(refItems, q);
      expect(got.map((x) => x.index)).toEqual(want.map((x) => x.index));
    }
  });

  test("search handles custom Searchable items with disjoint nameText/searchText and small array mutations", () => {
    const custom: Searchable[] = Array.from({ length: 40 }, (_, i) => ({
      index: i,
      nameText: `\nalpha${i}\nonlyname${i}`,
      searchText: `\nbeta${i}\nmidwordtoken${i}`,
    }));
    for (const q of ["alpha", "onlyname12", "beta", "word", "token3", "a", "b", "w"]) {
      expect(search(custom, q).map((x) => x.index)).toEqual(refSearch(custom, q).map((x) => x.index));
    }

    // Small mutable array (< 32 items)
    const small: Searchable[] = [
      { index: 0, nameText: "\napple", searchText: "\napple\nfruit" },
      { index: 1, nameText: "\nbanana", searchText: "\nbanana\nfruit" },
    ];
    expect(search(small, "fruit").map((x) => x.index)).toEqual([0, 1]);
    small.push({ index: 2, nameText: "\ncherry", searchText: "\ncherry\nfruit" });
    expect(search(small, "fruit").map((x) => x.index)).toEqual([0, 1, 2]);
    small[1] = { index: 1, nameText: "\navocado", searchText: "\navocado\ngreen" };
    expect(search(small, "green").map((x) => x.index)).toEqual([1]);
    expect(search(small, "banana")).toEqual([]);
  });

  test("layoutGrid and sectionAt match reference across empty, untitled, and multi-section grids", () => {
    const metrics: GridMetrics = { cell: 72, header: 34 };
    const sections: GridSection<string>[] = [
      { id: "empty", title: "Empty", items: [] },
      { id: "untitled", title: "", items: ["u0", "u1", "u2"] },
      { id: "s1", title: "Section 1", items: Array.from({ length: 17 }, (_, i) => `a${i}`) },
      { id: "s2", title: "Section 2", items: ["b0"] },
      { id: "s3", title: "Section 3", items: Array.from({ length: 8 }, (_, i) => `c${i}`) },
    ];
    for (const cols of [1, 3, 8]) {
      const actual = layoutGrid(sections, cols, metrics);
      const expected = refLayoutGrid(sections, cols, metrics);
      expect(actual).toEqual(expected as typeof actual);
      for (let top = -20; top <= actual.height + 50; top += 11) {
        expect(sectionAt(actual, top)).toBe(refSectionAt(actual, top));
      }
    }
    const emptyLayout = layoutGrid([], 8, metrics);
    expect(sectionAt(emptyLayout, 0)).toBeNull();
  });

  test("PickerStore preserves full state invariants across configure, search, categories, recents, and language", () => {
    const emoji = decodeEmojiTable(rawEmoji as unknown as RawEmojiTable);
    const catalog = makeSyntheticCatalog(300, 6);
    let clock = 1_700_000_000_000;
    const store = new PickerStore({
      emoji,
      titles: (id) => `t:${id}`,
      now: () => (clock += 1000),
    });
    store.setWidth(576);
    store.configure(catalog, 170);

    // Categories include all, emoji groups, sfSymbols, 6 shown categories, and uncategorized ("other")
    const snap0 = store.getSnapshot();
    expect(snap0.categories.some((c) => c.id === ALL_CATEGORIES)).toBe(true);
    expect(snap0.categories.some((c) => c.id === SYMBOLS_CATEGORY)).toBe(true);
    expect(snap0.categories.some((c) => c.id === "symbolCategory.cat0")).toBe(true);
    expect(snap0.categories.some((c) => c.id === "symbolCategory.all")).toBe(false);
    expect(snap0.categories.some((c) => c.id === "symbolCategory.multicolor")).toBe(true);

    // Search both emoji and symbols, verify exact hits
    store.setQuery("star");
    const starSnap = store.getSnapshot();
    expect(starSnap.layout.sections.map((s) => s.id)).toEqual(["results.emoji", "results.sfSymbols"]);
    expect(starSnap.layout.items.length).toBeGreaterThan(20);

    // Pick a symbol and an emoji to populate recents (exercises lazy symbolByName + searchBoost + categoryOptions invalidation)
    const symCell = starSnap.layout.items.find((c) => c.symbol !== undefined)!;
    const emoCell = starSnap.layout.items.find((c) => c.emoji !== undefined)!;
    store.pick(symCell);
    store.pick(emoCell);

    expect(store.getSnapshot().categories.some((c) => c.id === RECENT_CATEGORY)).toBe(true);
    store.setCategory(RECENT_CATEGORY);
    store.setQuery("");
    expect(store.getSnapshot().layout.items.map((c) => c.key)).toEqual([emoCell.key, symCell.key]);

    // Search within recent category
    store.setQuery(symCell.symbol!.split(".")[0]!);
    expect(store.getSnapshot().layout.items.some((c) => c.key === symCell.key)).toBe(true);

    // Switch to sfSymbols, then language change refreshes labels and clears caches
    store.setCategory(SYMBOLS_CATEGORY);
    store.setQuery("");
    const symCountBefore = store.getSnapshot().layout.items.length;
    expect(symCountBefore).toBeGreaterThan(catalog.names.length);
    store.setLanguage("ja");
    store.setCategory("smileys-emotion");
    expect(store.getSnapshot().layout.items[0]!.label).toBe(emoji.records[0]!.names.ja);
  });

  test("iconValue decodeIcon, isEmoji, isAssetID, and utf8ByteLengthExceeds match reference across full emoji table & edge cases", () => {
    const encoder = new TextEncoder();
    const emojiRe = new RegExp("^\\p{RGI_Emoji}$", "v");
    const assetRe = /^sha256-[0-9a-f]{64}$/;
    const symRe = /^[a-z0-9]+(\.[a-z0-9]+)*$/;
    const refIsEmoji = (s: string) => encoder.encode(s).length <= 32 && emojiRe.test(s);
    const refDecode = (text: string | null | undefined): IconValue | null => {
      if (!text) return null;
      for (const kind of ["image", "svg"] as const) {
        if (text.startsWith(`${kind}:`)) {
          const id = text.slice(kind.length + 1);
          return assetRe.test(id) ? (kind === "image" ? { image: id } : { svg: id }) : null;
        }
      }
      if (refIsEmoji(text)) return { emoji: text };
      if (text.length <= 128 && symRe.test(text)) return { symbol: text };
      return null;
    };

    const table = decodeEmojiTable(rawEmoji as unknown as RawEmojiTable);
    const samples: Array<string | null | undefined> = [
      null,
      undefined,
      "",
      "star",
      "person.crop.circle.fill",
      "a.b.c",
      ".leading",
      "trailing.",
      "double..dot",
      "UPPER",
      "a".repeat(128),
      "a".repeat(129),
      "1️⃣",
      "#️⃣",
      "*️⃣",
      "🇺🇸",
      "👨‍👩‍👧‍👦",
      "🏴󠁧󠁢󠁳󠁣󠁴󠁿",
      "😀".repeat(8),
      "😀".repeat(9),
      "\uD800",
      "\uDFFF",
      "\uD800a",
      `image:sha256-${"a".repeat(64)}`,
      `svg:sha256-${"0123456789abcdef".repeat(4)}`,
      `image:sha256-${"A".repeat(64)}`,
      `svg:sha256-${"a".repeat(63)}`,
      `image:sha256-${"a".repeat(65)}`,
      "svg:not-an-asset",
      "not an icon!",
    ];
    for (const rec of table.records) {
      samples.push(rec.emoji);
      if (rec.tones) for (const t of rec.tones) samples.push(t);
    }

    for (const s of samples) {
      expect(decodeIcon(s)).toEqual(refDecode(s));
      if (typeof s === "string") {
        expect(isEmoji(s)).toBe(refIsEmoji(s));
        expect(isAssetID(s)).toBe(assetRe.test(s));
        const byteLen = encoder.encode(s).length;
        expect(utf8ByteLengthExceeds(s, byteLen)).toBe(false);
        if (byteLen > 0) expect(utf8ByteLengthExceeds(s, byteLen - 1)).toBe(true);
      }
    }
  });

  test("sanitizeSVG preserves exact allowlist and URL-reference security rules", () => {
    const { window } = new JSDOM("<!doctype html>");
    const prevSerializer = (globalThis as Record<string, unknown>).XMLSerializer;
    (globalThis as Record<string, unknown>).XMLSerializer = window.XMLSerializer;
    try {
      const parser = new window.DOMParser();
      const good = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><defs><linearGradient id="g_1-a.2"><stop offset="0%" stop-color="#fff"/></linearGradient></defs><path d="M0 0 L10 10" fill="url(#g_1-a.2)" stroke="#000"/><script>alert(1)</script></svg>`;
      const rGood = sanitizeSVG(good, parser);
      expect(rGood.ok).toBe(true);
      if (rGood.ok) {
        expect(rGood.svg).toContain('fill="url(#g_1-a.2)"');
        expect(rGood.svg).not.toContain("script");
      }

      const badUrl = `<svg xmlns="http://www.w3.org/2000/svg"><path fill="URL(https://evil.example/a)" stroke="url(#ok) url(bad)" d="M0 0"/></svg>`;
      const rBad = sanitizeSVG(badUrl, parser);
      expect(rBad.ok).toBe(true);
      if (rBad.ok) {
        expect(rBad.svg).not.toContain("evil.example");
        expect(rBad.svg).not.toContain("stroke=");
      }

      // Exact 64 KiB UTF-8 boundary (3-byte CJK chars)
      const cjkCount = Math.floor((64 * 1024 - 60) / 3);
      const justUnder = `<svg xmlns="http://www.w3.org/2000/svg"><desc>${"あ".repeat(cjkCount)}</desc></svg>`;
      const justOver = `<svg xmlns="http://www.w3.org/2000/svg"><desc>${"あ".repeat(cjkCount + 25)}</desc></svg>`;
      expect(sanitizeSVG(justUnder, parser).ok).toBe(true);
      expect(sanitizeSVG(justOver, parser)).toEqual({ ok: false, reason: "tooLarge" });
    } finally {
      if (prevSerializer === undefined) delete (globalThis as Record<string, unknown>).XMLSerializer;
      else (globalThis as Record<string, unknown>).XMLSerializer = prevSerializer;
    }
  });

  test("search handles non-ordered indices and fractional boosts identically to reference", () => {
    const unordered: Searchable[] = Array.from({ length: 48 }, (_, i) => ({
      index: 100 - i,
      nameText: `\nitem ${i}\nitem${i}`,
      searchText: `\nitem\n${i}\ntag${i % 5}`,
    }));
    const fracBoost = new Map<number, number>([
      [100 - 3, 2.5],
      [100 - 7, 2.25],
      [100 - 11, 2.75],
    ]);
    for (const q of ["item", "tag1", "i", "tag"]) {
      expect(search(unordered, q, fracBoost).map((x) => x.index)).toEqual(
        refSearch(unordered, q, fracBoost).map((x) => x.index),
      );
      expect(search(unordered, q, fracBoost, 10).map((x) => x.index)).toEqual(
        refSearch(unordered, q, fracBoost, 10).map((x) => x.index),
      );
    }
  });
});
