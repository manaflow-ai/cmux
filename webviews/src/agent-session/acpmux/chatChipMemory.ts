/// The model each chat last showed or was picked on, by session id, so its model chip names it again
/// while the chat has not reported one: a Cloud chat whose machine is still connecting (or paused)
/// has no listed row and no session summary yet, and its chip read a bare "Model" with an empty ring
/// in place of the model the person picked before they sent (2026-12-01). The session's own report
/// replaces it as soon as it arrives. Per viewer; a missing or blocked store only leaves the chip on
/// its placeholder, as before.
export type ChatChips = { harness: string; model: string; effort?: string };

type Stored = ChatChips & { at: number };

const STORAGE_KEY = "cmux.acpmux.chatChips";
/// Chats kept; the oldest go first.
const KEEP = 400;

/// The stored text this page last parsed and what it parsed to: another pane's write changes the text.
let cache: { raw: string; all: Record<string, Stored> } | undefined;

function readAll(): Record<string, Stored> {
  let raw = "{}";
  try {
    raw = globalThis.localStorage?.getItem(STORAGE_KEY) ?? "{}";
  } catch {
    // Storage blocked: this page's own copy, if any.
    return cache?.all ?? {};
  }
  if (cache?.raw === raw) return cache.all;
  let all: Record<string, Stored> = {};
  try {
    const parsed: unknown = JSON.parse(raw);
    if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) all = parsed as Record<string, Stored>;
  } catch {
    // A damaged store reads as empty and is rewritten by the next remember.
  }
  cache = { raw, all };
  return all;
}

export function loadChatChips(sessionId: string | undefined): ChatChips | undefined {
  if (!sessionId) return undefined;
  const kept = readAll()[sessionId];
  if (!kept || typeof kept.harness !== "string" || typeof kept.model !== "string") return undefined;
  return {
    harness: kept.harness,
    model: kept.model,
    ...(typeof kept.effort === "string" ? { effort: kept.effort } : {}),
  };
}

export function rememberChatChips(sessionId: string | undefined, chips: ChatChips): void {
  if (!sessionId || !chips.harness || !chips.model) return;
  const all = readAll();
  const was = all[sessionId];
  // An unchanged report writes nothing; a new effort for the same model keeps the model.
  if (was && was.harness === chips.harness && was.model === chips.model && was.effort === chips.effort) return;
  const next: Record<string, Stored> = { ...all, [sessionId]: { ...chips, at: Date.now() } };
  const ids = Object.keys(next);
  if (ids.length > KEEP) {
    ids
      .sort((a, b) => (next[a]!.at ?? 0) - (next[b]!.at ?? 0))
      .slice(0, ids.length - KEEP)
      .forEach((id) => delete next[id]);
  }
  const raw = JSON.stringify(next);
  cache = { raw, all: next };
  try {
    globalThis.localStorage?.setItem(STORAGE_KEY, raw);
  } catch {
    // Storage unavailable: this page still keeps it until it reloads.
  }
}

/** Tests only: drop the page's copy so the next read goes to storage. */
export function forgetChatChipsCacheForTests(): void {
  cache = undefined;
}
