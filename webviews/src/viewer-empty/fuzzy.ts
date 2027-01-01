// The fuzzy filter of the path picker: the query's characters must appear in the name in order
// (case-insensitive). Higher scores rank first: a prefix match, then matches at word starts
// (after `-`, `_`, `.`, a space or a lower-to-upper case change), then contiguous runs. The same
// rules are meant for the app's palette picker, so both rank a folder level the same way.

function isAscii(value: string): boolean {
  for (let i = 0; i < value.length; i += 1) {
    if (value.charCodeAt(i) >= 128) return false;
  }
  return true;
}

function isWordStart(name: string, index: number): boolean {
  if (index <= 0 || index - 1 >= name.length) return true;
  const beforeCode = name.charCodeAt(index - 1);
  if (beforeCode === 45 || beforeCode === 95 || beforeCode === 46 || beforeCode === 32 || beforeCode === 47) {
    return true;
  }
  const char = name[index];
  if (beforeCode < 128) {
    // Uppercase ASCII before is not a lower-to-upper camelCase boundary.
    if (beforeCode >= 65 && beforeCode <= 90) return false;
    if (char !== undefined) {
      const charCode = char.charCodeAt(0);
      if (charCode < 128) return charCode >= 65 && charCode <= 90;
    }
  }
  const before = name[index - 1]!;
  return before === before.toLowerCase() && char !== char!.toLowerCase();
}

function fuzzyScoreLower(q: string, qAscii: boolean, name: string, n: string): number | null {
  if (n.startsWith(q)) return 1000 + (q.length === n.length ? 100 : 0) - n.length;
  let score = 0;
  let from = 0;
  let previous = -2;
  let first = -1;
  let allContiguous = true;
  if (qAscii) {
    const qLen = q.length;
    for (let i = 0; i < qLen; i += 1) {
      const index = n.indexOf(q[i]!, from);
      if (index < 0) return null;
      if (i === 0) first = index;
      else if (index === previous + 1) score += 8;
      else allContiguous = false;
      if (index === 0 || isWordStart(name, index)) score += 12;
      const gap = index - from;
      score -= gap < 6 ? gap : 6;
      previous = index;
      from = index + 1;
    }
    const contiguous = allContiguous ? first : n.indexOf(q);
    if (contiguous >= 0) score += 40 - (contiguous < 20 ? contiguous : 20);
    return score - n.length / 100;
  }
  for (const char of q) {
    const index = n.indexOf(char, from);
    if (index < 0) return null;
    if (index === previous + 1) score += 8;
    if (index === 0 || isWordStart(name, index)) score += 12;
    const gap = index - from;
    score -= gap < 6 ? gap : 6;
    previous = index;
    from = index + 1;
  }
  const contiguous = n.indexOf(q);
  if (contiguous >= 0) score += 40 - (contiguous < 20 ? contiguous : 20);
  return score - n.length / 100;
}

/** The match score of `query` in `name`, or null when it does not match. An empty query is 0. */
export function fuzzyScore(query: string, name: string): number | null {
  if (query === "") return 0;
  const q = query.toLowerCase();
  return fuzzyScoreLower(q, isAscii(q), name, name.toLowerCase());
}

/**
 * `items` filtered by `query`: the names that start with it first, in the order given (the
 * level's Finder order, `c2` before `c10`, recent ones first), then the other matches by score
 * (R89 ranking, the same as the app's palette picker); ties keep their order. Without a query the
 * order is unchanged.
 */
export function fuzzyFilter<T>(items: readonly T[], query: string, name: (item: T) => string): T[] {
  if (query === "") return items.slice();
  const wanted = query.toLowerCase();
  const qAscii = isAscii(wanted);
  const prefix: T[] = [];
  const scored: Array<{ item: T; score: number; index: number }> = [];
  for (let index = 0; index < items.length; index += 1) {
    const item = items[index]!;
    const rawName = name(item);
    const lowerName = rawName.toLowerCase();
    if (lowerName.startsWith(wanted)) {
      prefix.push(item);
      continue;
    }
    const score = fuzzyScoreLower(wanted, qAscii, rawName, lowerName);
    if (score !== null) scored.push({ item, score, index });
  }
  if (scored.length > 1) scored.sort((a, b) => b.score - a.score || a.index - b.index);
  for (let i = 0; i < scored.length; i += 1) prefix.push(scored[i]!.item);
  return prefix;
}
