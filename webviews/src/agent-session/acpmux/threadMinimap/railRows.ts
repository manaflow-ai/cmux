import { withoutRelayLabelOfMessage } from "../conversation/relayEnvelope";
import { promptPreview } from "../conversation/nextStepAsk";
import { PromptHeads } from "../promptHeads";
import { replyPreview, type MinimapTick, type MinimapTurn } from "./model";

/// Matches daemon agent-attribution wrappers (e.g. `From another agent (x4qm), not the user: ...`)
/// so unloaded indexed ticks format identically to loaded turns (muted `From <name>` header + clean
/// body) instead of leaking raw internal wrapper prose into the preview card title.
const AGENT_ATTRIBUTION_RE =
  /^From another agent \(([^,)]+)(?:,[^)]*)?\),\s*not the (?:user|person)[^:\n]*:\s*/i;

function formatIndexedPrompt(raw: string, headOthers: boolean): { prompt: string; from?: string; others?: true } {
  const trimmed = raw.trim();
  const attr = AGENT_ATTRIBUTION_RE.exec(trimmed);
  if (attr) {
    const sender = attr[1]!.trim();
    const rest = withoutRelayLabelOfMessage(trimmed.slice(attr[0].length)).trim();
    return {
      prompt: promptPreview(rest || trimmed),
      ...(sender ? { from: sender } : {}),
      others: true,
    };
  }
  const stripped = withoutRelayLabelOfMessage(trimmed).trim();
  return {
    prompt: promptPreview(stripped || trimmed),
    ...(headOthers ? { others: true as const } : {}),
  };
}

export type BackboneOverlay<T extends MinimapTick> = {
  readonly backbone: PromptHeads;
  readonly bound: ReadonlyMap<number, T>;
  readonly boundIndices: readonly number[];
  /// When the loaded transcript window sits inside a single straddled turn whose opening prompt is
  /// older than the loaded page (`boundIndices.length === 0`), names the backbone index owning the
  /// displayed rows so the rail highlights that turn instead of snapping to index 0.
  readonly ownerIndex?: number;
};

/// Logical rail rows:
/// - In single-source backbone mode (`backboneOverlay`), the rail length and tick identities come
///   exclusively from `backbone` (authoritative `_acpmux/prompt_index` + live tail), and loaded
///   transcript rows overlay matching indices via `bound`. Tick count can never drift on scroll,
///   pagination, or kept->live window transitions.
/// - In legacy / fallback mode (older daemons or unit fixtures without a backbone), rows are
///   `pendingCount` + `earlier` + `items` + `later`.
export class RailRows<T extends MinimapTick> {
  readonly length: number;
  /// Where the held prompts start: past the count-only and the indexed ones (or first bound index in backbone mode).
  readonly heldStart: number;
  /// Where the newer prompts (`later`) start: past the held ones.
  readonly laterStart: number;
  /// Sorted backbone indices that currently have a mounted transcript row (backbone mode only).
  readonly boundIndices?: readonly number[];
  /// Owning backbone index when mounted rows sit inside a straddled turn with no mounted prompt row.
  readonly ownerIndex?: number;
  readonly backbone?: PromptHeads;
  private readonly bound?: ReadonlyMap<number, T>;
  private keys?: Map<string, number>;

  constructor(
    readonly items: readonly T[],
    readonly pendingCount: number,
    readonly sessionId: string,
    private readonly pending: (sessionId: string, index: number) => T,
    readonly earlier: PromptHeads = PromptHeads.EMPTY,
    readonly later: PromptHeads = PromptHeads.EMPTY,
    overlay?: BackboneOverlay<T>,
  ) {
    if (overlay) {
      this.backbone = overlay.backbone;
      this.bound = overlay.bound;
      this.boundIndices = overlay.boundIndices;
      this.ownerIndex = overlay.ownerIndex;
      this.heldStart = overlay.boundIndices.length > 0 ? overlay.boundIndices[0]! : overlay.backbone.length;
      this.laterStart =
        overlay.boundIndices.length > 0
          ? overlay.boundIndices[overlay.boundIndices.length - 1]! + 1
          : overlay.backbone.length;
      this.length = overlay.backbone.length;
    } else {
      this.heldStart = pendingCount + earlier.length;
      this.laterStart = this.heldStart + items.length;
      this.length = this.laterStart + later.length;
    }
  }

  at(index: number): T | undefined {
    const at = index < 0 ? this.length + index : index;
    if (at < 0 || at >= this.length) return undefined;
    if (this.backbone) {
      const bound = this.bound?.get(at);
      if (bound) return bound;
      return indexedTurn(this.backbone, this.sessionId, at) as unknown as T;
    }
    if (at < this.pendingCount) return this.pending(this.sessionId, at);
    if (at < this.heldStart) return indexedTurn(this.earlier, this.sessionId, at - this.pendingCount) as unknown as T;
    if (at < this.laterStart) return this.items[at - this.heldStart];
    return indexedTurn(this.later, this.sessionId, at - this.laterStart) as unknown as T;
  }

  /// Authoritative prompt seq for logical rail index `index`, when known from the backbone or
  /// earlier/later index columns (including negative seqs for native history).
  seqAt(index: number): number | undefined {
    const at = index < 0 ? this.length + index : index;
    if (at < 0 || at >= this.length) return undefined;
    if (this.backbone) return PromptHeads.seq(this.backbone, at);
    if (at < this.pendingCount) return undefined;
    if (at < this.heldStart) return PromptHeads.seq(this.earlier, at - this.pendingCount);
    if (at >= this.laterStart) return PromptHeads.seq(this.later, at - this.laterStart);
    const item = this.items[at - this.heldStart];
    if (!item?.id.startsWith("user-")) return undefined;
    const seq = Number(item.id.slice("user-".length));
    return Number.isFinite(seq) ? seq : undefined;
  }

  keyIndex(key: string): number | undefined {
    if (this.backbone) {
      return indexedKeyIndex(this.backbone, this.sessionId, key);
    }
    const prefix = `${this.sessionId}#pending:`;
    if (key.startsWith(prefix)) {
      const at = Number(key.slice(prefix.length));
      if (Number.isInteger(at) && at >= 0 && at < this.pendingCount && key === `${prefix}${at}`) return at;
    }
    this.keys ??= new Map(this.items.map((tick, index) => [tick.key, index + this.heldStart]));
    const held = this.keys.get(key);
    if (held !== undefined) return held;
    const indexed = indexedKeyIndex(this.earlier, this.sessionId, key);
    if (indexed !== undefined) return indexed + this.pendingCount;
    const later = indexedKeyIndex(this.later, this.sessionId, key);
    return later === undefined ? undefined : later + this.laterStart;
  }

  /// Search held prompts only; pending and indexed rows have no row of their own to find.
  findHeld(predicate: (item: T) => boolean): number {
    if (this.bound && this.boundIndices) {
      for (const idx of this.boundIndices) {
        const item = this.bound.get(idx);
        if (item && predicate(item)) return idx;
      }
      return -1;
    }
    const at = this.items.findIndex(predicate);
    return at < 0 ? -1 : at + this.heldStart;
  }
}

export const turnRows = (
  items: readonly MinimapTurn[],
  pendingCount: number,
  sessionId = "",
  earlier?: PromptHeads,
  later?: PromptHeads,
  overlay?: BackboneOverlay<MinimapTurn>,
) => new RailRows(items, pendingCount, sessionId, pendingTurn, earlier, later, overlay);

export const tickRows = (
  items: readonly MinimapTick[],
  pendingCount: number,
  sessionId = "",
  earlier?: PromptHeads,
  later?: PromptHeads,
  overlay?: BackboneOverlay<MinimapTick>,
) => new RailRows(items, pendingCount, sessionId, pendingTurn, earlier, later, overlay);

const PROMPT_KEY_MARKER = "#prompt-";
const USER_SEQ_RE = /^user-(-?\d+)$/;

function turnPromptId(turn: MinimapTurn, sessionId: string): string | undefined {
  const prefix = `${sessionId}${PROMPT_KEY_MARKER}`;
  if (turn.key.startsWith(prefix)) return turn.key.slice(prefix.length) || undefined;
  return undefined;
}

function turnSeq(turn: MinimapTurn): number | undefined {
  const match = USER_SEQ_RE.exec(turn.id);
  if (!match) return undefined;
  const seq = Number(match[1]);
  return Number.isFinite(seq) ? seq : undefined;
}

function headPrefix64(heads: PromptHeads, index: number): string {
  return formatIndexedPrompt(PromptHeads.text(heads, index), PromptHeads.others(heads, index))
    .prompt.trim()
    .slice(0, 64);
}

function turnPrefix64(turn: MinimapTurn): string {
  return turn.prompt.trim().slice(0, 64);
}

/// Pure O(loadedTurns) 1-to-1 monotonic projection binding loaded transcript turns onto their
/// authoritative indices in `backbone`. Never adds, removes, or resizes ticks.
export function bindBackbone(
  backbone: PromptHeads,
  loadedTurns: readonly MinimapTurn[],
  loadedTicks: readonly MinimapTick[],
  sessionId: string,
  straddled?: { readonly hasRows: boolean; readonly firstRowSeq?: number; readonly laterCount?: number },
): { turns: BackboneOverlay<MinimapTurn>; ticks: BackboneOverlay<MinimapTick> } {
  const count = loadedTurns.length;
  const matched = new Int32Array(count).fill(-1);
  const claimed = new Set<number>();

  // Pass 1: exact identity (promptId O(1) map, then exact user-<seq> binary search).
  for (let i = 0; i < count; i += 1) {
    const turn = loadedTurns[i]!;
    let at = -1;
    const pid = turnPromptId(turn, sessionId);
    if (pid) at = PromptHeads.indexOfPromptId(backbone, pid);
    if (at < 0) {
      const seq = turnSeq(turn);
      if (seq !== undefined) at = PromptHeads.indexOfSeq(backbone, seq);
    }
    if (at >= 0 && !claimed.has(at)) {
      matched[i] = at;
      claimed.add(at);
    }
  }

  // Pass 2: monotonic bounded match for v2 `row-N` turns that carry no promptId (e.g. adopted
  // native turns in `chatRows`). Anchors keep order strictly monotonic so repeated prompts like
  // "continue" never collide.
  let lo = 0;
  for (let i = 0; i < count; i += 1) {
    if (matched[i]! >= 0) {
      lo = matched[i]! + 1;
      continue;
    }
    let hi = backbone.length - 1;
    for (let j = i + 1; j < count; j += 1) {
      if (matched[j]! >= 0) {
        hi = matched[j]! - 1;
        break;
      }
    }
    if (lo > hi) continue;
    const turn = loadedTurns[i]!;
    const prefix = turnPrefix64(turn);
    const turnSec = turn.metadata?.at ? Math.floor(turn.metadata.at / 1000) : 0;
    let found = -1;
    if (prefix.length > 0 && turnSec > 0) {
      for (let k = lo; k <= hi; k += 1) {
        if (claimed.has(k)) continue;
        const headAt = PromptHeads.at(backbone, k);
        if (headAt > 0 && Math.abs(Math.floor(headAt / 1000) - turnSec) <= 5 && headPrefix64(backbone, k) === prefix) {
          found = k;
          break;
        }
      }
    }
    if (found < 0 && prefix.length > 0) {
      for (let k = lo; k <= hi; k += 1) {
        if (claimed.has(k)) continue;
        if (headPrefix64(backbone, k) === prefix) {
          found = k;
          break;
        }
      }
    }
    if (found < 0 && turnSec > 0) {
      for (let k = lo; k <= hi; k += 1) {
        if (claimed.has(k)) continue;
        const headAt = PromptHeads.at(backbone, k);
        if (headAt > 0 && Math.abs(Math.floor(headAt / 1000) - turnSec) <= 2) {
          found = k;
          break;
        }
      }
    }
    if (found >= 0) {
      matched[i] = found;
      claimed.add(found);
      lo = found + 1;
    }
  }

  const boundTurns = new Map<number, MinimapTurn>();
  const boundTicks = new Map<number, MinimapTick>();
  const boundIndices: number[] = [];
  for (let i = 0; i < count; i += 1) {
    const idx = matched[i]!;
    if (idx < 0) continue;
    const turn = loadedTurns[i]!;
    const tick = loadedTicks[i] ?? turn;
    const stableKey = indexedKey(backbone, sessionId, idx);
    const backboneSeq = PromptHeads.seq(backbone, idx);
    const markSeq = Number.isSafeInteger(backboneSeq) && backboneSeq !== 0 ? backboneSeq : undefined;
    boundTurns.set(
      idx,
      turn.key === stableKey && turn.markSeq === markSeq
        ? turn
        : { ...turn, key: stableKey, ...(markSeq !== undefined ? { markSeq } : {}) },
    );
    boundTicks.set(
      idx,
      tick.key === stableKey && tick.markSeq === markSeq
        ? tick
        : { ...tick, key: stableKey, ...(markSeq !== undefined ? { markSeq } : {}) },
    );
    boundIndices.push(idx);
  }
  boundIndices.sort((a, b) => a - b);

  // When loaded transcript rows belong to a single straddled turn whose opening prompt is older
  // than the loaded window (`boundIndices.length === 0`), resolve the owning backbone prompt by
  // finding the last prompt at or before `firstRowSeq` (or falling back to `backbone.length - 1 -
  // laterCount` when rows have no comparable seq, e.g. v2 opaque row ids).
  let ownerIndex: number | undefined;
  if (boundIndices.length === 0 && backbone.length > 0 && straddled?.hasRows) {
    const seq = straddled.firstRowSeq;
    if (seq !== undefined && Number.isFinite(seq)) {
      let lo = 0;
      let hi = backbone.length;
      while (lo < hi) {
        const mid = (lo + hi) >>> 1;
        if (PromptHeads.seq(backbone, mid) <= seq) lo = mid + 1;
        else hi = mid;
      }
      ownerIndex = Math.max(0, lo - 1);
    } else {
      ownerIndex = Math.max(0, Math.min(backbone.length - 1, backbone.length - 1 - (straddled.laterCount ?? 0)));
    }
  }

  return {
    turns: { backbone, bound: boundTurns, boundIndices, ...(ownerIndex !== undefined ? { ownerIndex } : {}) },
    ticks: { backbone, bound: boundTicks, boundIndices, ...(ownerIndex !== undefined ? { ownerIndex } : {}) },
  };
}

/// Synthesize one count-only prompt when a displayed row or an interaction reads it.
export function pendingTurn(sessionId: string, at: number): MinimapTurn {
  return {
    index: -1,
    id: `pending:${at}`,
    key: `${sessionId}#pending:${at}`,
    prompt: "",
    reply: [],
    pending: true,
  };
}

/// Indexed prompts the rail has named, by index, per index and chat: a drawn row keeps its turn from render to
/// render (the tick's memo and its spoken label read it by identity). At most NAMED_KEPT a chat, about a few
/// screens of a tall rail; past that the cache starts over.
const named = new WeakMap<
  PromptHeads,
  { sessionId: string; turns: Map<number, MinimapTurn>; keys: Map<string, number> }
>();
const NAMED_KEPT = 2048;

function namedOf(heads: PromptHeads, sessionId: string) {
  let kept = named.get(heads);
  if (!kept || kept.sessionId !== sessionId) {
    kept = { sessionId, turns: new Map(), keys: new Map() };
    named.set(heads, kept);
  }
  return kept;
}

export function indexedKey(heads: PromptHeads, sessionId: string, at: number): string {
  const promptId = PromptHeads.promptId(heads, at);
  return `${sessionId}#${promptId ? `prompt-${promptId}` : PromptHeads.id(heads, at)}`;
}

/// The indexed prompt at `at` as a turn with no row (index -1), keyed as its turn is once its page is held
/// (model.ts `turnKey`): the tick keeps its element when the page arrives.
export function indexedTurn(heads: PromptHeads, sessionId: string, at: number): MinimapTurn {
  const kept = namedOf(heads, sessionId);
  const had = kept.turns.get(at);
  if (had) return had;
  if (kept.turns.size >= NAMED_KEPT) kept.turns.clear();
  const promptId = PromptHeads.promptId(heads, at);
  const id = PromptHeads.id(heads, at);
  const formatted = formatIndexedPrompt(PromptHeads.text(heads, at), PromptHeads.others(heads, at));
  const turn: MinimapTurn = {
    index: -1,
    id,
    key: `${sessionId}#${promptId ? `prompt-${promptId}` : id}`,
    prompt: formatted.prompt,
    ...(formatted.from ? { from: formatted.from } : {}),
    ...(formatted.others ? { others: true as const } : {}),
    // The turn's reply head, from the index or from the held rows before their window let them go (direct.ts
    // `promptsHeldIn`): the card previews an older turn as it did while its page was held (RFD 0199 §1).
    reply: replyPreview(PromptHeads.reply(heads, at)),
  };
  kept.turns.set(at, turn);
  return turn;
}

/// Where an indexed prompt's key (`indexedTurn`) is in `heads`, or undefined. A promptId is found by a scan of the
/// column, kept per key: hover and focus look up the same few keys on every render.
function indexedKeyIndex(heads: PromptHeads, sessionId: string, key: string): number | undefined {
  if (!heads.length || !key.startsWith(`${sessionId}#`)) return undefined;
  const rest = key.slice(sessionId.length + 1);
  if (rest.startsWith("user-")) {
    const seq = Number(rest.slice("user-".length));
    const at = Number.isFinite(seq) ? PromptHeads.indexOfSeq(heads, seq) : -1;
    // A prompt with a promptId keys on it, not its row.
    return at >= 0 && !PromptHeads.promptId(heads, at) ? at : undefined;
  }
  if (!rest.startsWith("prompt-")) return undefined;
  const kept = namedOf(heads, sessionId);
  let at = kept.keys.get(key);
  if (at === undefined) {
    at = PromptHeads.indexOfPromptId(heads, rest.slice("prompt-".length));
    if (kept.keys.size >= NAMED_KEPT) kept.keys.clear();
    kept.keys.set(key, at);
  }
  return at >= 0 ? at : undefined;
}
