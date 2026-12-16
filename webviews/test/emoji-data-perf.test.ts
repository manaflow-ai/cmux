import { expect, test } from "bun:test";
import rawEmoji from "../src/icon-picker/generated/emoji-data.json";
import { decodeEmojiTable, fold, warmSearch, type RawEmojiTable } from "../src/icon-picker/emojiData";
import { loadEmojiShortcodes } from "../src/agent-session/acpmux/emojiShortcodes";

function referenceFold(text: string): string {
  return text
    .normalize("NFKC")
    .toLowerCase()
    .replace(/[ァ-ヶ]/g, (ch) => String.fromCharCode(ch.charCodeAt(0) - 0x60));
}

function referenceWords(text: string): string[] {
  return referenceFold(text)
    .split(/[\s|:,.!?()'"“”・、。_-]+/u)
    .filter(Boolean);
}

test("fold and lazy EmojiRecord.build match reference NFKC/kana folding across the full emoji table", () => {
  const raw = rawEmoji as unknown as RawEmojiTable;
  const decoded = decodeEmojiTable(raw);
  expect(decoded.records.length).toBeGreaterThan(1500);

  for (let i = 0; i < raw.rows.length; i += 1) {
    const [, , , nameEn, keywordsEn, nameJa, keywordsJa, codes] = raw.rows[i]!;
    const record = decoded.records[i]!;
    const expectedName = `\n${referenceFold(nameEn)}\n${referenceFold(nameJa)}`;
    expect(record.nameText).toBe(expectedName);

    const expectedTokens = new Set<string>([
      referenceFold(nameEn),
      referenceFold(nameJa),
      ...referenceWords(nameEn),
      ...referenceWords(nameJa),
    ]);
    for (const code of codes ? codes.split("|") : []) expectedTokens.add(referenceFold(code));
    for (const kw of `${keywordsEn}|${keywordsJa}`.split("|")) {
      if (!kw) continue;
      expectedTokens.add(referenceFold(kw));
      for (const word of referenceWords(kw)) expectedTokens.add(word);
    }
    const actualTokens = new Set(record.searchText.split("\n").filter(Boolean));
    expect(actualTokens).toEqual(expectedTokens);
  }
});

test("fold handles ASCII, fullwidth NFKC, katakana, and bounded cache eviction identically to reference", () => {
  const samples = [
    "",
    "Grinning Face",
    "slightly_smiling_face",
    "ＡＢＣ１２３",
    "ニコニコ・カタカナ",
    "スマイル (Smile!)",
    "café naïve résumé",
  ];
  for (const s of samples) {
    expect(fold(s)).toBe(referenceFold(s));
  }
  // Exercise cache eviction well past the 1024-entry bound.
  for (let i = 0; i < 2000; i += 1) {
    const key = `Token_${i}_カタカナ`;
    expect(fold(key)).toBe(referenceFold(key));
  }
  expect(fold("ニコニコ・カタカナ")).toBe(referenceFold("ニコニコ・カタカナ"));
});

test("loadEmojiShortcodes does not schedule eager background warmIdle indexing", async () => {
  const scheduledDelays: number[] = [];
  const origSetTimeout = globalThis.setTimeout;
  const origIdle = globalThis.requestIdleCallback;
  let idleCalls = 0;
  globalThis.setTimeout = ((fn: TimerHandler, delay?: number, ...args: unknown[]) => {
    scheduledDelays.push(Number(delay ?? 0));
    return origSetTimeout(fn, delay, ...args);
  }) as typeof setTimeout;
  if (origIdle) {
    globalThis.requestIdleCallback = ((cb: IdleRequestCallback, opts?: IdleRequestOptions) => {
      idleCalls += 1;
      return origIdle(cb, opts);
    }) as typeof requestIdleCallback;
  }
  try {
    const data = await loadEmojiShortcodes();
    expect(data.records.length).toBeGreaterThan(1500);
    expect(scheduledDelays.includes(2_000)).toBe(false);
    expect(idleCalls).toBe(0);
  } finally {
    globalThis.setTimeout = origSetTimeout;
    if (origIdle) globalThis.requestIdleCallback = origIdle;
  }
});

test("warmSearch stays fast across the entire bundled emoji table", () => {
  const table = decodeEmojiTable(rawEmoji as unknown as RawEmojiTable);
  const t0 = performance.now();
  warmSearch(table);
  const elapsed = performance.now() - t0;
  expect(elapsed).toBeLessThan(150);
});
