// First-principles prediction for the HTML New Tab input: short single-token prefixes backed by
// personal browsing history (e.g. "gm" -> Gmail) lead above Ask, while multi-word / prose / long
// inputs stay prompts and shed distracting suggestions. Pure and synchronous: no I/O per keystroke.
import { withoutInlineTokens } from "../attachments";
import { foldedTexts, type OmnibarContext, type OmnibarHistoryEntry } from "../omnibar";
import { isMultiline } from "./commandIntent";

/// Input regime for non-URL prompts.
/// - `long`: clearly a prompt (multiline, >= 48 chars, or >= 8 words): Ask alone.
/// - `prose`: conversational sentence (>= 32 chars, >= 5 words, or 3+ words with prose structure):
///   Ask + web search only, without noisy tabs or history.
/// - `normal`: short or ambiguous input: full mixed suggestions.
export type PromptRegime = "long" | "prose" | "normal";

/// Redirect and brand aliases activated only when the target host exists in the user's history or
/// bookmarks. Never cold-suggested.
const HISTORY_ALIASES: Readonly<Record<string, readonly string[]>> = {
  "mail.google.com": ["gmail"],
  "calendar.google.com": ["gcal", "calendar"],
  "drive.google.com": ["gdrive", "drive"],
  "docs.google.com": ["gdocs", "docs"],
  "sheets.google.com": ["gsheets", "sheets"],
  "slides.google.com": ["gslides", "slides"],
  "meet.google.com": ["gmeet", "meet"],
  "news.ycombinator.com": ["hn", "hackernews"],
  "twitter.com": ["x"],
  "x.com": ["twitter"],
  "github.com": ["gh"],
  "youtube.com": ["yt"],
};

/// Generic subdomain prefixes whose following host label names the actual service
/// (e.g. `app.ramp.com` -> `ramp`, `dash.cloudflare.com` -> `cloudflare`).
const APP_SUBDOMAINS = new Set([
  "app",
  "dash",
  "dashboard",
  "console",
  "portal",
  "admin",
  "web",
  "my",
  "m",
  "mobile",
  "beta",
  "next",
  "api",
  "developers",
  "developer",
  "docs",
  "status",
  "billing",
  "manage",
  "studio",
  "workspace",
  "cloud",
]);

/// Platform parent domains whose second label (`google` in `calendar.google.com`) should not match
/// as the app name via APP_SUBDOMAINS.
const PLATFORM_PARENTS = new Set(["google", "apple", "microsoft", "amazon"]);

/// Auth, SSO, and OAuth hosts that accumulate high visit counts but are never navigation targets.
const NOISE_HOSTS = new Set([
  "accounts.google.com",
  "auth.openai.com",
  "login.microsoftonline.com",
  "oauth.reddit.com",
  "oidc.iam.cfapi.net",
  "sso.amazonaws.com",
  "id.apple.com",
  "login.live.com",
  "auth0.com",
]);

/// Common 2-letter English / conversational words that should not hijack Enter on a prefix match.
const COMMON_TWO_CHAR = new Set([
  "am",
  "an",
  "as",
  "at",
  "be",
  "by",
  "do",
  "go",
  "he",
  "hi",
  "if",
  "in",
  "is",
  "it",
  "me",
  "my",
  "no",
  "of",
  "ok",
  "on",
  "or",
  "so",
  "to",
  "up",
  "us",
  "we",
  "yo",
]);

/// Common short English and coding prompt words where a prefix match needs a strong typed habit
/// rather than incidental visits.
const COMMON_SHORT_WORDS = new Set([
  ...COMMON_TWO_CHAR,
  "add", "all", "and", "any", "are", "ask", "bad", "bug", "but", "can", "cut", "day",
  "did", "end", "eta", "far", "few", "fix", "for", "get", "got", "had", "has", "her",
  "hey", "him", "his", "how", "its", "job", "let", "log", "map", "may", "new", "not",
  "now", "off", "old", "one", "our", "out", "own", "put", "ran", "run", "say", "see",
  "set", "she", "tab", "tag", "the", "too", "top", "try", "two", "use", "was", "way",
  "who", "why", "win", "yes", "yet", "you",
  "auto", "back", "best", "both", "bump", "call", "chat", "code", "copy", "data",
  "diff", "done", "down", "drop", "dump", "each", "edit", "else", "even", "ever",
  "exit", "fail", "fast", "file", "find", "fine", "form", "from", "full", "give",
  "good", "grep", "half", "have", "head", "help", "here", "high", "home", "hook",
  "into", "just", "keep", "kill", "kind", "know", "last", "left", "less", "like",
  "line", "link", "list", "live", "load", "lock", "logs", "long", "look", "loop",
  "made", "main", "make", "many", "mark", "menu", "mode", "more", "most", "move",
  "much", "must", "name", "need", "next", "nice", "node", "none", "note", "only",
  "open", "over", "pack", "page", "pane", "part", "pass", "path", "pick", "ping",
  "plan", "play", "port", "post", "prev", "pull", "push", "quit", "race", "read",
  "real", "redo", "refs", "repo", "rest", "root", "rule", "same", "save", "scan",
  "seed", "self", "send", "ship", "show", "shut", "side", "sign", "size", "skip",
  "slow", "some", "soon", "sort", "spec", "spin", "spot", "stat", "stay", "step",
  "stop", "stub", "sure", "swap", "sync", "tail", "take", "talk", "task", "team",
  "tell", "temp", "term", "test", "text", "than", "that", "them", "then", "they",
  "this", "time", "todo", "tool", "tree", "trim", "true", "turn", "type", "undo",
  "unit", "used", "user", "uses", "very", "view", "wait", "want", "warm", "warn",
  "well", "went", "were", "what", "when", "wide", "will", "wipe", "with", "word",
  "work", "wrap", "yeah", "your", "zero",
  "hello", "merge", "continue", "check", "clean", "clear", "close", "commit",
  "debug", "deploy", "error", "explain", "fetch", "focus", "force", "format",
  "great", "index", "input", "install", "issue", "label", "later", "launch",
  "leave", "level", "limit", "local", "login", "match", "maybe", "model",
  "mount", "never", "night", "order", "other", "patch", "pause", "phase",
  "place", "point", "print", "probe", "proxy", "query", "queue", "quick",
  "quiet", "quote", "raise", "range", "ratio", "reach", "ready", "rebase",
  "rebuild", "recent", "record", "reduce", "refactor", "refresh", "remove",
  "rename", "render", "repair", "repeat", "replay", "report", "reset",
  "resize", "resume", "retry", "return", "reveal", "revert", "review",
  "rewrite", "route", "scale", "scope", "score", "script", "scroll", "search",
  "select", "server", "setup", "share", "shell", "shift", "short", "should",
  "shown", "since", "sitrep", "sleep", "slice", "small", "smart", "smoke",
  "solid", "solve", "sound", "space", "spawn", "speed", "split", "stage",
  "stale", "start", "state", "stats", "status", "still", "store", "story",
  "strip", "stuck", "style", "submit", "suite", "summary", "super", "sweep",
  "swift", "switch", "table", "target", "thanks", "thank", "their", "there",
  "these", "thing", "think", "those", "three", "throw", "tight", "title",
  "today", "token", "total", "touch", "trace", "track", "trade", "train",
  "treat", "trend", "trial", "trick", "trigger", "trust", "truth", "twice",
  "under", "union", "until", "update", "upload", "upper", "usage", "using",
  "usual", "valid", "value", "verify", "version", "video", "visit", "voice",
  "watch", "water", "where", "which", "while", "white", "whole", "whose",
  "width", "window", "world", "worry", "worse", "worst", "worth", "would",
  "write", "wrong", "wrote", "yield", "young", "react", "claude", "codex",
]);

/// First words that strongly indicate natural-language prose when followed by 2+ more words.
const PROSE_STARTERS = new Set([
  "can", "could", "would", "should", "will", "please", "pls", "how", "why",
  "what", "where", "when", "who", "which", "is", "are", "was", "were", "do",
  "does", "did", "fix", "add", "make", "write", "create", "build", "update",
  "change", "remove", "delete", "check", "find", "show", "list", "explain",
  "help", "tell", "give", "let", "lets", "let's", "look", "run", "test",
  "debug", "investigate", "implement", "refactor", "clean", "review", "merge",
  "push", "commit", "open", "close", "start", "stop", "restart", "keep",
  "continue", "try", "use", "don't", "dont", "i", "we", "you", "it", "this",
  "that", "there", "here", "the", "a", "an", "my", "our", "in", "on", "for",
  "from", "with", "after", "before", "if", "also", "now", "just", "maybe",
  "wait", "actually", "hey", "hi", "ok", "okay", "yes", "no", "yeah", "sure",
  "thanks", "great", "good", "nice",
]);

const MAX_SHORT_NAV_LENGTH = 16;
const PROSE_CHAR_THRESHOLD = 32;
const PROSE_WORD_THRESHOLD = 5;
const LONG_CHAR_THRESHOLD = 48;
const LONG_WORD_THRESHOLD = 8;

/// Classifies non-URL text into `long`, `prose`, or `normal` based on length and sentence cues.
/// Strips inline attachment tokens first so embedded UUID placeholders do not inflate length.
export function promptRegime(rawText: string, isUrl: boolean): PromptRegime {
  const trimmed = withoutInlineTokens(rawText).trim();
  if (!trimmed || isUrl) return "normal";
  if (isMultiline(trimmed)) return "long";
  const words = trimmed.split(/\s+/);
  if (trimmed.length >= LONG_CHAR_THRESHOLD || words.length >= LONG_WORD_THRESHOLD) return "long";
  if (trimmed.length >= PROSE_CHAR_THRESHOLD || words.length >= PROSE_WORD_THRESHOLD) return "prose";
  if (words.length >= 3) {
    const first = words[0]!.toLowerCase().replace(/[,:]+$/, "");
    if (trimmed.endsWith("?") || PROSE_STARTERS.has(first)) return "prose";
  }
  if (words.length >= 2 && /[,.;?!]\s/.test(trimmed)) return "prose";
  return "normal";
}

type IndexedHistory = {
  entry: OmnibarHistoryEntry;
  host: string;
  dedupeKey: string;
  isRoot: boolean;
  appLabel: string;
  aliases: readonly string[];
  titleBrands: readonly string[];
  visits: number;
  typed: number;
  frecency: number;
  bookmarked: boolean;
  hasHabit: boolean;
};

function isLoopbackOrIP(host: string): boolean {
  if (
    host === "localhost" ||
    host.endsWith(".localhost") ||
    host === "0.0.0.0" ||
    host.startsWith("[") ||
    host.includes(":")
  ) {
    return true;
  }
  const parts = host.split(".");
  return parts.length === 4 && parts.every((part) => /^\d+$/.test(part));
}

function parseWebURL(raw: string): { host: string; dedupeKey: string; isRoot: boolean } | undefined {
  if (!/^https?:/i.test(raw)) return undefined;
  try {
    const parsed = new URL(raw);
    const rawHost = parsed.hostname.toLowerCase();
    // Strip `www.` only when there are 3+ labels (preserve `www.com`).
    const host = rawHost.startsWith("www.") && rawHost.split(".").length > 2 ? rawHost.slice(4) : rawHost;
    if (!host || isLoopbackOrIP(host) || NOISE_HOSTS.has(host)) return undefined;
    const isRoot = (parsed.pathname === "" || parsed.pathname === "/") && !parsed.search;
    const hostWithPort = parsed.port ? `${host}:${parsed.port}` : host;
    const dedupeKey = `${hostWithPort}${parsed.pathname.replace(/\/+$/, "")}${parsed.search}`;
    return { host, dedupeKey, isRoot };
  } catch {
    return undefined;
  }
}

/// Extracts true single-word brand tokens from the first or last separator-delimited segment of a
/// title (e.g. `"Gmail"` in `"Inbox - user@example.com - Gmail"`, `"Linear"` in `"All issues - Linear"`).
/// Multi-word phrases (`"All issues"`, `"Home / X"`) and addresses (`"user@example.com"`) are ignored.
function extractTitleBrands(title: string | undefined): string[] {
  if (!title) return [];
  const segments = title.split(/\s+[-|·—–]\s+/);
  const edges = segments.length <= 2 ? segments : [segments[0]!, segments[segments.length - 1]!];
  const brands: string[] = [];
  for (const raw of edges) {
    const token = raw.trim().toLowerCase();
    if (/^[a-z0-9]{2,20}$/.test(token) && !COMMON_SHORT_WORDS.has(token)) {
      brands.push(token);
    }
  }
  return brands;
}

function indexEntries(list: readonly OmnibarHistoryEntry[]): IndexedHistory[] {
  return foldedTexts(list, "historyPredictEntries", (entries) => {
    const out: IndexedHistory[] = [];
    for (const entry of entries) {
      const parsed = parseWebURL(entry.url);
      if (!parsed) continue;
      const parts = parsed.host.split(".");
      const firstLabel = parts[0] ?? "";
      const secondLabel = parts[1] ?? "";
      const appLabel =
        parts.length >= 3 && APP_SUBDOMAINS.has(firstLabel) && !PLATFORM_PARENTS.has(secondLabel) ? secondLabel : "";
      const visits = entry.visits ?? 0;
      const typed = entry.typed ?? 0;
      const bookmarked = entry.bookmarked === true;
      const hasHabit =
        entry.visits !== undefined ||
        entry.typed !== undefined ||
        entry.frecency !== undefined ||
        bookmarked;
      // Unvisited bookmarks get a modest baseline score so they never crowd out frequently visited history.
      const frecency =
        entry.frecency ??
        (visits > 0 || typed > 0
          ? Math.round(
              Math.log2(Math.max(visits, 1) + 1) * 40 +
                Math.log2(Math.max(typed, 0) + 1) * 140 +
                (bookmarked ? 60 : 0),
            )
          : bookmarked
            ? 120
            : 0);
      out.push({
        entry,
        host: parsed.host,
        dedupeKey: parsed.dedupeKey,
        isRoot: parsed.isRoot,
        appLabel,
        aliases: HISTORY_ALIASES[parsed.host] ?? [],
        titleBrands: extractTitleBrands(entry.title),
        visits,
        typed,
        frecency,
        bookmarked,
        hasHabit,
      });
    }
    return out;
  });
}

function indexedHistory(omnibar: OmnibarContext): readonly IndexedHistory[] {
  const history = indexEntries(omnibar.history);
  const bookmarks = omnibar.bookmarks?.length ? indexEntries(omnibar.bookmarks) : undefined;
  return bookmarks ? [...history, ...bookmarks] : history;
}

function matchTierFor(q: string, item: IndexedHistory, allowTitleBrand: boolean): number {
  if (item.host.startsWith(`${q}.`)) return 3.0;
  if (item.host.startsWith(q)) return 2.2;
  if (item.aliases.some((alias) => alias === q)) return 2.8;
  if (item.aliases.some((alias) => alias.startsWith(q))) return 2.1;
  if (q.length >= 3 && item.appLabel && item.appLabel.startsWith(q)) {
    return item.appLabel === q ? 2.3 : 1.9;
  }
  if (allowTitleBrand && q.length >= 2 && item.titleBrands.some((brand) => brand.startsWith(q))) {
    return 1.6;
  }
  return 0;
}

/// Predicts a personal history / bookmark destination that should lead above Ask for a short
/// single-token query (e.g. "gm" -> Gmail). Returns undefined on trailing space, multi-word text,
/// non-host punctuation, or when the user's history does not strongly back any destination.
export function predictHistoryLead(rawText: string, omnibar: OmnibarContext): OmnibarHistoryEntry | undefined {
  if (!rawText || /\s$/.test(rawText)) return undefined;
  const trimmed = rawText.trim();
  if (!trimmed || /\s/.test(trimmed)) return undefined;
  if (trimmed.startsWith("!") || trimmed.startsWith("/") || trimmed.startsWith("@")) return undefined;
  if (trimmed.length > MAX_SHORT_NAV_LENGTH) return undefined;
  if (!/^[a-zA-Z0-9][a-zA-Z0-9.-]*$/.test(trimmed) || /^\d+$/.test(trimmed)) return undefined;

  const q = trimmed.toLowerCase();
  const isCommonTwo = COMMON_TWO_CHAR.has(q);
  const isCommon = COMMON_SHORT_WORDS.has(q);

  let best: OmnibarHistoryEntry | undefined;
  let bestScore = -1;

  for (const item of indexedHistory(omnibar)) {
    if (!item.hasHabit) continue;
    const tier = matchTierFor(q, item, !isCommon);
    if (tier === 0) continue;

    const { visits, typed, bookmarked } = item;
    // Unvisited bookmarks only auto-lead on 3+ char non-common prefixes (or exact host labels),
    // preventing imported bookmark dumps from hijacking arbitrary 2-char prefixes.
    const unvisitedBookmark = bookmarked && visits === 0 && typed === 0;
    if (q.length === 1) {
      // 1-char lead only for exact 1-char host labels (e.g. "x" -> x.com) backed by strong habit.
      if (!(tier >= 3.0 && (typed >= 3 || visits >= 20))) continue;
    } else if (q.length === 2) {
      if (isCommonTwo) {
        if (!(tier >= 3.0 && typed >= 5)) continue;
      } else if (unvisitedBookmark) {
        if (!(tier >= 3.0)) continue;
      } else {
        if (!(typed >= 1 || visits >= 5)) continue;
      }
    } else if (q.length === 3) {
      if (isCommon) {
        if (!(typed >= 8 || (tier >= 3.0 && typed >= 2))) continue;
      } else if (unvisitedBookmark) {
        if (!(tier >= 2.2)) continue;
      } else {
        if (!(typed >= 1 || visits >= 4)) continue;
      }
    } else {
      if (isCommon) {
        if (!(tier >= 3.0 && typed >= 10)) continue;
      } else {
        if (!(typed >= 1 || visits >= 3 || bookmarked || tier >= 3.0)) continue;
      }
    }

    // Prefer site roots over deep subpages at comparable frecency.
    const rootBonus = item.isRoot ? 35 : 0;
    const score = tier * 300 + item.frecency + rootBonus;
    if (score > bestScore) {
      bestScore = score;
      best = item.entry;
    }
  }

  return best;
}

/// Personal history and bookmark matches for short single-token queries, including aliases and
/// brand/subdomain matches, deduplicated by canonical URL and ordered by match quality + frecency.
export function personalHistoryMatches(
  rawText: string,
  omnibar: OmnibarContext,
  limit = 6,
): OmnibarHistoryEntry[] {
  const trimmed = rawText.trim();
  if (!trimmed || /\s/.test(trimmed) || trimmed.length > MAX_SHORT_NAV_LENGTH) return [];
  if (!/^[a-zA-Z0-9][a-zA-Z0-9.-]*$/.test(trimmed)) return [];

  const q = trimmed.toLowerCase();
  const bestByKey = new Map<string, { entry: OmnibarHistoryEntry; score: number }>();
  for (const item of indexedHistory(omnibar)) {
    if (!item.hasHabit) continue;
    const tier = matchTierFor(q, item, true);
    if (tier === 0) continue;
    const rootBonus = item.isRoot ? 35 : 0;
    const score = tier * 300 + item.frecency + rootBonus;
    const prev = bestByKey.get(item.dedupeKey);
    if (!prev || score > prev.score) {
      bestByKey.set(item.dedupeKey, { entry: item.entry, score });
    }
  }
  return [...bestByKey.values()]
    .sort((a, b) => b.score - a.score)
    .slice(0, limit)
    .map((item) => item.entry);
}
