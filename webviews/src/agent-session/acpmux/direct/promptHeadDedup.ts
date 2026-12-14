import { PromptHeads, type PromptHead } from "../promptHeads";

export type InternalPromptHead = PromptHead & { steer?: true };

export type NewerPrompts = {
  prompts: InternalPromptHead[];
  promptTotal: number;
  omittedOthers: number;
};

/// Keep the count-only prefix when a bounded prompt index is combined with the retained newer tail. The index can
/// itself be a range view, so its logical prefix is part of the indexed count even though it has no physical head.
export function withLaterPromptPrefix(
  list: PromptHeads,
  left: NewerPrompts,
  retained: readonly InternalPromptHead[] = left.prompts,
): PromptHeads {
  const indexed = Math.max(0, PromptHeads.total(list) - retained.length);
  const omitted = left.promptTotal - left.prompts.length - indexed;
  if (omitted <= 0) return list;
  let others = left.omittedOthers;
  if (indexed > 0) {
    const indexedOthers = list.length - PromptHeads.persons(list).length;
    others += retained.filter((head) => head.others).length - indexedOthers;
  }
  const indexPrefix = PromptHeads.total(list) - list.length;
  return PromptHeads.withPrefix(list, indexPrefix + omitted, Math.max(0, Math.min(indexPrefix + omitted, others)));
}

export function boundNewerPrompts(prompts: InternalPromptHead[], limit: number, prior?: NewerPrompts): NewerPrompts {
  const omitted = prior ? prior.promptTotal - prior.prompts.length : 0;
  const tailLimit = prior && omitted > 0 ? Math.min(limit, prior.prompts.length) : limit;
  const cut = Math.max(0, prompts.length - tailLimit);
  let omittedOthers = prior?.omittedOthers ?? 0;
  for (let index = 0; index < cut; index += 1) if (prompts[index]!.others) omittedOthers += 1;
  return { prompts: cut ? prompts.slice(cut) : prompts, promptTotal: omitted + prompts.length, omittedOthers };
}

export function advanceNewerPrompts(left: NewerPrompts, through: number, loaded: readonly InternalPromptHead[]): void {
  if (left.prompts.length && left.prompts[0]!.seq <= through) {
    left.prompts = left.prompts.filter((head) => head.seq > through);
    left.promptTotal = left.prompts.length;
    left.omittedOthers = 0;
    return;
  }
  left.promptTotal = Math.max(left.prompts.length, left.promptTotal - loaded.length);
  const remaining = left.omittedOthers - loaded.filter((head) => head.others).length;
  left.omittedOthers = Math.max(0, Math.min(remaining, left.promptTotal - left.prompts.length));
}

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
  return PromptHeads.withPrefix(PromptHeads.of(kept), PromptHeads.total(list) - list.length, list.omittedOthers);
}

export function omitPromptIds(list: PromptHeads, ids: ReadonlySet<string>): PromptHeads {
  if (ids.size === 0 || list.length === 0 || list.promptIds === undefined) return list;
  let omit: Set<number> | undefined;
  for (const pid of ids) {
    const at = PromptHeads.indexOfPromptId(list, pid);
    if (at >= 0) (omit ??= new Set()).add(at);
  }
  if (!omit) return list;
  const kept: PromptHead[] = [];
  for (let i = 0; i < list.length; i += 1) if (!omit.has(i)) kept.push(PromptHeads.head(list, i));
  return PromptHeads.withPrefix(PromptHeads.of(kept), PromptHeads.total(list) - list.length, list.omittedOthers);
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
