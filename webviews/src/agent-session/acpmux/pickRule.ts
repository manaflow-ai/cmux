// The model picker's rule is acpmux's (`_acpmux/pick/next`, cmux-tui/crates/acpmux/src/pick_rule.rs;
// Leo 2026-12-08: "i only expect changes to be atomic."): given the pick the pane shows and one change
// (account, harness, family tab, model, reasoning, This Mac or Cloud), acpmux answers the next pick,
// whole. This file carries the wire shapes and builds the offers from acpmux's own catalog; it decides
// nothing.
import type { HarnessHealth, HarnessVerdict } from "./harnessHealthNoticeModel";
import type { AcpmuxSnapshot } from "./model";

export const PICK_NEXT_METHOD = "_acpmux/pick/next";

export type PickPlace = "this-mac" | "cloud";

/// What the picker shows: one value per field, all of it acpmux's answer.
export type RulePick = {
  harness?: string;
  /// The account (acpmux route) the harness runs on; absent: the harness's own login.
  account?: string;
  /// The rail tab (model family) the harness sits under.
  family?: string;
  model?: string;
  reasoning?: string;
  place?: PickPlace;
};

export type RuleChange =
  | { kind: "account"; account: string | null }
  | { kind: "harness"; harness: string }
  | { kind: "family"; family: string }
  | { kind: "model"; model: string }
  | { kind: "reasoning"; reasoning: string }
  | { kind: "place"; place: PickPlace };

export type RouteOffer = {
  harness: string;
  account?: string;
  place?: PickPlace;
  family?: string;
  /// Absent: not known yet (the harness has not reported its models).
  models?: { id: string; family?: string; efforts: string[]; defaultEffort?: string }[];
  verdict?: HarnessVerdict;
};

/// acpmux's answer: the next pick, and why it is not exactly what was asked for, when it is not.
export type RuleOutcome = { pick: RulePick; code?: string; reason?: string };

/// What each harness of acpmux's catalog offers at `place`, with its detection verdict when acpmux
/// answered one.
export function pickOffers(
  catalog: AcpmuxSnapshot["catalog"],
  health: Readonly<Record<string, HarnessHealth | undefined>> = {},
  place: PickPlace = "this-mac",
): RouteOffer[] {
  const offers: RouteOffer[] = [];
  for (let i = 0; i < catalog.length; i += 1) {
    const entry = catalog[i]!;
    const verdict = health[entry.id]?.verdict;
    const offer: RouteOffer = {
      harness: entry.id,
      place,
    };
    if (entry.family) offer.family = entry.family;
    const offerModels: NonNullable<RouteOffer["models"]> = [];
    for (let m = 0; m < entry.models.length; m += 1) {
      const model = entry.models[m]!;
      if (model.unavailable) continue;
      const item: NonNullable<RouteOffer["models"]>[number] = {
        id: model.id,
        efforts: model.efforts ?? [],
      };
      const family = model.family ?? entry.family;
      if (family) item.family = family;
      if (model.defaultEffort) item.defaultEffort = model.defaultEffort;
      offerModels.push(item);
    }
    if (offerModels.length > 0) offer.models = offerModels;
    if (verdict) offer.verdict = verdict;
    offers.push(offer);
  }
  return offers;
}

function isOutcome(value: unknown): value is RuleOutcome {
  const pick = (value as RuleOutcome | null | undefined)?.pick;
  return !!pick && typeof pick === "object";
}

/// Asks acpmux for the next pick. Undefined when acpmux predates the method or could not be asked:
/// the caller then keeps what it had, and never guesses a model of its own.
export async function askNextPick(
  request: (method: string, params: unknown) => Promise<unknown>,
  current: RulePick,
  change: RuleChange,
  offers: readonly RouteOffer[],
): Promise<RuleOutcome | undefined> {
  try {
    const answer = await request(PICK_NEXT_METHOD, { current, change, offers });
    return isOutcome(answer) ? answer : undefined;
  } catch {
    return undefined;
  }
}
