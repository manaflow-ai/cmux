// The memory inbox (acpmux `memory_offer` and `memory_resolved` records): after a turn in which the
// person corrected the agent, acpmux offers up to three facts to add to the project's instructions
// file (CLAUDE.md, AGENTS.md). The card under that turn (MemoryOfferCard.tsx) shows them as a small
// diff with Accept and Dismiss per fact; Accept writes the file through the daemon
// (`_acpmux/memory_resolve`), nothing is committed. This module is the card's state, derived once per
// record (direct.ts) and never per token: an offer, then each resolution that settles some of its
// facts. One offer may be settled one fact at a time, so several resolutions can name it; a fact is
// settled by the first one that names it.

/// The row kind that draws a memory offer (rows/registry.tsx).
export const MEMORY_OFFER = "memoryOffer";

/// A row's id for an offer: one row per offer, updated in place as its facts settle.
export const memoryRowId = (offerId: string) => `memory-${offerId}`;

/// The most facts one offer carries (the daemon's limit; a longer record is cut, never refused).
const MAX_FACTS = 3;

export type MemoryOffer = {
  offerId: string;
  /// The instructions file, relative to the chat's folder (`CLAUDE.md`).
  file: string;
  facts: string[];
  /// A line the file does not have yet that the first Accept adds above the facts.
  heading: string | null;
  /// The file does not exist yet: the first Accept creates it.
  created: boolean;
  accepted: string[];
  dismissed: string[];
  /// Facts a request is settling now (client only): their buttons wait.
  busy?: string[];
  /// The daemon's message for the last request that failed (client only); its facts stay actionable.
  error?: string;
};

export type MemoryFactState = "pending" | "busy" | "accepted" | "dismissed";

export type MemoryCardState = {
  file: string;
  created: boolean;
  /// The heading line the next Accept adds: none once a fact was accepted (the file has it then).
  heading: string | null;
  facts: { text: string; state: MemoryFactState }[];
  /// Facts still waiting for the person (busy ones included).
  pending: number;
  accepted: number;
  /// Every fact is settled: the card is its one-line note.
  settled: boolean;
  error?: string;
};

/// An offer from a `memory_offer` record's data, or undefined for one the card cannot draw (no id,
/// no file, no facts).
export function memoryOfferFromRecord(data: unknown): MemoryOffer | undefined {
  if (!data || typeof data !== "object") return undefined;
  const record = data as Record<string, unknown>;
  const offerId = typeof record.offerId === "string" ? record.offerId : "";
  const file = typeof record.file === "string" ? record.file.trim() : "";
  if (!offerId || !file || !Array.isArray(record.facts)) return undefined;
  const facts: string[] = [];
  for (let i = 0; i < record.facts.length; i += 1) {
    const item = record.facts[i];
    if (typeof item !== "string") continue;
    const trimmed = item.trim();
    if (!trimmed || facts.includes(trimmed)) continue;
    facts.push(trimmed);
    if (facts.length === MAX_FACTS) break;
  }
  if (!facts.length) return undefined;
  const trimmedHeading = typeof record.heading === "string" ? record.heading.trim() : "";
  const heading = trimmedHeading || null;
  return { offerId, file, facts, heading, created: record.created === true, accepted: [], dismissed: [] };
}

/// The offer after a resolution (a `memory_resolved` record's data, or `_acpmux/memory_resolve`'s
/// result): the facts it names that were still open settle; one already settled keeps its first
/// outcome, and a fact the offer does not have is ignored. The facts it settles are no longer busy,
/// and a resolution that settles something clears the last error.
export function settleMemoryOffer(offer: MemoryOffer, data: unknown): MemoryOffer {
  if (!data || typeof data !== "object") return offer;
  const record = data as Record<string, unknown>;
  if (typeof record.offerId === "string" && record.offerId !== offer.offerId) return offer;
  const prevAccepted = offer.accepted.length ? new Set(offer.accepted) : undefined;
  const prevDismissed = offer.dismissed.length ? new Set(offer.dismissed) : undefined;
  const open = new Set<string>();
  for (let i = 0; i < offer.facts.length; i += 1) {
    const fact = offer.facts[i]!;
    if (!prevAccepted?.has(fact) && !prevDismissed?.has(fact)) open.add(fact);
  }
  const accepted: string[] = [];
  if (Array.isArray(record.accepted)) {
    for (let i = 0; i < record.accepted.length; i += 1) {
      const fact = record.accepted[i];
      if (typeof fact === "string" && open.delete(fact)) accepted.push(fact);
    }
  }
  const dismissed: string[] = [];
  if (Array.isArray(record.dismissed)) {
    for (let i = 0; i < record.dismissed.length; i += 1) {
      const fact = record.dismissed[i];
      if (typeof fact === "string" && open.delete(fact)) dismissed.push(fact);
    }
  }
  if (!accepted.length && !dismissed.length) return offer;
  let busy: string[] | undefined;
  if (offer.busy?.length) {
    const settled = new Set<string>(accepted);
    for (let i = 0; i < dismissed.length; i += 1) settled.add(dismissed[i]!);
    const nextBusy: string[] = [];
    for (let i = 0; i < offer.busy.length; i += 1) {
      const fact = offer.busy[i]!;
      if (!settled.has(fact)) nextBusy.push(fact);
    }
    if (nextBusy.length) busy = nextBusy;
  }
  return {
    ...offer,
    accepted: accepted.length ? [...offer.accepted, ...accepted] : offer.accepted,
    dismissed: dismissed.length ? [...offer.dismissed, ...dismissed] : offer.dismissed,
    busy,
    error: undefined,
  };
}

/// The offer while a request settles `facts`: they wait, and the last error goes.
export function memoryRequestStarted(offer: MemoryOffer, facts: readonly string[]): MemoryOffer {
  if (!offer.busy?.length && facts.length === 1) return { ...offer, busy: [facts[0]!], error: undefined };
  const seen = new Set<string>(offer.busy);
  for (let i = 0; i < facts.length; i += 1) seen.add(facts[i]!);
  return { ...offer, busy: Array.from(seen), error: undefined };
}

/// The offer after a request for `facts` failed: they are actionable again, with the daemon's message.
export function memoryRequestFailed(offer: MemoryOffer, facts: readonly string[], message: string): MemoryOffer {
  let busy: string[] | undefined;
  if (offer.busy?.length) {
    const failed = facts.length > 1 ? new Set(facts) : undefined;
    const single = facts.length === 1 ? facts[0] : undefined;
    const nextBusy: string[] = [];
    for (let i = 0; i < offer.busy.length; i += 1) {
      const fact = offer.busy[i]!;
      if (failed ? !failed.has(fact) : fact !== single) nextBusy.push(fact);
    }
    if (nextBusy.length) busy = nextBusy;
  }
  return { ...offer, busy, error: message || undefined };
}

/// What the card draws for an offer.
export function memoryCardState(offer: MemoryOffer): MemoryCardState {
  const accLen = offer.accepted.length;
  const acceptedSet = accLen > 1 ? new Set(offer.accepted) : undefined;
  const acceptedOne = accLen === 1 ? offer.accepted[0] : undefined;
  const disLen = offer.dismissed.length;
  const dismissedSet = disLen > 1 ? new Set(offer.dismissed) : undefined;
  const dismissedOne = disLen === 1 ? offer.dismissed[0] : undefined;
  const busyLen = offer.busy?.length ?? 0;
  const busySet = busyLen > 1 ? new Set(offer.busy) : undefined;
  const busyOne = busyLen === 1 ? offer.busy![0] : undefined;
  const facts: { text: string; state: MemoryFactState }[] = [];
  let pending = 0;
  for (let i = 0; i < offer.facts.length; i += 1) {
    const text = offer.facts[i]!;
    const state: MemoryFactState = (acceptedSet ? acceptedSet.has(text) : text === acceptedOne)
      ? "accepted"
      : (dismissedSet ? dismissedSet.has(text) : text === dismissedOne)
        ? "dismissed"
        : (busySet ? busySet.has(text) : text === busyOne)
          ? "busy"
          : "pending";
    if (state === "pending" || state === "busy") pending += 1;
    facts.push({ text, state });
  }
  const acceptedCount = acceptedSet ? acceptedSet.size : accLen;
  return {
    file: offer.file,
    created: offer.created && acceptedCount === 0,
    heading: acceptedCount ? null : offer.heading,
    facts,
    pending,
    accepted: acceptedCount,
    settled: pending === 0,
    error: offer.error,
  };
}

/// The facts the card can act on now (pending, not busy), in order.
export function actionableFacts(state: MemoryCardState): string[] {
  const out: string[] = [];
  for (let i = 0; i < state.facts.length; i += 1) {
    const fact = state.facts[i]!;
    if (fact.state === "pending") out.push(fact.text);
  }
  return out;
}
