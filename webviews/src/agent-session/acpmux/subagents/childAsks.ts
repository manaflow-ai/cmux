// The asks of the sub-sessions below the shown chat, drawn in that chat (cmuxterm-hq#7794 #7: a
// subagent's ask showed only in its own chat and the Chief, so the run stalled where nobody looked).
// They come from the asks every chat holds open (needsYou/asks.ts); a sub-session is one acpmux
// lists with `startedBy`, at any depth. Only those: acpmux answers a person's answer sent to the
// shown chat for an ask pending in an open sub-session below it (acpmux server/requests.rs
// `route_ask_below`), so the card answers through the shown chat as its own asks do, keys included.
// A chat its agent made another way (`spawnedBy`) is not answered so and stays in Needs you.
import type { AcpmuxSessionEntry } from "../sessionList";
import type { WatchedAsk } from "../needsYou/model";

/// One ask below the shown chat, and the sub-session that asked: its name and whether it is a
/// direct child (`Sub-session · tests`) or further down (`Related · lint`).
export type ChildAsk = {
  readonly ask: WatchedAsk;
  readonly name: string;
  readonly direct: boolean;
  /// The sub-session's harness, for its card's wording.
  readonly harness?: string;
};

type Listed = Pick<
  AcpmuxSessionEntry,
  "sessionId" | "startedBy" | "shortName" | "displayTitle" | "name" | "peer" | "harness"
>;

type CachedSessionMap = {
  readonly map: Map<string, Listed>;
  readonly length: number;
  readonly first: Listed | undefined;
  readonly last: Listed | undefined;
};

const sessionsByIdCache = new WeakMap<readonly Listed[], CachedSessionMap>();

function sessionsById(sessions: readonly Listed[]): Map<string, Listed> {
  const len = sessions.length;
  const first = len > 0 ? sessions[0] : undefined;
  const last = len > 0 ? sessions[len - 1] : undefined;
  const cached = sessionsByIdCache.get(sessions);
  if (cached && cached.length === len && cached.first === first && cached.last === last) return cached.map;
  const map = new Map<string, Listed>();
  for (let i = 0; i < len; i += 1) {
    const session = sessions[i]!;
    map.set(session.sessionId, session);
  }
  sessionsByIdCache.set(sessions, { map, length: len, first, last });
  return map;
}

/// The asks of the open sub-sessions below `sessionId`, oldest first: the first is the one its card
/// shows, the rest wait behind it. Never the chat's own asks (its own card has them) and never a
/// chat on another computer (its asks are answered there).
export function childAsks(
  asks: readonly WatchedAsk[],
  sessions: readonly Listed[],
  sessionId: string | undefined,
): ChildAsk[] {
  const asksLen = asks.length;
  if (!sessionId || asksLen === 0 || sessions.length === 0) return [];
  let hasOther = false;
  for (let i = 0; i < asksLen; i += 1) {
    if (asks[i]!.sessionId !== sessionId) {
      hasOther = true;
      break;
    }
  }
  if (!hasOther) return [];
  const byId = sessionsById(sessions);
  const out: ChildAsk[] = [];
  let depthCache: Map<string, number | undefined> | undefined;
  for (let i = 0; i < asksLen; i += 1) {
    const ask = asks[i]!;
    const askSessionId = ask.sessionId;
    if (askSessionId === sessionId) continue;
    const session = byId.get(askSessionId);
    if (!session || session.peer) continue;
    let depth: number | undefined;
    if (depthCache !== undefined && depthCache.has(askSessionId)) {
      depth = depthCache.get(askSessionId);
    } else {
      depth = depthBelow(byId, askSessionId, sessionId);
      if (asksLen > 1) {
        if (depthCache === undefined) depthCache = new Map();
        depthCache.set(askSessionId, depth);
      }
    }
    if (depth === undefined) continue;
    const name = session.shortName ?? session.displayTitle ?? session.name ?? askSessionId;
    const entry: ChildAsk = session.harness
      ? { ask, name, direct: depth === 1, harness: session.harness }
      : { ask, name, direct: depth === 1 };
    out.push(entry);
  }
  if (out.length > 1) out.sort((a, b) => a.ask.at - b.ask.at);
  return out;
}

/// How many `startedBy` steps lead from `id` up to `ancestor`; undefined when none do (another
/// family, a loop of links, or a starter not listed).
function depthBelow(byId: ReadonlyMap<string, Listed>, id: string, ancestor: string): number | undefined {
  const first = byId.get(id)?.startedBy;
  if (first === undefined) return undefined;
  if (first === ancestor) return 1;
  const second = byId.get(first)?.startedBy;
  if (second === undefined || second === first) return undefined;
  if (second === ancestor) return 2;
  const seen = new Set<string>();
  seen.add(first);
  let at: string | undefined = second;
  let depth = 2;
  while (at !== undefined && !seen.has(at)) {
    if (at === ancestor) return depth;
    seen.add(at);
    at = byId.get(at)?.startedBy;
    depth++;
  }
  return undefined;
}
