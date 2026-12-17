// A chat's render seed: what its transcript showed at the quit, as data (the rows, their kept heights, where
// the reader rested), carried across a relaunch so the next launch mounts the real pane from it in its first
// frame instead of a picture that is unloaded and reloaded (Leo, 2026-12-09: "is there a way to carry that
// over + have it be mildly interactable even as stuff comes in? ... the chats unloading and reloading cause a
// few shifts too").
//
// The page writes it beside its drawn copy (`chat.snapshot.put` `seed`, App.tsx), the host keeps it with the
// copy (AgentPaneChatSnapshots.swift) and serves it in `__snapshot/chat.js` as SEED_GLOBAL once Rust's
// verdict on its header says it draws (cmux-layout-cache seed.rs `seed_use`). The page then draws the seed's
// rows at their kept heights at the reader's place, scrollable and selectable, with the composer taking
// keys while acpmux connects (sendWhenReady.ts holds a send). Live rows reconcile in place by id
// (seedRows.ts). With no seed, or one refused, the drawn copy (this folder's other files) stays the path.
import type { AcpmuxSnapshot } from "../model";
import type { ScrollAnchor } from "../transcript/scrollAnchors";
import type { DrawnHeight } from "../transcript/drawnHeight";
import type { KeptHeight, RowHeight } from "../conversation/keptLayouts";
import { LayeredMap } from "../conversation/layeredMap";
import { keptLayouts } from "../transcriptKeptLayouts";
import { cappedCopy, emptySnapshot } from "../snapshotCache";

/// The seed's format (seed.rs SEED_FORMAT): another one is refused by the host, never migrated.
export const SEED_FORMAT = 1;
/// The pane protocol its rows are shaped by (`AcpmuxSnapshot.protocolVersion`; paneSnapshot.ts takes only 1).
export const SEED_PROTOCOL_VERSION = 1;
/// The most UTF-16 units of the seed's snapshot JSON: within seed.rs MAX_SEED_BYTES with room for its layout.
export const SEED_MAX_CHARS = 640 * 1024;
/// The global the host's `__snapshot/chat.js` sets to the seed it serves (AgentPaneChatSnapshots.swift).
export const SEED_GLOBAL = "__cmuxRestoredSnapshot";
/// The global it sets instead when it served none: Rust's reason (seed.rs `SeedRefusal`) or why there was none.
export const SEED_MISS_GLOBAL = "__cmuxRestoredSnapshotWhy";
/// The chat the native document names (restoredTail.ts `RESTORED_CHAT`).
const RESTORED_CHAT = "__cmuxRestoredChat";

/// What the host reads to decide, before the page loads (seed.rs `SeedHeader`, snake_case on the wire).
export type SeedHeader = {
  format: number;
  session_id: string;
  protocol_version: number;
  rows: number;
  bytes: number;
  anchor_row_id: string;
  anchor_in_rows: boolean;
  saved_at_ms: number;
};

/// One seeded row's heights: its estimate and its drawn height when it was drawn, with what makes it the same row.
export type SeedLayoutRow = { id: string; version: number; textLength: number; est?: RowHeight; drawn?: DrawnHeight };

/// The seed as the page writes it and the host keeps it (opaque to the host but for `header`).
export type ChatSeed = {
  header: SeedHeader;
  /// The capped snapshot's JSON (snapshotCache.ts `cappedCopy`): the shape a page reload restores.
  snapshot: string;
  /// Where the reader rested; null at the latest row.
  anchor: ScrollAnchor | null;
  layout: SeedLayoutRow[];
};

/// The seed of `snapshot` as it shows now, or undefined when it holds no rows or fits no bound.
export function buildSeed(
  snapshot: AcpmuxSnapshot,
  anchor: ScrollAnchor | null | undefined,
  savedAt = Date.now(),
): ChatSeed | undefined {
  const sessionId = snapshot.sessionId;
  if (!sessionId || snapshot.rows.length === 0) return undefined;
  const copy = cappedCopy(snapshot, SEED_MAX_CHARS);
  if (!copy || copy.rows.length === 0) return undefined;
  const ids = new Set(copy.rows.map((row) => row.id));
  const place = anchor ?? null;
  const layout = seedLayout(sessionId, copy.rows);
  return {
    header: {
      format: SEED_FORMAT,
      session_id: sessionId,
      protocol_version: snapshot.protocolVersion,
      rows: copy.rows.length,
      bytes: copy.json.length,
      anchor_row_id: place?.rowId ?? "",
      anchor_in_rows: place ? ids.has(place.rowId) : false,
      saved_at_ms: savedAt,
    },
    snapshot: copy.json,
    anchor: place,
    layout,
  };
}

/// The heights the transcript holds for `rows` of `sessionId` (keptLayouts `peek`): one lookup per row.
function seedLayout(sessionId: string, rows: readonly AcpmuxSnapshot["rows"][number][]): SeedLayoutRow[] {
  const kept = keptLayouts.peek(sessionId);
  if (!kept) return [];
  const byId = new Map(kept.rows.map((row) => [row.id, row]));
  const out: SeedLayoutRow[] = [];
  for (const row of rows) {
    const laid = byId.get(row.id);
    const est = laid && laid.version === row.version ? kept.heights.get(laid) : undefined;
    const drawn = kept.drawn?.get(row.id);
    const ownDrawn = drawn && (drawn.sessionId === undefined || drawn.sessionId === sessionId) ? drawn : undefined;
    if (!est && !ownDrawn) continue;
    out.push({
      id: row.id,
      version: row.version,
      textLength: row.text?.length ?? 0,
      ...(est ? { est } : {}),
      ...(ownDrawn ? { drawn: ownDrawn } : {}),
    });
  }
  return out;
}

/// A seed served to this page, read: the snapshot as the page restores it, or why it does not draw.
export type ReadSeed = {
  sessionId: string;
  snapshot: AcpmuxSnapshot;
  anchor: ScrollAnchor | null;
  layout: SeedLayoutRow[];
};

export function readSeed(value: unknown, sessionId: string | undefined): ReadSeed | { why: string } {
  const seed = value as Partial<ChatSeed> | null | undefined;
  if (!seed || typeof seed !== "object") return { why: "none" };
  const header = seed.header;
  if (!header || header.format !== SEED_FORMAT) return { why: "format" };
  if (!sessionId || header.session_id !== sessionId) return { why: "other_session" };
  if (header.protocol_version !== SEED_PROTOCOL_VERSION) return { why: "protocol" };
  if (typeof seed.snapshot !== "string") return { why: "format" };
  let parsed: Partial<AcpmuxSnapshot>;
  try {
    parsed = JSON.parse(seed.snapshot);
  } catch {
    return { why: "format" };
  }
  if (parsed?.type !== "snapshot" || !Array.isArray(parsed.rows) || !Array.isArray(parsed.sessions))
    return { why: "format" };
  if (parsed.rows.length === 0) return { why: "empty" };
  if (parsed.sessionId !== sessionId) return { why: "other_session" };
  const anchor = seed.anchor && typeof seed.anchor.rowId === "string" ? seed.anchor : null;
  if (anchor && !parsed.rows.some((row) => row.id === anchor.rowId)) return { why: "anchor_missing" };
  // As a reload restores its copy (snapshotCache.ts `cachedSnapshot`): the client's facts are this page's own.
  const snapshot: AcpmuxSnapshot = {
    ...emptySnapshot(),
    ...(parsed as AcpmuxSnapshot),
    earlierPrompts: undefined,
    connection: "connecting",
    drewKeptTail: undefined,
    chatRead: undefined,
    turnsEnded: undefined,
  };
  return { sessionId, snapshot, anchor, layout: Array.isArray(seed.layout) ? seed.layout : [] };
}

const globals = () => (typeof window === "undefined" ? {} : (window as unknown as Record<string, unknown>));
/// The chats whose seed this page drew: each is taken once.
const taken = new Set<string>();

/// Whether this page already drew `sessionId`'s seed (its host tail then has nothing to add before the attach).
export function seedTaken(sessionId: string): boolean {
  return taken.has(sessionId);
}

/// The seed the host served for the chat the document names, read and taken once, its heights handed to the
/// transcript (keptLayouts `adopt`) so its first show places every row as the quit drew it. Undefined when
/// none was served (yet), it was refused, or it was taken.
export function takeBootSeed(): ReadSeed | undefined {
  const scope = globals();
  if (!(SEED_GLOBAL in scope)) return undefined;
  const session = scope[RESTORED_CHAT];
  const sessionId = typeof session === "string" && session ? session : undefined;
  if (!sessionId || taken.has(sessionId)) return undefined;
  const read = readSeed(scope[SEED_GLOBAL], sessionId);
  if ("why" in read) {
    if (scope[SEED_GLOBAL] !== null) scope[SEED_MISS_GLOBAL] = read.why;
    return undefined;
  }
  taken.add(sessionId);
  adoptSeedLayout(read);
  return read;
}

/// Hands a seed's heights to the transcript's kept layouts.
export function adoptSeedLayout(seed: ReadSeed): void {
  if (seed.layout.length === 0) return;
  const heights = new Map<string, KeptHeight>();
  const drawn = new Map<string, DrawnHeight>();
  for (const row of seed.layout) {
    if (typeof row?.id !== "string") continue;
    if (row.est) heights.set(row.id, { version: row.version, textLength: row.textLength, ...row.est });
    if (row.drawn) drawn.set(row.id, { ...row.drawn, sessionId: seed.sessionId });
  }
  keptLayouts.adopt(seed.sessionId, heights, LayeredMap.empty<DrawnHeight>().with(drawn));
}

/// Read the mounted list's place when saving. A pending write from the previous chat must never
/// capture the new chat's rows or ask its list for a position.
export function seedOf(
  sessionId: string | undefined,
  snapshot: AcpmuxSnapshot | undefined,
  readAnchor: (() => ScrollAnchor | null | undefined) | undefined,
): ChatSeed | undefined {
  if (!sessionId || snapshot?.sessionId !== sessionId) return undefined;
  return buildSeed(snapshot, readAnchor?.());
}

/// For tests: forget every taken seed.
export function resetSeedsForTests(): void {
  taken.clear();
}
