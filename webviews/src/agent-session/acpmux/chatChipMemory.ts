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

/// Each store's stored text this page last parsed and what it parsed to: another pane's write changes the text.
const caches = new Map<string, { raw: string; all: Record<string, { at: number }> }>();

function readAll<T extends { at: number }>(key: string): Record<string, T> {
  const cache = caches.get(key) as { raw: string; all: Record<string, T> } | undefined;
  let raw = "{}";
  try {
    raw = globalThis.localStorage?.getItem(key) ?? "{}";
  } catch {
    // Storage blocked: this page's own copy, if any.
    return cache?.all ?? {};
  }
  if (cache?.raw === raw) return cache.all;
  let all: Record<string, T> = {};
  try {
    const parsed: unknown = JSON.parse(raw);
    if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) all = parsed as Record<string, T>;
  } catch {
    // A damaged store reads as empty and is rewritten by the next remember.
  }
  caches.set(key, { raw, all });
  return all;
}

/// Writes `next`, dropping the oldest past KEEP.
function writeAll<T extends { at: number }>(key: string, next: Record<string, T>): void {
  let count = 0;
  for (const id in next) {
    if (Object.prototype.hasOwnProperty.call(next, id)) count += 1;
  }
  if (count > KEEP) {
    const ids = Object.keys(next);
    ids.sort((a, b) => (next[a]!.at ?? 0) - (next[b]!.at ?? 0));
    const excess = ids.length - KEEP;
    for (let i = 0; i < excess; i += 1) delete next[ids[i]!];
  }
  const raw = JSON.stringify(next);
  caches.set(key, { raw, all: next });
  try {
    const storage = globalThis.localStorage;
    if (storage && storage.getItem(key) !== raw) storage.setItem(key, raw);
  } catch {
    // Storage unavailable: this page still keeps it until it reloads.
  }
}

export function loadChatChips(sessionId: string | undefined): ChatChips | undefined {
  if (!sessionId) return undefined;
  const kept = readAll<Stored>(STORAGE_KEY)[sessionId];
  if (!kept || typeof kept.harness !== "string" || typeof kept.model !== "string") return undefined;
  return typeof kept.effort === "string"
    ? { harness: kept.harness, model: kept.model, effort: kept.effort }
    : { harness: kept.harness, model: kept.model };
}

export function rememberChatChips(sessionId: string | undefined, chips: ChatChips): void {
  if (!sessionId || !chips.harness || !chips.model) return;
  const all = readAll<Stored>(STORAGE_KEY);
  const was = all[sessionId];
  // An unchanged report writes nothing; a new effort for the same model keeps the model.
  if (was && was.harness === chips.harness && was.model === chips.model && was.effort === chips.effort) return;
  writeAll(STORAGE_KEY, { ...all, [sessionId]: { ...chips, at: Date.now() } });
}

/// The permission mode each chat last reported or started in, by session id, so its Mode chip names it while
/// the chat has not reported its modes: a Cloud chat whose agent is still starting on its machine read a bare
/// "Mode" until Claude started, though the send carried the mode picked for it (2026-12-01). Kept apart from the
/// model, which a chat may not have reported when its mode is known.
export type ChatMode = { harness: string; mode: string };

type StoredMode = ChatMode & { at: number };

const MODE_STORAGE_KEY = "cmux.acpmux.chatModes";

export function loadChatMode(sessionId: string | undefined): ChatMode | undefined {
  if (!sessionId) return undefined;
  const kept = readAll<StoredMode>(MODE_STORAGE_KEY)[sessionId];
  if (!kept || typeof kept.harness !== "string" || typeof kept.mode !== "string" || !kept.mode) return undefined;
  return { harness: kept.harness, mode: kept.mode };
}

export function rememberChatMode(sessionId: string | undefined, chat: ChatMode): void {
  if (!sessionId || !chat.harness || !chat.mode) return;
  const all = readAll<StoredMode>(MODE_STORAGE_KEY);
  const was = all[sessionId];
  if (was && was.harness === chat.harness && was.mode === chat.mode) return;
  writeAll(MODE_STORAGE_KEY, { ...all, [sessionId]: { ...chat, at: Date.now() } });
}

/** Tests only: drop the page's copies so the next read goes to storage. */
export function forgetChatChipsCacheForTests(): void {
  caches.clear();
}
