// The All chats search's operators as the field holds them (ask-b75ea23533, Leo 2026-11-18:
// "recency is usually what's desired"). acpmux reads them (cmux-tui chats/terms.rs: `since:7d`,
// `before:`, `harness:`, `in:`, `title:`, `-word`, `"a phrase"`); the When menu writes its
// `since:` into the field, so what the menu chose is what the search says.

export type ChatRecency = "any" | "day" | "week" | "month";
export const RECENCIES = ["any", "day", "week", "month"] as const satisfies readonly ChatRecency[];

const SINCE: Record<Exclude<ChatRecency, "any">, string> = { day: "since:1d", week: "since:7d", month: "since:30d" };
const SINCE_LOOKUP: Record<string, Exclude<ChatRecency, "any">> = {
  "since:1d": "day",
  "since:7d": "week",
  "since:30d": "month",
};

/// A `since:` or `after:` piece of the query (the menu's own or one typed).
const SINCE_TOKEN = /^(?:since|after):\S+$/i;
/// A piece acpmux reads as an operator, not a word: `key:value` for its keys, or `-word`.
const OPERATOR = /^(?:(?:since|after|before|until|harness|agent|in|folder|path|title):\S+|-[^-\s]\S*)$/i;
const WS_SPLIT = /\s+/;
const LIVE_TOKEN_RE = /\S*"[^"]*"?\S*|\S+/g;
const KEY_VAL_RE = /^([a-z]+):(.+)$/;
const NEG_RE = /^-[^-\s]/;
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

/// The menu choice the query's `since:` names; "any" with none, and with a `since:` the menu does
/// not offer (the menu then shows no choice of its own: see `customRecency`).
export function recencyOf(query: string): ChatRecency {
  if (!query.includes(":")) return "any";
  // The last one counts, as acpmux reads it.
  const pieces = query.split(WS_SPLIT);
  for (let i = pieces.length - 1; i >= 0; i -= 1) {
    const piece = pieces[i]!;
    if (piece.includes(":") && SINCE_TOKEN.test(piece)) {
      return SINCE_LOOKUP[piece.toLowerCase()] ?? "any";
    }
  }
  return "any";
}

/// Whether the query has a `since:` the menu does not offer (typed by hand).
export function customRecency(query: string): boolean {
  if (!query.includes(":")) return false;
  const pieces = query.split(WS_SPLIT);
  for (let i = pieces.length - 1; i >= 0; i -= 1) {
    const piece = pieces[i]!;
    if (piece.includes(":") && SINCE_TOKEN.test(piece)) {
      return SINCE_LOOKUP[piece.toLowerCase()] === undefined;
    }
  }
  return false;
}

/// `query` with its `since:` set to `recency`'s (or taken out for "any"), at the end.
export function withRecency(query: string, recency: ChatRecency): string {
  const hasColon = query.includes(":");
  const pieces = query.split(WS_SPLIT);
  let rest = "";
  for (let i = 0; i < pieces.length; i += 1) {
    const piece = pieces[i]!;
    if (!piece || (hasColon && piece.includes(":") && SINCE_TOKEN.test(piece))) continue;
    rest = rest ? `${rest} ${piece}` : piece;
  }
  if (recency === "any") return rest;
  return rest ? `${rest} ${SINCE[recency]}` : SINCE[recency];
}

/// The query's plain words, operators taken out.
export function plainWords(query: string): string {
  const pieces = query.split(WS_SPLIT);
  let out = "";
  for (let i = 0; i < pieces.length; i += 1) {
    const piece = pieces[i]!;
    if (!piece || OPERATOR.test(piece)) continue;
    out = out ? `${out} ${piece}` : piece;
  }
  if (!out) return "";
  return (out.includes('"') ? out.replaceAll('"', "") : out).toLowerCase();
}

/// Whether the query is When's `since:` alone: the list it reads follows the index's changes as
/// the unsearched list does.
export function recencyOnly(query: string): boolean {
  if (!query.includes(":")) return false;
  const pieces = query.split(WS_SPLIT);
  let sawAny = false;
  for (let i = 0; i < pieces.length; i += 1) {
    const piece = pieces[i]!;
    if (!piece) continue;
    sawAny = true;
    if (!SINCE_TOKEN.test(piece)) return false;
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

let cachedLiveQuery: string | undefined;
let cachedLiveCompiled: CompiledLiveQuery | undefined;

function compileLiveQuery(query: string): CompiledLiveQuery {
  if (cachedLiveQuery === query && cachedLiveCompiled) return cachedLiveCompiled;
  const loweredQuery = query.toLowerCase();
  const predicates: LivePredicate[] = [];
  let rejectAll = false;
  let needsTitle = false;
  let needsHarness = false;
  LIVE_TOKEN_RE.lastIndex = 0;
  let match: RegExpExecArray | null;
  while ((match = LIVE_TOKEN_RE.exec(loweredQuery)) !== null) {
    const piece = match[0];
    const text = piece.includes('"') ? piece.replaceAll('"', "") : piece;
    if (text.includes(":")) {
      const operator = KEY_VAL_RE.exec(text);
      if (operator && OPERATOR_KEYS.has(operator[1]!)) {
        const key = operator[1]!;
        const value = operator[2]!;
        if (key === "title") {
          needsTitle = true;
          predicates.push({ kind: "title", value });
        } else if (key === "harness" || key === "agent") {
          needsHarness = true;
          predicates.push({ kind: "harness", value });
        } else if (LIVE_REJECT_KEYS.has(key)) {
          rejectAll = true;
          break;
        }
        continue;
      }
    }
    if (piece.charCodeAt(0) !== 34 && text.charCodeAt(0) === 45 && NEG_RE.test(text)) {
      needsTitle = true;
      predicates.push({ kind: "exclude", value: text.slice(1) });
      continue;
    }
    needsTitle = true;
    predicates.push({ kind: "title", value: text });
  }
  const compiled: CompiledLiveQuery = { rejectAll, needsTitle, needsHarness, predicates };
  cachedLiveQuery = query;
  cachedLiveCompiled = compiled;
  return compiled;
}

export function liveMatches(chat: { title: string; harness?: string }, query: string): boolean {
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
