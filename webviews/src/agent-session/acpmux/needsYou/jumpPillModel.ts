import { sessionIndex } from "../sessionIndex";
import type { AcpmuxSessionEntry } from "../sessionList";
import type { NeedsYouItem } from "./model";

export function needsYouPillOn(
  root: { dataset: DOMStringMap } | undefined = globalThis.document?.documentElement,
): boolean {
  return root?.dataset.needsYouPill !== "off";
}

/// The asks the pill speaks for in chat `sessionId`: its own, and those of the chats it started
/// (acpmux `startedBy` for a sub-session, `spawnedBy` for a chat its agent made), at any depth, the
/// agents its tray lists. Never another chat's: the person did not ask for it here and may not be
/// able to answer it from here (another computer's chat), so it stays in the header's list.
export function pillAsks(
  items: readonly NeedsYouItem[],
  sessions: readonly AcpmuxSessionEntry[],
  sessionId: string | undefined,
): NeedsYouItem[] {
  if (!sessionId || items.length === 0) return [];
  // The list's shared id map (sessionIndex.ts): the walk reads the starters of the asking chats only.
  let byId: ReturnType<typeof sessionIndex> | undefined;
  let ours: Map<string, boolean> | undefined;
  const out: NeedsYouItem[] = [];
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    const id = item.sessionId;
    if (id === sessionId) {
      out.push(item);
      continue;
    }
    if (!byId) byId = sessionIndex(sessions);
    let known = ours?.get(id);
    if (known === undefined) {
      // Walk up the chat's starters; a loop of links (or a chat not listed) is not ours.
      const first = byId.get(id);
      const next = first?.startedBy ?? first?.spawnedBy;
      if (next === undefined || next === id) {
        if (!ours) ours = new Map<string, boolean>();
        ours.set(id, false);
        known = false;
      } else if (next === sessionId) {
        if (!ours) ours = new Map<string, boolean>();
        ours.set(id, true);
        known = true;
      } else {
        const nextKnown = ours?.get(next);
        if (nextKnown !== undefined) {
          ours!.set(id, nextKnown);
          known = nextKnown;
        } else {
          if (!ours) ours = new Map<string, boolean>();
          const seen: string[] = [id, next];
          let seenSet: Set<string> | undefined;
          let at = next;
          let found = false;
          while (true) {
            const session = byId.get(at);
            const parent = session?.startedBy ?? session?.spawnedBy;
            if (parent === undefined) break;
            if (parent === sessionId) {
              found = true;
              break;
            }
            const cached = ours.get(parent);
            if (cached !== undefined) {
              found = cached;
              break;
            }
            if (seenSet) {
              if (seenSet.has(parent)) break;
              seenSet.add(parent);
            } else {
              if (seen.includes(parent)) break;
              if (seen.length >= 12) {
                seenSet = new Set(seen);
                seenSet.add(parent);
              }
            }
            seen.push(parent);
            at = parent;
          }
          for (let j = 0; j < seen.length; j += 1) ours.set(seen[j]!, found);
          known = found;
        }
      }
    }
    if (known) out.push(item);
  }
  return out;
}

/// The order a press visits asks in: this chat's first, then the others, newest first.
export function pillOrder(items: readonly NeedsYouItem[], sessionId: string | undefined): NeedsYouItem[] {
  const len = items.length;
  if (len === 0) return [];
  const here: NeedsYouItem[] = [];
  let away: NeedsYouItem[] | undefined;
  for (let i = 0; i < len; i += 1) {
    const item = items[i]!;
    if (item.sessionId === sessionId) {
      here.push(item);
    } else {
      if (!away) away = [];
      away.push(item);
    }
  }
  if (!away) return here;
  if (here.length === 0) return away;
  for (let i = 0; i < away.length; i += 1) here.push(away[i]!);
  return here;
}

/// The next ask a press goes to: with `behind`, the press already jumped to this chat's own ask, so
/// it stays; else the next ask elsewhere after `last` (the one the previous press went to).
export function nextAsk(
  items: readonly NeedsYouItem[],
  sessionId: string | undefined,
  behind: boolean,
  last: string | undefined,
): NeedsYouItem | undefined {
  let firstAway: NeedsYouItem | undefined;
  let sawLast = false;
  let afterLast: NeedsYouItem | undefined;
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    if (item.sessionId === sessionId) {
      if (behind) return undefined;
      continue;
    }
    if (firstAway === undefined) firstAway = item;
    if (sawLast) {
      if (afterLast === undefined) afterLast = item;
      if (!behind) break;
    } else if (item.id === last) {
      sawLast = true;
    }
  }
  return afterLast ?? firstAway;
}
