// Ranked search over picker items (emoji and symbols share it). Every query token must match;
// a token scores by where it matches: the whole name, a name prefix, a word prefix in the name,
// a keyword prefix, or (two characters or more, needed for Japanese, which has no spaces)
// anywhere in the text. Ties keep recents first, then the table order.
import { fold } from "./emojiData";

export interface Searchable {
  readonly index: number;
  /** "\n"-prefixed folded names. */
  readonly nameText: string;
  /** "\n"-prefixed folded names, words and keywords. */
  readonly searchText: string;
}

export function queryTokens(query: string): string[] {
  return fold(query)
    .split(/[\s:,]+/u)
    .filter(Boolean);
}

const UNICODE_WORD_RE = /[\p{L}\p{N}]/u;
const ASCII_ALNUM_RE = /[a-z0-9]/;

// Fast ASCII check before falling back to Unicode property regex; matches `isWordChar(text[pos])`.
function isWordCharAt(text: string, pos: number): boolean {
  if (pos < 0 || pos >= text.length) return false;
  const c = text.charCodeAt(pos);
  if (c < 128) {
    return (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57);
  }
  return UNICODE_WORD_RE.test(text[pos]!);
}

/**
 * Scores of a match, best first: the whole entry, a whole word that starts the entry, a whole
 * word elsewhere, a word prefix that starts the entry, a word prefix elsewhere.
 */
type Tiers = readonly [number, number, number, number, number];
const NAME_TIERS: Tiers = [100, 90, 80, 75, 70];
const KEYWORD_TIERS: Tiers = [50, 48, 46, 44, 40];

/**
 * Best tier of `token` inside `text` ("\n"-separated folded entries):
 * -1 when `token` is absent from `text`, 0 when present only mid-word, else the best tier score.
 */
function bestTierOrAbsent(text: string, token: string, tiers: Tiers): number {
  let at = text.indexOf(token);
  if (at < 0) return -1;
  const tLen = token.length;
  const maxTier = tiers[0];
  let best = 0;
  for (; at >= 0; at = text.indexOf(token, at + 1)) {
    const beforeCode = at > 0 ? text.charCodeAt(at - 1) : -1;
    const entryStart = beforeCode === 10;
    if (!entryStart && isWordCharAt(text, at - 1)) continue;
    const afterPos = at + tLen;
    const afterCode = afterPos < text.length ? text.charCodeAt(afterPos) : -1;
    const entryEnd = afterCode < 0 || afterCode === 10;
    const wordEnd = !isWordCharAt(text, afterPos);
    let tier: number;
    if (entryStart && entryEnd) tier = maxTier;
    else if (wordEnd) tier = entryStart ? tiers[1] : tiers[2];
    else tier = entryStart ? tiers[3] : tiers[4];
    if (tier > best) {
      best = tier;
      if (best === maxTier) return best;
    }
  }
  return best;
}

function tokenScore(item: Searchable, token: string, allowSubstring: boolean): number {
  const name = bestTierOrAbsent(item.nameText, token, NAME_TIERS);
  if (name > 0) return name;
  const keyword = bestTierOrAbsent(item.searchText, token, KEYWORD_TIERS);
  if (keyword > 0) return keyword;
  // keyword === 0 means `token` was already found mid-word in `searchText`; -1 means absent.
  return keyword === 0 && allowSubstring ? 10 : 0;
}

type SearchIndex = {
  length: number;
  byChar: Map<string, number[]>;
  byWordStartChar: Map<string, number[]>;
  byPair: Map<string, number[]>;
};

const INDEX_MIN_ITEMS = 32;
const searchIndexCache = new WeakMap<readonly Searchable[], SearchIndex>();

// Built lazily on the first search for a table so initial data decode never forces eager
// searchText materialization.
function getSearchIndex(items: readonly Searchable[]): SearchIndex {
  const cached = searchIndexCache.get(items);
  if (cached && cached.length === items.length) return cached;
  const byChar = new Map<string, number[]>();
  const byWordStartChar = new Map<string, number[]>();
  const byPair = new Map<string, number[]>();
  const seenChar = new Set<string>();
  const seenWordStart = new Set<string>();
  const seenPair = new Set<string>();
  const addText = (text: string) => {
    const len = text.length;
    for (let i = 0; i < len; i += 1) {
      const c0 = text.charCodeAt(i);
      if (c0 === 10) continue;
      const ch = text[i]!;
      seenChar.add(ch);
      if (i === 0 || text.charCodeAt(i - 1) === 10 || !isWordCharAt(text, i - 1)) {
        seenWordStart.add(ch);
      }
      if (i + 1 < len && text.charCodeAt(i + 1) !== 10) {
        seenPair.add(text.slice(i, i + 2));
      }
    }
  };
  for (let slot = 0; slot < items.length; slot += 1) {
    const item = items[slot]!;
    seenChar.clear();
    seenWordStart.clear();
    seenPair.clear();
    addText(item.nameText);
    addText(item.searchText);
    for (const ch of seenChar) {
      const bucket = byChar.get(ch);
      if (bucket) bucket.push(slot);
      else byChar.set(ch, [slot]);
    }
    for (const ch of seenWordStart) {
      const bucket = byWordStartChar.get(ch);
      if (bucket) bucket.push(slot);
      else byWordStartChar.set(ch, [slot]);
    }
    for (const pair of seenPair) {
      const bucket = byPair.get(pair);
      if (bucket) bucket.push(slot);
      else byPair.set(pair, [slot]);
    }
  }
  const index: SearchIndex = { length: items.length, byChar, byWordStartChar, byPair };
  searchIndexCache.set(items, index);
  return index;
}

const EMPTY_BOOST: ReadonlyMap<number, number> = new Map();

/**
 * The items matching every token, best first. `boost` (recents) breaks ties and adds a small
 * bonus so a frequent emoji outranks an equally good match; `limit` caps the result.
 */
export function search<T extends Searchable>(
  items: readonly T[],
  query: string,
  boost: ReadonlyMap<number, number> = EMPTY_BOOST,
  limit = Infinity,
): T[] {
  const tokens = queryTokens(query);
  if (tokens.length === 0) return items.slice(0, limit);
  if (limit <= 0 || items.length === 0) return [];

  const allowSub = tokens.map((token) => token.length >= 2 || !ASCII_ALNUM_RE.test(token));
  const hasBoost = boost.size > 0;
  const scored: { item: T; score: number }[] = [];

  if (items.length >= INDEX_MIN_ITEMS) {
    const index = getSearchIndex(items);
    let candidates: number[] | undefined;
    for (let t = 0; t < tokens.length; t += 1) {
      const token = tokens[t]!;
      if (token.length >= 2) {
        const head = index.byPair.get(token.slice(0, 2));
        if (!head) return [];
        if (!candidates || head.length < candidates.length) candidates = head;
        if (token.length >= 3) {
          const tail = index.byPair.get(token.slice(token.length - 2));
          if (!tail) return [];
          if (tail.length < candidates.length) candidates = tail;
        }
      } else {
        const bucket = allowSub[t] ? index.byChar.get(token[0]!) : index.byWordStartChar.get(token[0]!);
        if (!bucket) return [];
        if (!candidates || bucket.length < candidates.length) candidates = bucket;
      }
    }
    if (!candidates) return [];
    for (let c = 0; c < candidates.length; c += 1) {
      const item = items[candidates[c]!]!;
      let score = 0;
      let ok = true;
      for (let t = 0; t < tokens.length; t += 1) {
        const s = tokenScore(item, tokens[t]!, allowSub[t]!);
        if (s === 0) {
          ok = false;
          break;
        }
        score += s;
      }
      if (!ok) continue;
      // Shorter names first among equal scores ("red heart" before "heart with arrow").
      const bonus = hasBoost ? (boost.get(item.index) ?? 0) : 0;
      scored.push({ item, score: (score + bonus) * 1000 - Math.min(999, item.nameText.length) });
    }
  } else {
    for (let i = 0; i < items.length; i += 1) {
      const item = items[i]!;
      let score = 0;
      let ok = true;
      for (let t = 0; t < tokens.length; t += 1) {
        const s = tokenScore(item, tokens[t]!, allowSub[t]!);
        if (s === 0) {
          ok = false;
          break;
        }
        score += s;
      }
      if (!ok) continue;
      const bonus = hasBoost ? (boost.get(item.index) ?? 0) : 0;
      scored.push({ item, score: (score + bonus) * 1000 - Math.min(999, item.nameText.length) });
    }
  }

  scored.sort((a, b) => b.score - a.score || a.item.index - b.item.index);
  const count = Math.min(limit, scored.length);
  const out: T[] = [];
  for (let i = 0; i < count; i += 1) out.push(scored[i]!.item);
  return out;
}
