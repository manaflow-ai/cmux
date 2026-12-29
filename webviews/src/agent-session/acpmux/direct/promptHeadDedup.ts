import { PromptHeads, type PromptHead } from "../promptHeads";

export type InternalPromptHead = PromptHead & { steer?: true };

/// Deduplicates prompt heads that share a `promptId` (such as a carried steer and its re-logged
/// turn opener), keeping the newest seq and preserving an earlier reply if the newest lacks one.
export function dedupPromptHeadsByPromptId(heads: readonly InternalPromptHead[]): InternalPromptHead[] {
  let lastIndex: Map<string, number> | undefined;
  let hasDup = false;
  for (let i = 0; i < heads.length; i += 1) {
    const pid = heads[i]!.promptId;
    if (!pid) continue;
    if (!lastIndex) lastIndex = new Map();
    else if (lastIndex.has(pid)) hasDup = true;
    lastIndex.set(pid, i);
  }
  if (!hasDup || !lastIndex) return heads as InternalPromptHead[];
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
    if (at >= 0) {
      if (!omit) omit = new Set();
      omit.add(at);
    }
  }
  if (!omit) return list;
  const kept: PromptHead[] = [];
  for (let i = 0; i < list.length; i += 1) if (!omit.has(i)) kept.push(PromptHeads.head(list, i));
  return PromptHeads.of(kept);
}

export function omitPromptIds(list: PromptHeads, ids: ReadonlySet<string>): PromptHeads {
  if (ids.size === 0 || list.length === 0 || list.promptIds === undefined) return list;
  let omit: Set<number> | undefined;
  for (const pid of ids) {
    const at = PromptHeads.indexOfPromptId(list, pid);
    if (at >= 0) {
      if (!omit) omit = new Set();
      omit.add(at);
    }
  }
  if (!omit) return list;
  const kept: PromptHead[] = [];
  for (let i = 0; i < list.length; i += 1) if (!omit.has(i)) kept.push(PromptHeads.head(list, i));
  return PromptHeads.of(kept);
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
