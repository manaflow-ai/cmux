import { PromptHeads, type PromptHead } from "../promptHeads";

export type InternalPromptHead = PromptHead & { steer?: true };

/// Deduplicates prompt heads that share a `promptId` (such as a carried steer and its re-logged
/// turn opener), keeping the newest seq and preserving an earlier reply if the newest lacks one.
export function dedupPromptHeadsByPromptId(heads: readonly InternalPromptHead[]): InternalPromptHead[] {
  const lastIndex = new Map<string, number>();
  let hasDup = false;
  for (let i = 0; i < heads.length; i += 1) {
    const pid = heads[i]!.promptId;
    if (!pid) continue;
    if (lastIndex.has(pid)) hasDup = true;
    lastIndex.set(pid, i);
  }
  if (!hasDup) return heads as InternalPromptHead[];
  const carriedReplies = new Map<string, string>();
  for (let i = 0; i < heads.length; i += 1) {
    const head = heads[i]!;
    if (head.promptId && head.reply && lastIndex.get(head.promptId) !== i)
      carriedReplies.set(head.promptId, head.reply);
  }
  const out: InternalPromptHead[] = [];
  for (let i = 0; i < heads.length; i += 1) {
    const head = heads[i]!;
    if (head.promptId && lastIndex.get(head.promptId) !== i) continue;
    const reply = head.reply || (head.promptId ? carriedReplies.get(head.promptId) : undefined);
    out.push(reply && reply !== head.reply ? { ...head, reply } : head);
  }
  return out;
}

export function omitPromptSeqs(list: PromptHeads, omitSeqs: ReadonlySet<number>): PromptHeads {
  if (omitSeqs.size === 0 || list.length === 0) return list;
  let omit: Set<number> | undefined;
  for (const seq of omitSeqs) {
    const at = PromptHeads.indexOfSeq(list, seq);
    if (at >= 0) (omit ??= new Set()).add(at);
  }
  if (!omit) return list;
  const kept: PromptHead[] = [];
  for (let i = 0; i < list.length; i += 1) if (!omit.has(i)) kept.push(PromptHeads.head(list, i));
  return PromptHeads.of(kept);
}

export function omitPromptIds(
  list: PromptHeads,
  ids: ReadonlySet<string> | ReadonlyMap<string, unknown>,
): PromptHeads {
  if (ids.size === 0 || list.length === 0 || list.promptIds === undefined) return list;
  let kept: PromptHead[] | undefined;
  for (let i = 0; i < list.length; i += 1) {
    const pid = PromptHeads.promptId(list, i);
    if (pid && ids.has(pid)) {
      if (!kept) {
        kept = [];
        for (let j = 0; j < i; j += 1) kept.push(PromptHeads.head(list, j));
      }
      continue;
    }
    if (kept) kept.push(PromptHeads.head(list, i));
  }
  return kept ? PromptHeads.of(kept) : list;
}

/// Merges `extra` into `base` on `[from, before)` while dropping any steer head in `extra` whose
/// `promptId` already lives in `base` under another seq (carried steer vs re-logged opener).
export function mergeWithoutDuplicateSteers(
  base: PromptHeads,
  extra: Iterable<InternalPromptHead>,
  extraSteers: ReadonlySet<string>,
  from: number,
  before: number,
): PromptHeads {
  if (extraSteers.size === 0 || base.length === 0) return PromptHeads.merged(base, extra, from, before);
  const filtered: PromptHead[] = [];
  for (const head of extra) {
    if (head.seq < from || head.seq >= before) continue;
    if (head.promptId && extraSteers.has(head.promptId)) {
      const at = PromptHeads.indexOfPromptId(base, head.promptId);
      if (at >= 0 && PromptHeads.seq(base, at) !== head.seq) {
        const baseSeq = PromptHeads.seq(base, at);
        if (baseSeq >= from && baseSeq < before) {
          if (head.reply && !PromptHeads.reply(base, at))
            filtered.push({ ...PromptHeads.head(base, at), reply: head.reply });
          continue;
        }
      }
    }
    filtered.push(head);
  }
  return PromptHeads.merged(base, filtered, from, before);
}

type StoreUserRowLike = {
  kind: string;
  promptId?: string;
  at?: number;
  text?: string;
  resend?: string;
  incoming?: { kind?: string };
};

function sliceHeads(heads: PromptHeads, start: number, end: number): PromptHeads {
  if (start >= end || start >= heads.length || end <= 0) return PromptHeads.EMPTY;
  const from = Math.max(0, start);
  const to = Math.min(heads.length, end);
  if (from === 0 && to === heads.length) return heads;
  const out: PromptHead[] = [];
  for (let i = from; i < to; i += 1) out.push(PromptHeads.head(heads, i));
  return PromptHeads.of(out);
}

function rowTextPrefix(row: StoreUserRowLike): string {
  return (row.resend ?? row.text ?? "").trim().slice(0, 64);
}

function headTextPrefix(heads: PromptHeads, index: number): string {
  return PromptHeads.text(heads, index).trim().slice(0, 64);
}

function matchUserInHeads(
  heads: PromptHeads,
  row: StoreUserRowLike,
  from: number,
  reverse: boolean,
): number {
  if (row.promptId) {
    const byId = PromptHeads.indexOfPromptId(heads, row.promptId);
    if (byId >= from) return byId;
  }
  const userSec = row.at && row.at > 0 ? Math.floor(row.at / 1000) : 0;
  const prefix = rowTextPrefix(row);
  if (prefix.length > 0) {
    // 1. Text prefix + close timestamp (±5 s) handles second-rounded v2 row timestamps.
    if (userSec > 0) {
      if (reverse) {
        for (let i = heads.length - 1; i >= from; i -= 1) {
          const headAt = PromptHeads.at(heads, i);
          if (headAt > 0 && Math.abs(Math.floor(headAt / 1000) - userSec) <= 5 && headTextPrefix(heads, i) === prefix)
            return i;
        }
      } else {
        for (let i = from; i < heads.length; i += 1) {
          const headAt = PromptHeads.at(heads, i);
          if (headAt > 0 && Math.abs(Math.floor(headAt / 1000) - userSec) <= 5 && headTextPrefix(heads, i) === prefix)
            return i;
        }
      }
    }
    // 2. Exact text prefix match anywhere in range (handles missing or clock-skewed timestamps).
    if (reverse) {
      for (let i = heads.length - 1; i >= from; i -= 1) {
        if (headTextPrefix(heads, i) === prefix) return i;
      }
    } else {
      for (let i = from; i < heads.length; i += 1) {
        if (headTextPrefix(heads, i) === prefix) return i;
      }
    }
  }
  return -1;
}

/// Partitions the complete `_acpmux/prompt_index` backbone into prompts strictly older (`earlier`)
/// and strictly newer (`later`) than the currently held v2 `chatRows` window. Keeping both sides
/// anchored to the single authoritative `heads` backbone guarantees that scrolling up (which evicts
/// bottom rows once `STORE_MAX_ROWS` is exceeded) never drops newer ticks or shifts the total count.
export function partitionStoreRows(
  heads: PromptHeads,
  rows: readonly StoreUserRowLike[],
): { earlier: PromptHeads; later: PromptHeads } {
  if (heads.length === 0) return { earlier: PromptHeads.EMPTY, later: PromptHeads.EMPTY };
  const loadedPromptIds = new Set<string>();
  let firstUser: StoreUserRowLike | undefined;
  let lastUser: StoreUserRowLike | undefined;
  for (const row of rows) {
    if (row.kind !== "user") continue;
    if (row.promptId) loadedPromptIds.add(row.promptId);
    if (row.incoming?.kind === "hidden") continue;
    if (!firstUser) firstUser = row;
    lastUser = row;
  }

  if (!firstUser || !lastUser) {
    const firstAt = rows[0]?.at ?? 0;
    const lastAt = rows[rows.length - 1]?.at ?? firstAt;
    if (firstAt <= 0) return { earlier: heads, later: PromptHeads.EMPTY };
    const firstSec = Math.floor(firstAt / 1000);
    const lastSec = Math.floor(lastAt / 1000);
    let earlierEnd = heads.length;
    for (let i = 0; i < heads.length; i += 1) {
      const headAt = PromptHeads.at(heads, i);
      if (headAt > 0 && Math.floor(headAt / 1000) > firstSec) {
        earlierEnd = i;
        break;
      }
    }
    let laterStart = earlierEnd;
    while (laterStart < heads.length) {
      const headAt = PromptHeads.at(heads, laterStart);
      if (headAt > 0 && Math.floor(headAt / 1000) > lastSec) break;
      laterStart += 1;
    }
    const earlier = sliceHeads(heads, 0, earlierEnd);
    const later = sliceHeads(heads, laterStart, heads.length);
    return {
      earlier: loadedPromptIds.size > 0 ? omitPromptIds(earlier, loadedPromptIds) : earlier,
      later: loadedPromptIds.size > 0 ? omitPromptIds(later, loadedPromptIds) : later,
    };
  }

  let startCut = matchUserInHeads(heads, firstUser, 0, false);
  if (startCut < 0) {
    const userSec = firstUser.at && firstUser.at > 0 ? Math.floor(firstUser.at / 1000) : 0;
    startCut = heads.length;
    if (userSec > 0) {
      for (let i = 0; i < heads.length; i += 1) {
        const headAt = PromptHeads.at(heads, i);
        if (headAt > 0 && Math.floor(headAt / 1000) >= userSec) {
          startCut = i;
          break;
        }
      }
    }
  }

  let endCut = matchUserInHeads(heads, lastUser, Math.max(0, startCut), true);
  if (endCut < 0) {
    const lastSec = lastUser.at && lastUser.at > 0 ? Math.floor(lastUser.at / 1000) : 0;
    if (lastSec > 0) {
      for (let i = heads.length - 1; i >= Math.max(0, startCut); i -= 1) {
        const headAt = PromptHeads.at(heads, i);
        if (headAt > 0 && Math.floor(headAt / 1000) <= lastSec) {
          endCut = i;
          break;
        }
      }
    }
  }

  const earlierRaw = sliceHeads(heads, 0, startCut);
  const laterRaw = endCut >= 0 && endCut + 1 < heads.length ? sliceHeads(heads, endCut + 1, heads.length) : PromptHeads.EMPTY;
  return {
    earlier: loadedPromptIds.size > 0 ? omitPromptIds(earlierRaw, loadedPromptIds) : earlierRaw,
    later: loadedPromptIds.size > 0 ? omitPromptIds(laterRaw, loadedPromptIds) : laterRaw,
  };
}

/// Computes the prompt heads strictly older than the currently loaded v2 `chatRows` window.
export function earlierForStoreRows(heads: PromptHeads, rows: readonly StoreUserRowLike[]): PromptHeads {
  return partitionStoreRows(heads, rows).earlier;
}
