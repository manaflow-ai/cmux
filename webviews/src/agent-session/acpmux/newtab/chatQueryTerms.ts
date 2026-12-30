// The All chats search's operators as the field holds them (ask-b75ea23533, Leo 2026-11-18:
// "recency is usually what's desired"). acpmux reads them (cmux-tui chats/terms.rs: `since:7d`,
// `before:`, `harness:`, `in:`, `title:`, `-word`, `"a phrase"`); the When menu writes its
// `since:` into the field, so what the menu chose is what the search says.

export type ChatRecency = "any" | "day" | "week" | "month";
export const RECENCIES = ["any", "day", "week", "month"] as const satisfies readonly ChatRecency[];

const SINCE: Record<Exclude<ChatRecency, "any">, string> = { day: "since:1d", week: "since:7d", month: "since:30d" };

const LIVE_TOKEN_RE = /\S*"[^"]*"?\S*|\S+/g;
const UNICODE_WS_RE = /\s/;
const OPERATOR_KEYS = new Set([
  "since",
  "after",
  "before",
  "until",
  "harness",
  "agent",
  "in",
  "folder",
  "path",
  "title",
]);
const LIVE_REJECT_KEYS = new Set(["in", "folder", "path", "before", "until"]);

function isWsAt(text: string, index: number): boolean {
  const c = text.charCodeAt(index);
  if (c <= 32) return c === 32 || (c >= 9 && c <= 13);
  if (c < 128) return false;
  return UNICODE_WS_RE.test(text[index]!);
}

/// True when `text[start..end)` (assumed non-whitespace) matches `/^(?:since|after):\S+$/i`.
function isSinceRange(text: string, start: number, end: number): boolean {
  if (end - start < 7 || text.charCodeAt(start + 5) !== 58) return false;
  const c0 = text.charCodeAt(start) | 32;
  if (c0 === 115) {
    // since:
    return (
      (text.charCodeAt(start + 1) | 32) === 105 &&
      (text.charCodeAt(start + 2) | 32) === 110 &&
      (text.charCodeAt(start + 3) | 32) === 99 &&
      (text.charCodeAt(start + 4) | 32) === 101
    );
  }
  if (c0 === 97) {
    // after:
    return (
      (text.charCodeAt(start + 1) | 32) === 102 &&
      (text.charCodeAt(start + 2) | 32) === 116 &&
      (text.charCodeAt(start + 3) | 32) === 101 &&
      (text.charCodeAt(start + 4) | 32) === 114
    );
  }
  return false;
}

/// Matches `since:1d`, `since:7d`, `since:30d` (ASCII case-insensitive) without slicing.
function lookupSinceRange(text: string, start: number, end: number): Exclude<ChatRecency, "any"> | undefined {
  const len = end - start;
  if (len !== 8 && len !== 9) return undefined;
  if ((text.charCodeAt(start) | 32) !== 115) return undefined; // must be `since:`, not `after:`
  if ((text.charCodeAt(end - 1) | 32) !== 100) return undefined; // 'd'
  if (len === 8) {
    const d = text.charCodeAt(start + 6);
    if (d === 49) return "day"; // '1'
    if (d === 55) return "week"; // '7'
    return undefined;
  }
  return text.charCodeAt(start + 6) === 51 && text.charCodeAt(start + 7) === 48 ? "month" : undefined; // '3','0'
}

/// True when `text[start..end)` (assumed non-whitespace) matches the operator grammar:
/// `key:value` for a known key, or `-word` (second char not `-`).
function isOperatorRange(text: string, start: number, end: number): boolean {
  const len = end - start;
  if (len < 2) return false;
  if (text.charCodeAt(start) === 45) return text.charCodeAt(start + 1) !== 45;
  const colon = text.indexOf(":", start);
  if (colon < 0 || colon + 1 >= end) return false;
  const keyLen = colon - start;
  if (keyLen < 2 || keyLen > 7) return false;
  let hasUpper = false;
  for (let i = start; i < colon; i += 1) {
    const c = text.charCodeAt(i);
    if (c >= 97 && c <= 122) continue;
    if (c >= 65 && c <= 90) {
      hasUpper = true;
      continue;
    }
    return false;
  }
  const key = text.slice(start, colon);
  return OPERATOR_KEYS.has(hasUpper ? key.toLowerCase() : key);
}

/// The menu choice the query's `since:` names; "any" with none, and with a `since:` the menu does
/// not offer (the menu then shows no choice of its own: see `customRecency`).
export function recencyOf(query: string): ChatRecency {
  if (!query.includes(":")) return "any";
  // The last one counts, as acpmux reads it.
  let i = query.length;
  while (i > 0) {
    while (i > 0 && isWsAt(query, i - 1)) i -= 1;
    if (i === 0) break;
    const end = i;
    while (i > 0 && !isWsAt(query, i - 1)) i -= 1;
    if (isSinceRange(query, i, end)) {
      return lookupSinceRange(query, i, end) ?? "any";
    }
  }
  return "any";
}

/// Whether the query has a `since:` the menu does not offer (typed by hand).
export function customRecency(query: string): boolean {
  if (!query.includes(":")) return false;
  let i = query.length;
  while (i > 0) {
    while (i > 0 && isWsAt(query, i - 1)) i -= 1;
    if (i === 0) break;
    const end = i;
    while (i > 0 && !isWsAt(query, i - 1)) i -= 1;
    if (isSinceRange(query, i, end)) {
      return lookupSinceRange(query, i, end) === undefined;
    }
  }
  return false;
}

/// `query` with its `since:` set to `recency`'s (or taken out for "any"), at the end.
export function withRecency(query: string, recency: ChatRecency): string {
  const hasColon = query.includes(":");
  const len = query.length;
  let rest = "";
  let i = 0;
  while (i < len) {
    while (i < len && isWsAt(query, i)) i += 1;
    if (i >= len) break;
    const start = i;
    while (i < len && !isWsAt(query, i)) i += 1;
    if (hasColon && isSinceRange(query, start, i)) continue;
    const piece = start === 0 && i === len ? query : query.slice(start, i);
    rest = rest ? `${rest} ${piece}` : piece;
  }
  if (recency === "any") return rest;
  return rest ? `${rest} ${SINCE[recency]}` : SINCE[recency];
}

/// The query's plain words, operators taken out.
export function plainWords(query: string): string {
  const len = query.length;
  let out = "";
  let i = 0;
  while (i < len) {
    while (i < len && isWsAt(query, i)) i += 1;
    if (i >= len) break;
    const start = i;
    while (i < len && !isWsAt(query, i)) i += 1;
    if (isOperatorRange(query, start, i)) continue;
    const piece = start === 0 && i === len ? query : query.slice(start, i);
    out = out ? `${out} ${piece}` : piece;
  }
  if (!out) return "";
  const unquoted = out.includes('"') ? out.replaceAll('"', "") : out;
  return unquoted.toLowerCase();
}

/// Whether the query is When's `since:` alone: the list it reads follows the index's changes as
/// the unsearched list does.
export function recencyOnly(query: string): boolean {
  if (!query.includes(":")) return false;
  const len = query.length;
  let sawAny = false;
  let i = 0;
  while (i < len) {
    while (i < len && isWsAt(query, i)) i += 1;
    if (i >= len) break;
    const start = i;
    while (i < len && !isWsAt(query, i)) i += 1;
    sawAny = true;
    if (!isSinceRange(query, start, i)) return false;
  }
  return sawAny;
}

/// Whether a live chat (a title and a harness, no folder) passes the query as acpmux's filter would:
/// every plain word in the title in any order, `title:` and `harness:` too, no `-word`, and no
/// `in:` or `before:` (a live chat is in use now, so within any `since:`).
type LivePredicate =
  | { kind: "title"; value: string }
  | { kind: "harness"; value: string }
  | { kind: "exclude"; value: string };

type CompiledLiveQuery = {
  rejectAll: boolean;
  needsTitle: boolean;
  needsHarness: boolean;
  predicates: LivePredicate[];
};

const LIVE_QUERY_CACHE_LIMIT = 64;
const liveQueryCache = new Map<string, CompiledLiveQuery>();

function pushLiveToken(
  piece: string,
  predicates: LivePredicate[],
  state: { rejectAll: boolean; needsTitle: boolean; needsHarness: boolean },
): boolean {
  const hasQuote = piece.includes('"');
  const text = hasQuote ? piece.replaceAll('"', "") : piece;
  const colon = text.indexOf(":");
  if (colon > 0 && colon + 1 < text.length) {
    let validKey = true;
    for (let i = 0; i < colon; i += 1) {
      const c = text.charCodeAt(i);
      if (c < 97 || c > 122) {
        validKey = false;
        break;
      }
    }
    if (validKey) {
      const key = text.slice(0, colon);
      if (OPERATOR_KEYS.has(key)) {
        const value = text.slice(colon + 1);
        if (key === "title") {
          state.needsTitle = true;
          predicates.push({ kind: "title", value });
        } else if (key === "harness" || key === "agent") {
          state.needsHarness = true;
          predicates.push({ kind: "harness", value });
        } else if (LIVE_REJECT_KEYS.has(key)) {
          state.rejectAll = true;
          return true;
        }
        return false;
      }
    }
  }
  if (
    piece.charCodeAt(0) !== 34 &&
    text.length >= 2 &&
    text.charCodeAt(0) === 45 &&
    text.charCodeAt(1) !== 45 &&
    !isWsAt(text, 1)
  ) {
    state.needsTitle = true;
    predicates.push({ kind: "exclude", value: text.slice(1) });
    return false;
  }
  state.needsTitle = true;
  predicates.push({ kind: "title", value: text });
  return false;
}

function compileLiveQuery(query: string): CompiledLiveQuery {
  const cached = liveQueryCache.get(query);
  if (cached !== undefined) return cached;
  const loweredQuery = query.toLowerCase();
  const predicates: LivePredicate[] = [];
  const state = { rejectAll: false, needsTitle: false, needsHarness: false };
  if (!loweredQuery.includes('"')) {
    const len = loweredQuery.length;
    let i = 0;
    while (i < len) {
      while (i < len && isWsAt(loweredQuery, i)) i += 1;
      if (i >= len) break;
      const start = i;
      while (i < len && !isWsAt(loweredQuery, i)) i += 1;
      if (pushLiveToken(loweredQuery.slice(start, i), predicates, state)) break;
    }
  } else {
    LIVE_TOKEN_RE.lastIndex = 0;
    let match: RegExpExecArray | null;
    while ((match = LIVE_TOKEN_RE.exec(loweredQuery)) !== null) {
      if (pushLiveToken(match[0], predicates, state)) break;
    }
  }
  const compiled: CompiledLiveQuery = {
    rejectAll: state.rejectAll,
    needsTitle: state.needsTitle,
    needsHarness: state.needsHarness,
    predicates,
  };
  if (liveQueryCache.size >= LIVE_QUERY_CACHE_LIMIT) {
    const oldest = liveQueryCache.keys().next().value;
    if (oldest !== undefined) liveQueryCache.delete(oldest);
  }
  liveQueryCache.set(query, compiled);
  return compiled;
}

export function liveMatches(chat: { title: string; harness?: string }, query: string): boolean {
  if (!query) return true;
  const compiled = compileLiveQuery(query);
  if (compiled.rejectAll) return false;
  const preds = compiled.predicates;
  if (preds.length === 0) return true;
  const title = compiled.needsTitle ? chat.title.toLowerCase() : "";
  const harness = compiled.needsHarness ? (chat.harness ?? "").toLowerCase() : "";
  for (let i = 0; i < preds.length; i += 1) {
    const pred = preds[i]!;
    if (pred.kind === "title") {
      if (!title.includes(pred.value)) return false;
    } else if (pred.kind === "exclude") {
      if (title.includes(pred.value)) return false;
    } else if (!(harness.startsWith(pred.value) || (harness && pred.value.startsWith(harness)))) {
      return false;
    }
  }
  return true;
}
