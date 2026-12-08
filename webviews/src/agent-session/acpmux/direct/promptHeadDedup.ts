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

/// Computes the prompt heads strictly older than the currently loaded v2 `chatRows` window.
/// Matches the oldest loaded user row by `promptId`, then `(second-bucket timestamp, text prefix)`,
/// then timestamp boundary, and excludes any `promptId` already present in `rows` so the timeline
/// scrubber keeps an exact, constant tick count as older pages stream in.
export function earlierForStoreRows(
  heads: PromptHeads,
  rows: readonly { kind: string; promptId?: string; at?: number; text?: string }[],
): PromptHeads {
  if (heads.length === 0) return PromptHeads.EMPTY;
  const loadedPromptIds = new Set<string>();
  let firstUser: { promptId?: string; at?: number; text?: string } | undefined;
  for (const row of rows) {
    if (row.kind !== "user") continue;
    if (!firstUser) firstUser = row;
    if (row.promptId) loadedPromptIds.add(row.promptId);
  }
  let cutIndex = heads.length;
  if (firstUser) {
    let matched = -1;
    if (firstUser.promptId) matched = PromptHeads.indexOfPromptId(heads, firstUser.promptId);
    const userSec = firstUser.at && firstUser.at > 0 ? Math.floor(firstUser.at / 1000) : 0;
    const userPrefix = (firstUser.text ?? "").trim().slice(0, 64);
    if (matched < 0 && userSec > 0 && userPrefix.length > 0) {
      for (let i = 0; i < heads.length; i += 1) {
        const headAt = PromptHeads.at(heads, i);
        if (headAt <= 0) continue;
        if (Math.abs(Math.floor(headAt / 1000) - userSec) <= 2) {
          if (PromptHeads.text(heads, i).trim().slice(0, 64) === userPrefix) {
            matched = i;
            break;
          }
        }
      }
    }
    if (matched < 0 && userSec > 0) {
      for (let i = 0; i < heads.length; i += 1) {
        const headAt = PromptHeads.at(heads, i);
        if (headAt > 0 && Math.floor(headAt / 1000) >= userSec) {
          matched = i;
          break;
        }
      }
    }
    if (matched >= 0) cutIndex = matched;
  } else {
    const firstAt = rows[0]?.at ?? 0;
    if (firstAt > 0) {
      const firstSec = Math.floor(firstAt / 1000);
      for (let i = 0; i < heads.length; i += 1) {
        const headAt = PromptHeads.at(heads, i);
        if (headAt > 0 && Math.floor(headAt / 1000) >= firstSec) {
          cutIndex = i;
          break;
        }
      }
    }
  }
  if (cutIndex <= 0) return PromptHeads.EMPTY;
  let sliced: PromptHeads;
  if (cutIndex >= heads.length) {
    sliced = heads;
  } else {
    const out: PromptHead[] = [];
    for (let i = 0; i < cutIndex; i += 1) out.push(PromptHeads.head(heads, i));
    sliced = PromptHeads.of(out);
  }
  return loadedPromptIds.size > 0 ? omitPromptIds(sliced, loadedPromptIds) : sliced;
}
