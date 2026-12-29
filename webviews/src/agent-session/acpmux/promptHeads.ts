import { sentByPerson, type AcpmuxRow } from "./model";

/// One prompt as the index names it.
/// `others`: the person did not type it (acpmux's `others`, hub/paging.rs `prompt_index_msg`).
/// `reply`: the start of the turn's reply (its first assistant text), when the index or the held rows had it: the scroll
/// rail's card previews it for a turn outside the held window (RFD 0199 §1), cut to `REPLY_HEAD_CHARS`.
export type PromptHead = { seq: number; at: number; text: string; promptId?: string; others?: true; reply?: string };

/// What of a turn's reply a head keeps: past what the card's preview reads (threadMinimap/model.ts `PREVIEW`, 480
/// chars of spans) with room for the markdown it drops.
export const REPLY_HEAD_CHARS = 600;

/// Operation counts the bound tests read (webviews/test/prompt-heads-bounds.test.ts): `idScans` counts prompts a
/// promptId lookup stepped over, `mergedHeads` the heads a `merged` copied.
export const promptHeadsStats = { idScans: 0, mergedHeads: 0 };

/// A chat's prompt index (`_acpmux/events` `promptIndex`): each prompt older than the held rows, by seq, oldest first,
/// with its time, the start of its text and its promptId. It is held as columns, never as an object a prompt: a
/// 100k-row chat's 50k prompts were a row, a turn, a tick and a key map entry each in the rail, about 15 MB of the
/// renderer's heap a chat (bench/chat-100k-flat.bench.ts). Readers ask for one prompt at a time (railRows.ts names
/// only the rows it draws or looks up).
///
/// Plain data, read through the `PromptHeads` functions: a snapshot is copied with `structuredClone` on its way to a
/// gallery's pane, and a copy keeps typed arrays and strings but no class's methods.
export type PromptHeads = {
  /// The prompts this view holds: a prefix of the columns (`PromptHeads.before`).
  readonly length: number;
  readonly seqs: Float64Array;
  readonly ats: Float64Array;
  /// Every prompt's text joined, and where each starts (one more than `seqs`: the last is the end).
  readonly texts: string;
  readonly textStarts: Uint32Array;
  /// The promptIds the same way, when any prompt has one. A promptId an earlier prompt already has is left out (an
  /// empty string), so every prompt's key is its own (railRows.ts `indexedTurn`; model.ts `ticksOf` did the same).
  readonly promptIds?: string;
  readonly promptIdStarts?: Uint32Array;
  /// 1 for each prompt the person did not type (`PromptHead.others`), when any is.
  readonly others?: Uint8Array;
  /// Each prompt's reply head (`PromptHead.reply`) the same way, when any prompt has one; an empty one is none.
  readonly replies?: string;
  readonly replyStarts?: Uint32Array;
};

const EMPTY_FILLS: readonly (readonly [number, string])[] = [];

function of(heads: readonly PromptHead[]): PromptHeads {
  const n = heads.length;
  const seqs = new Float64Array(n);
  const ats = new Float64Array(n);
  const textStarts = new Uint32Array(n + 1);
  const textParts: string[] = [];
  let textAt = 0;

  let seen: Set<string> | undefined;
  let idStarts: Uint32Array | undefined;
  let idParts: string[] | undefined;
  let idAt = 0;

  let others: Uint8Array | undefined;

  let replyStarts: Uint32Array | undefined;
  let replyParts: string[] | undefined;
  let replyAt = 0;

  for (let i = 0; i < n; i += 1) {
    const head = heads[i]!;
    seqs[i] = head.seq;
    ats[i] = head.at;

    const headText = head.text;
    textStarts[i] = textAt;
    textParts.push(headText);
    textAt += headText.length;

    const rawId = head.promptId;
    if (rawId) {
      if (seen === undefined) {
        seen = new Set<string>();
        idStarts = new Uint32Array(n + 1);
        idParts = [];
      }
      idStarts![i] = idAt;
      if (!seen.has(rawId)) {
        seen.add(rawId);
        idParts!.push(rawId);
        idAt += rawId.length;
      }
    } else if (idStarts !== undefined) {
      idStarts[i] = idAt;
    }

    if (head.others) {
      others ??= new Uint8Array(n);
      others[i] = 1;
    }

    const rawReply = head.reply;
    if (rawReply) {
      if (replyStarts === undefined) {
        replyStarts = new Uint32Array(n + 1);
        replyParts = [];
      }
      const clipped = rawReply.length > REPLY_HEAD_CHARS ? rawReply.slice(0, REPLY_HEAD_CHARS) : rawReply;
      replyStarts[i] = replyAt;
      replyParts!.push(clipped);
      replyAt += clipped.length;
    } else if (replyStarts !== undefined) {
      replyStarts[i] = replyAt;
    }
  }
  textStarts[n] = textAt;
  if (idStarts !== undefined) idStarts[n] = idAt;
  if (replyStarts !== undefined) replyStarts[n] = replyAt;

  return {
    length: n,
    seqs,
    ats,
    texts: textParts.join(""),
    textStarts,
    ...(idStarts !== undefined ? { promptIds: idParts!.join(""), promptIdStarts: idStarts } : {}),
    ...(others !== undefined ? { others } : {}),
    ...(replyStarts !== undefined ? { replies: replyParts!.join(""), replyStarts } : {}),
  };
}

const isOthers = (heads: PromptHeads, index: number): boolean => heads.others?.[index] === 1;

/// One joined column of `heads`' prompts [start, end), with `fills` (index → value, ascending, each where the column
/// was empty) put in and `tail` after: integer and string work only, no head object a prompt (`merged`).
function splicedColumn(
  text: string | undefined,
  starts: Uint32Array | undefined,
  start: number,
  end: number,
  fills: readonly (readonly [number, string])[],
  tail: readonly string[] | undefined,
  tailLen: number,
): { text: string; starts: Uint32Array } {
  const kept = end - start;
  const out = new Uint32Array(kept + tailLen + 1);
  const from = starts ? starts[start]! : 0;
  const base = text ?? "";
  let delta = 0;
  let next = 0;
  const pieces: string[] = [];
  let cursor = from;
  if (fills.length === 0) {
    if (starts) {
      for (let index = start; index < end; index += 1) out[index - start] = starts[index]! - from;
    }
  } else {
    for (let index = start; index < end; index += 1) {
      const at = starts ? starts[index]! : 0;
      out[index - start] = at - from + delta;
      const fill = fills[next];
      if (fill && fill[0] === index) {
        pieces.push(base.slice(cursor, at), fill[1]);
        cursor = at;
        delta += fill[1].length;
        next += 1;
      }
    }
  }
  const to = starts ? starts[end]! : 0;
  if (to > cursor) pieces.push(base.slice(cursor, to));
  let at = to - from + delta;
  out[kept] = at;
  if (tail) {
    for (let index = 0; index < tailLen; index += 1) {
      const piece = tail[index]!;
      if (piece.length > 0) {
        pieces.push(piece);
        at += piece.length;
      }
      out[kept + index + 1] = at;
    }
  } else {
    for (let index = 0; index < tailLen; index += 1) out[kept + index + 1] = at;
  }
  return { text: pieces.join(""), starts: out };
}

/// `heads`' prompts [start, end) with `fills`' replies and `tail` (seq ascending, every one newer than the last
/// kept) after, as columns copied and spliced: O(kept) typed-array and integer work, a head object only for `tail`.
function spliced(
  heads: PromptHeads,
  start: number,
  end: number,
  fills: ReadonlyMap<number, string>,
  tail: readonly PromptHead[],
): PromptHeads {
  const kept = end - start;
  const tailLen = tail.length;
  const length = kept + tailLen;
  const seqs = new Float64Array(length);
  const ats = new Float64Array(length);
  seqs.set(heads.seqs.subarray(start, end));
  ats.set(heads.ats.subarray(start, end));

  const tailTexts: string[] = [];
  const hasIds = heads.promptIds !== undefined && heads.promptIdStarts !== undefined;
  const idMap =
    hasIds && tailLen > 0
      ? idMapOf(heads.promptIds!, heads.promptIdStarts!, heads.promptIdStarts!.length - 1)
      : undefined;
  let seen: Set<string> | undefined;
  let tailIds: string[] | undefined;
  let anyTailOther = false;
  let tailReplies: string[] | undefined;
  let anyTailReply = false;

  for (let i = 0; i < tailLen; i += 1) {
    const head = tail[i]!;
    seqs[kept + i] = head.seq;
    ats[kept + i] = head.at;
    tailTexts.push(head.text);
    const id = head.promptId ?? "";
    let acceptedId = "";
    if (id) {
      seen ??= new Set<string>();
      if (!seen.has(id)) {
        const at = idMap?.get(id);
        if (at === undefined || at < start || at >= end) {
          seen.add(id);
          acceptedId = id;
        }
      }
    }
    if (acceptedId) {
      if (tailIds === undefined) {
        tailIds = [];
        for (let k = 0; k < i; k += 1) tailIds.push("");
      }
      tailIds.push(acceptedId);
    } else if (tailIds !== undefined) {
      tailIds.push("");
    }
    if (head.others) anyTailOther = true;
    const rawReply = head.reply;
    if (rawReply) {
      if (tailReplies === undefined) {
        tailReplies = [];
        for (let k = 0; k < i; k += 1) tailReplies.push("");
      }
      tailReplies.push(rawReply.length > REPLY_HEAD_CHARS ? rawReply.slice(0, REPLY_HEAD_CHARS) : rawReply);
      anyTailReply = true;
    } else if (tailReplies !== undefined) {
      tailReplies.push("");
    }
  }

  const texts = splicedColumn(heads.texts, heads.textStarts, start, end, EMPTY_FILLS, tailTexts, tailLen);
  const anyKeptId = hasIds && heads.promptIdStarts![end]! > heads.promptIdStarts![start]!;
  const promptIds =
    anyKeptId || (seen !== undefined && seen.size > 0)
      ? splicedColumn(heads.promptIds, heads.promptIdStarts, start, end, EMPTY_FILLS, tailIds, tailLen)
      : undefined;

  const keptOthers = heads.others ? heads.others.subarray(start, end) : undefined;
  let others: Uint8Array | undefined;
  if ((keptOthers && keptOthers.includes(1)) || anyTailOther) {
    others = new Uint8Array(length);
    if (keptOthers) others.set(keptOthers);
    if (anyTailOther) {
      for (let i = 0; i < tailLen; i += 1) {
        if (tail[i]!.others) others[kept + i] = 1;
      }
    }
  }

  let fillList: (readonly [number, string])[] | readonly (readonly [number, string])[] = EMPTY_FILLS;
  let anyFillReply = false;
  if (fills.size > 0) {
    const list: [number, string][] = [];
    for (const [index, value] of fills) {
      const clipped = value.length > REPLY_HEAD_CHARS ? value.slice(0, REPLY_HEAD_CHARS) : value;
      if (clipped) anyFillReply = true;
      list.push([index, clipped]);
    }
    if (list.length > 1) list.sort((a, b) => a[0] - b[0]);
    fillList = list;
  }
  const anyKeptReply = heads.replyStarts ? heads.replyStarts[end]! > heads.replyStarts[start]! : false;
  const replies =
    anyKeptReply || anyFillReply || anyTailReply
      ? splicedColumn(heads.replies, heads.replyStarts, start, end, fillList, tailReplies, tailLen)
      : undefined;
  promptHeadsStats.mergedHeads += tailLen;
  return {
    length,
    seqs,
    ats,
    texts: texts.text,
    textStarts: texts.starts,
    ...(promptIds ? { promptIds: promptIds.text, promptIdStarts: promptIds.starts } : {}),
    ...(others ? { others } : {}),
    ...(replies ? { replies: replies.text, replyStarts: replies.starts } : {}),
  };
}

/// O(kept + added) two-pointer merge of `heads[start..end)` (already sorted by seq) and `added`
/// (already sorted by seq) directly into columnar storage without allocating PromptHead objects.
function mergedColumns(
  heads: PromptHeads,
  start: number,
  end: number,
  replies: ReadonlyMap<number, string>,
  added: readonly PromptHead[],
): PromptHeads {
  const kept = end - start;
  const addedLen = added.length;
  const length = kept + addedLen;
  const seqs = new Float64Array(length);
  const ats = new Float64Array(length);
  const textStarts = new Uint32Array(length + 1);
  const textParts: string[] = [];
  let textAt = 0;

  const hSeqs = heads.seqs;
  const hAts = heads.ats;
  const hTexts = heads.texts;
  const hTextStarts = heads.textStarts;
  const hIds = heads.promptIds;
  const hIdStarts = heads.promptIdStarts;
  const hOthers = heads.others;
  const hReplies = heads.replies;
  const hReplyStarts = heads.replyStarts;

  let seenIds: Set<string> | undefined;
  let idStarts: Uint32Array | undefined;
  let idParts: string[] | undefined;
  let idAt = 0;

  let others: Uint8Array | undefined;

  let replyStarts: Uint32Array | undefined;
  let replyParts: string[] | undefined;
  let replyAt = 0;

  const pushId = (outIdx: number, rawId: string) => {
    if (rawId) {
      if (seenIds === undefined) {
        seenIds = new Set<string>();
        idStarts = new Uint32Array(length + 1);
        idParts = [];
      }
      idStarts![outIdx] = idAt;
      if (!seenIds.has(rawId)) {
        seenIds.add(rawId);
        idParts!.push(rawId);
        idAt += rawId.length;
      }
    } else if (idStarts !== undefined) {
      idStarts[outIdx] = idAt;
    }
  };

  const pushReply = (outIdx: number, rawReply: string) => {
    if (rawReply) {
      if (replyStarts === undefined) {
        replyStarts = new Uint32Array(length + 1);
        replyParts = [];
      }
      const clipped = rawReply.length > REPLY_HEAD_CHARS ? rawReply.slice(0, REPLY_HEAD_CHARS) : rawReply;
      replyStarts[outIdx] = replyAt;
      replyParts!.push(clipped);
      replyAt += clipped.length;
    } else if (replyStarts !== undefined) {
      replyStarts[outIdx] = replyAt;
    }
  };

  let hi = start;
  let ai = 0;
  let out = 0;
  while (hi < end && ai < addedLen) {
    const aHead = added[ai]!;
    if (hSeqs[hi]! <= aHead.seq) {
      seqs[out] = hSeqs[hi]!;
      ats[out] = hAts[hi]!;
      const tFrom = hTextStarts[hi]!;
      const tTo = hTextStarts[hi + 1]!;
      textStarts[out] = textAt;
      if (tTo > tFrom) {
        textParts.push(hTexts.slice(tFrom, tTo));
        textAt += tTo - tFrom;
      }
      const rawId = hIds !== undefined && hIdStarts !== undefined ? hIds.slice(hIdStarts[hi]!, hIdStarts[hi + 1]!) : "";
      pushId(out, rawId);
      if (hOthers?.[hi] === 1) {
        others ??= new Uint8Array(length);
        others[out] = 1;
      }
      const filled = replies.get(hi);
      const rawReply =
        filled ||
        (hReplies !== undefined && hReplyStarts !== undefined
          ? hReplies.slice(hReplyStarts[hi]!, hReplyStarts[hi + 1]!)
          : "");
      pushReply(out, rawReply);
      hi += 1;
    } else {
      seqs[out] = aHead.seq;
      ats[out] = aHead.at;
      textStarts[out] = textAt;
      if (aHead.text.length > 0) {
        textParts.push(aHead.text);
        textAt += aHead.text.length;
      }
      pushId(out, aHead.promptId ?? "");
      if (aHead.others) {
        others ??= new Uint8Array(length);
        others[out] = 1;
      }
      pushReply(out, aHead.reply ?? "");
      ai += 1;
    }
    out += 1;
  }
  while (hi < end) {
    seqs[out] = hSeqs[hi]!;
    ats[out] = hAts[hi]!;
    const tFrom = hTextStarts[hi]!;
    const tTo = hTextStarts[hi + 1]!;
    textStarts[out] = textAt;
    if (tTo > tFrom) {
      textParts.push(hTexts.slice(tFrom, tTo));
      textAt += tTo - tFrom;
    }
    const rawId = hIds !== undefined && hIdStarts !== undefined ? hIds.slice(hIdStarts[hi]!, hIdStarts[hi + 1]!) : "";
    pushId(out, rawId);
    if (hOthers?.[hi] === 1) {
      others ??= new Uint8Array(length);
      others[out] = 1;
    }
    const filled = replies.get(hi);
    const rawReply =
      filled ||
      (hReplies !== undefined && hReplyStarts !== undefined
        ? hReplies.slice(hReplyStarts[hi]!, hReplyStarts[hi + 1]!)
        : "");
    pushReply(out, rawReply);
    hi += 1;
    out += 1;
  }
  while (ai < addedLen) {
    const aHead = added[ai]!;
    seqs[out] = aHead.seq;
    ats[out] = aHead.at;
    textStarts[out] = textAt;
    if (aHead.text.length > 0) {
      textParts.push(aHead.text);
      textAt += aHead.text.length;
    }
    pushId(out, aHead.promptId ?? "");
    if (aHead.others) {
      others ??= new Uint8Array(length);
      others[out] = 1;
    }
    pushReply(out, aHead.reply ?? "");
    ai += 1;
    out += 1;
  }
  textStarts[length] = textAt;
  if (idStarts !== undefined) idStarts[length] = idAt;
  if (replyStarts !== undefined) replyStarts[length] = replyAt;

  return {
    length,
    seqs,
    ats,
    texts: textParts.join(""),
    textStarts,
    ...(idStarts !== undefined ? { promptIds: idParts!.join(""), promptIdStarts: idStarts } : {}),
    ...(others !== undefined ? { others } : {}),
    ...(replyStarts !== undefined ? { replies: replyParts!.join(""), replyStarts } : {}),
  };
}

/// `persons` of each view it was asked for: a view's columns never change.
const personsOf = new WeakMap<PromptHeads, PromptHeads>();

function countBefore(heads: PromptHeads, seq: number): number {
  let low = 0;
  let high = heads.length;
  while (low < high) {
    const middle = (low + high) >>> 1;
    if (heads.seqs[middle]! < seq) low = middle + 1;
    else high = middle;
  }
  return low;
}

const text = (heads: PromptHeads, index: number): string =>
  heads.texts.slice(heads.textStarts[index]!, heads.textStarts[index + 1]!);

const promptId = (heads: PromptHeads, index: number): string | undefined =>
  heads.promptIds === undefined || !heads.promptIdStarts
    ? undefined
    : heads.promptIds.slice(heads.promptIdStarts[index]!, heads.promptIdStarts[index + 1]!) || undefined;

const reply = (heads: PromptHeads, index: number): string =>
  heads.replies === undefined || !heads.replyStarts
    ? ""
    : heads.replies.slice(heads.replyStarts[index]!, heads.replyStarts[index + 1]!);

/// Each columns' promptId → index map, built once on the first lookup: a hover over an indexed tick asked by key and
/// scanned the column, 114 µs a miss at 10k prompts (RFD 0199 §1). Keyed by the columns, so every view (`before`,
/// `length` cuts) shares one; a view checks the index is inside its length.
const idMaps = new WeakMap<Uint32Array, Map<string, number>>();
const idMapOf = (ids: string, starts: Uint32Array, count: number): Map<string, number> => {
  let map = idMaps.get(starts);
  if (map) return map;
  map = new Map();
  for (let index = 0; index < count; index += 1) {
    const from = starts[index]!;
    const to = starts[index + 1]!;
    if (to > from) map.set(ids.slice(from, to), index);
  }
  promptHeadsStats.idScans += count;
  idMaps.set(starts, map);
  return map;
};

export const PromptHeads = {
  EMPTY: of([]),
  of,
  /// The index of rows as a reader holds them (`user-<seq>` ids): tests and galleries.
  fromRows(rows: readonly AcpmuxRow[]): PromptHeads {
    return of(
      rows.map((row) => ({
        seq: Number(row.id.slice("user-".length)),
        at: row.at,
        text: row.text ?? "",
        ...(row.promptId ? { promptId: row.promptId } : {}),
        ...(sentByPerson(row) ? {} : { others: true as const }),
      })),
    );
  },
  seq: (heads: PromptHeads, index: number): number => heads.seqs[index]!,
  id: (heads: PromptHeads, index: number): string => `user-${heads.seqs[index]!}`,
  text,
  promptId,
  /// The reply head of the prompt at `index`, or "" when the index and the held rows had none.
  reply,
  /// Whether the person did not type the prompt at `index`.
  others: isOthers,
  /// Only the prompts the person typed: what the scroll rail ticks (Leo, 2026-11-27: "honestly non-user messages
  /// shouldnt appear in the scroll rail anymore"). `heads` itself when it holds no one else's.
  persons(heads: PromptHeads): PromptHeads {
    const rawOthers = heads.others;
    if (!rawOthers || !rawOthers.subarray(0, heads.length).includes(1)) return heads;
    const cached = personsOf.get(heads);
    if (cached) return cached;
    const len = heads.length;
    let keptCount = 0;
    for (let i = 0; i < len; i += 1) if (rawOthers[i] !== 1) keptCount += 1;

    const seqs = new Float64Array(keptCount);
    const ats = new Float64Array(keptCount);
    const textStarts = new Uint32Array(keptCount + 1);
    const textParts: string[] = [];
    let textAt = 0;

    const hasIds = heads.promptIds !== undefined && heads.promptIdStarts !== undefined;
    const idStarts = hasIds ? new Uint32Array(keptCount + 1) : undefined;
    const idParts: string[] | undefined = hasIds ? [] : undefined;
    let idAt = 0;

    const hasReplies = heads.replies !== undefined && heads.replyStarts !== undefined;
    const replyStarts = hasReplies ? new Uint32Array(keptCount + 1) : undefined;
    const replyParts: string[] | undefined = hasReplies ? [] : undefined;
    let replyAt = 0;

    const hSeqs = heads.seqs;
    const hAts = heads.ats;
    const hTexts = heads.texts;
    const hTextStarts = heads.textStarts;
    const hIds = heads.promptIds;
    const hIdStarts = heads.promptIdStarts;
    const hReplies = heads.replies;
    const hReplyStarts = heads.replyStarts;

    // Coalesce contiguous runs of kept prompts into single substring slices per run.
    let out = 0;
    let i = 0;
    while (i < len) {
      if (rawOthers[i] === 1) {
        i += 1;
        continue;
      }
      const runStart = i;
      while (i < len && rawOthers[i] !== 1) i += 1;
      const runEnd = i;
      const runLen = runEnd - runStart;
      seqs.set(hSeqs.subarray(runStart, runEnd), out);
      ats.set(hAts.subarray(runStart, runEnd), out);

      const tBase = hTextStarts[runStart]!;
      const tEnd = hTextStarts[runEnd]!;
      const tDelta = textAt - tBase;
      for (let j = 0; j < runLen; j += 1) textStarts[out + j] = hTextStarts[runStart + j]! + tDelta;
      if (tEnd > tBase) {
        textParts.push(hTexts.slice(tBase, tEnd));
        textAt += tEnd - tBase;
      }

      if (hasIds) {
        const iBase = hIdStarts![runStart]!;
        const iEnd = hIdStarts![runEnd]!;
        const iDelta = idAt - iBase;
        for (let j = 0; j < runLen; j += 1) idStarts![out + j] = hIdStarts![runStart + j]! + iDelta;
        if (iEnd > iBase) {
          idParts!.push(hIds!.slice(iBase, iEnd));
          idAt += iEnd - iBase;
        }
      }

      if (hasReplies) {
        const rBase = hReplyStarts![runStart]!;
        const rEnd = hReplyStarts![runEnd]!;
        const rDelta = replyAt - rBase;
        for (let j = 0; j < runLen; j += 1) replyStarts![out + j] = hReplyStarts![runStart + j]! + rDelta;
        if (rEnd > rBase) {
          replyParts!.push(hReplies!.slice(rBase, rEnd));
          replyAt += rEnd - rBase;
        }
      }

      out += runLen;
    }
    textStarts[keptCount] = textAt;
    if (idStarts !== undefined) idStarts[keptCount] = idAt;
    if (replyStarts !== undefined) replyStarts[keptCount] = replyAt;

    const persons: PromptHeads = {
      length: keptCount,
      seqs,
      ats,
      texts: textParts.join(""),
      textStarts,
      ...(idAt > 0 ? { promptIds: idParts!.join(""), promptIdStarts: idStarts! } : {}),
      ...(replyAt > 0 ? { replies: replyParts!.join(""), replyStarts: replyStarts! } : {}),
    };
    personsOf.set(heads, persons);
    return persons;
  },
  /// The prompt as a row (direct.ts `indexedPromptPlaceholders`).
  row(heads: PromptHeads, index: number): AcpmuxRow {
    const id = promptId(heads, index);
    return {
      id: `user-${heads.seqs[index]!}`,
      version: 1,
      at: heads.ats[index]!,
      kind: "user",
      text: text(heads, index),
      ...(id ? { promptId: id } : {}),
      ...(isOthers(heads, index) ? { untyped: true } : {}),
    };
  },
  /// The prompt at `index` as one head.
  head(heads: PromptHeads, index: number): PromptHead {
    const id = promptId(heads, index);
    return {
      seq: heads.seqs[index]!,
      at: heads.ats[index]!,
      text: text(heads, index),
      ...(id ? { promptId: id } : {}),
      ...(isOthers(heads, index) ? { others: true as const } : {}),
      ...(reply(heads, index) ? { reply: reply(heads, index) } : {}),
    };
  },
  /// `heads`' prompts with seq in [from, before) and `extra`'s there, one a seq (`heads`' wins), oldest first: a
  /// window of the chat keeps the prompts it let go of beside the index's (direct.ts `shedPrompts`, `newerLeft`).
  /// `heads` itself when `extra` adds none and nothing is cut. Head objects only for `extra` when every one it adds
  /// is newer than the kept prompts (`spliced`); else O(the prompts kept + extra) heads.
  merged(heads: PromptHeads, extra: Iterable<PromptHead>, from = -Infinity, before = Infinity): PromptHeads {
    const start = countBefore(heads, from);
    const end = countBefore(heads, before);
    const bySeq = new Map<number, PromptHead>();
    // A prompt both hold keeps `heads`' head, with `extra`'s reply when `heads` has none (an index from a daemon that
    // sends no reply heads, and the held rows' turn that had one).
    const replies = new Map<number, string>();
    for (const head of extra) {
      if (head.seq < from || head.seq >= before) continue;
      const at = PromptHeads.indexOfSeq(heads, head.seq);
      if (at < 0) bySeq.set(head.seq, head);
      else if (head.reply && !reply(heads, at)) replies.set(at, head.reply);
    }
    if (bySeq.size === 0 && replies.size === 0 && start === 0)
      return end === heads.length ? heads : { ...heads, length: end };
    // Every added prompt newer than the last kept one (a window's shed prompts after the index's): splice the
    // columns, a head object only for each added prompt. 2.2 ms a shed at 10k prompts as heads (RFD 0199 §1).
    const added = [...bySeq.values()];
    if (added.length > 1) added.sort((a, b) => a.seq - b.seq);
    if (end === start || added.length === 0 || added[0]!.seq > heads.seqs[end - 1]!)
      return spliced(heads, start, end, replies, added);
    promptHeadsStats.mergedHeads += end - start;
    return mergedColumns(heads, start, end, replies, added);
  },
  /// Each prompt as one head, oldest first (a `merged` of two indexes).
  *heads(heads: PromptHeads): Generator<PromptHead> {
    for (let index = 0; index < heads.length; index += 1) yield PromptHeads.head(heads, index);
  },
  /// The number of prompts before `seq`.
  countBefore,
  /// The prompts before `seq`, sharing these columns: `heads` itself when it holds no later one.
  before(heads: PromptHeads, seq: number): PromptHeads {
    const end = countBefore(heads, seq);
    return end === heads.length ? heads : { ...heads, length: end };
  },
  /// Where the prompt at `seq` is, or -1.
  indexOfSeq(heads: PromptHeads, seq: number): number {
    const at = countBefore(heads, seq);
    return at < heads.length && heads.seqs[at] === seq ? at : -1;
  },
  /// Where the prompt keyed by `id` is, or -1. O(1): the columns' map, built on the first lookup (O(n) once).
  indexOfPromptId(heads: PromptHeads, id: string): number {
    const ids = heads.promptIds;
    const starts = heads.promptIdStarts;
    if (ids === undefined || !starts || !id) return -1;
    const at = idMapOf(ids, starts, starts.length - 1).get(id);
    return at !== undefined && at < heads.length ? at : -1;
  },
};
