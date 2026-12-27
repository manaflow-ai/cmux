// Included inference on Cloud v2, as the page knows it: the backend's answer (`cloud_inference status` through the
// bridge, cloud-ts protocol ext/model-route.ts `InferenceStatus`), kept in one store that the model picker, the
// consent sheet, the limit card and the start card all read. Nothing here decides a tier, a name or a number: the
// offer's name, its tier, the multiplier and whether consent is needed are all the backend's.
//
// The answer arrives two ways: asked (`cloud_inference status|agree|revoke|team:on|team:off`, each answered on
// `_meta["cmux.cloud"].inference`), and unasked when the bridge says it beside its machine list
// (`_meta["cmux.cloud"].machines.inference`). `hear` takes either.
import { useSyncExternalStore } from "react";
import { CLOUD_INCLUDED_KEPT_KEY, keepCloudIncluded, keptCloudIncluded } from "./cloudIncludedKept";
import { CLOUD_V2_HARNESS, isCloudV2Chat } from "./cloudV2";
import {
  CLOUD_INFERENCE_OPTION,
  consentView,
  zdrTrialOf,
  type ConsentPort,
  type InferenceTiers,
} from "./inferenceConsent";
import { translate, type StringKey } from "./i18n";
import { providerMarkId } from "../shared/harnessIcons";
import { releaseFlagOn } from "../../experiments/releaseFlags";
import { subscribeExperimentSwitches } from "../../experiments/switches";
import { sameJson } from "../../sameJson";
import { CLOUD_TEAM_CHANGE_EVENT } from "./cloudMachines";

const record = (value: unknown): Record<string, unknown> | undefined =>
  value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : undefined;

/// The inference status in a bridge answer or one of its `_meta`s; undefined when it says none.
export function cloudInferenceOf(answer: unknown): InferenceTiers | undefined {
  // Included inference (Particle) off by release flag: the page hears no offer, so no picker row, consent or limit.
  if (!releaseFlagOn("particleInferenceRelease")) return undefined;
  const outer = record(answer);
  const meta = record(outer?._meta) ?? outer;
  const cloud = record(meta?.["cmux.cloud"]);
  const said = record(cloud?.inference) ?? record(record(cloud?.machines)?.inference);
  return said && typeof said.state === "string" ? (said as unknown as InferenceTiers) : undefined;
}

/// A model the plan includes, as a Cloud picker lists it: the agent that runs it, the model and what people read.
export type IncludedOffer = {
  id: string;
  agent: string;
  model: string;
  name: string;
  provider: string;
  /// The tier a chat on it runs in now: shared-data once the person is in shared-data mode and that mode serves it.
  tier: "zdr" | "retained";
  /// How many times more included usage it has in shared-data mode, when the person is in that mode and the backend
  /// says a number: the picker says so on the row.
  more?: number;
  /// The backend names it the default of a new Cloud chat (`includedIsDefault`).
  preselect: boolean;
  /** A Free account may use this ZDR row only after an explicit choice that spends prepaid credits. */
  creditsRequired?: boolean;
  /** A shared-data row also has a separately selectable prepaid ZDR route. */
  prepaidZdr?: boolean;
  inferenceMode?: "free" | "free_zdr" | "zdr";
  /// The model's reasoning levels, lowest first, and the one it runs at with none picked. The agent that runs it
  /// offers none for it, so these are the picker's.
  efforts?: string[];
  defaultEffort?: string;
};
type AccountOffer = NonNullable<InferenceTiers["offer"]>[number];

function routedMode(row: AccountOffer): IncludedOffer["inferenceMode"] {
  const mode = row.inference_mode;
  return mode === "free" || mode === "free_zdr" || mode === "zdr" ? mode : undefined;
}

// A legacy Particle offer can name the model and tier without saying which allowance pays for it.
// Keep the raw identity for rejecting stale selections, but never offer it as a new choice or default.
// Same reservations as the Cloud bridge's isParticleModel. A cached launcher can list these
// before the account read arrives. The names can only veto a fallback, never authorize a route.
export function reservedCloudModel(id: string | undefined): boolean {
  return (
    id?.startsWith("claude/particle-ai/") === true ||
    id === "claude/deepseek-ai/deepseek-v41-flash-1017" ||
    id === "claude/moonshotai/kimi-k3.1-pro"
  );
}
const particleOffer = (row: AccountOffer) =>
  (typeof row.provider === "string" && row.provider.toLowerCase() === "particle") ||
  reservedCloudModel(`${row.agent}/${row.model}`);
const unroutedParticle = (row: AccountOffer) => particleOffer(row) && !routedMode(row);

/// Every usable included model in the backend's order (the lowest rank leads).
export function includedOffers(tiers: InferenceTiers | undefined): IncludedOffer[] {
  if (tiers?.state !== "included") return [];
  // The backend's offer says which route can serve each model. A person in shared-data mode runs every model that
  // mode serves in it, so those rows say shared-data, never zero data retention, and how much more usage it gives.
  const r = tiers.retention;
  const sharedOn = new Set(r?.available && r.active ? r.models.map((model) => model.id) : []);
  const times = typeof r?.retained_multiplier === "number" && r.retained_multiplier > 1 ? r.retained_multiplier : null;
  return (
    [...(tiers.offer ?? [])]
      // Credit-backed rows remain visible so a person with a confirmed balance can choose ZDR explicitly.
      // `includedOffer` and `includedPick` keep them out of automatic defaults.
      .filter((entry) => entry.agent && entry.model && entry.name && !unroutedParticle(entry))
      .sort((left, right) => left.rank - right.rank)
      .map((entry) => ({
        id: entry.id,
        agent: entry.agent!,
        model: entry.model!,
        name: entry.name,
        provider: entry.provider,
        ...(entry.credits_required ? { creditsRequired: true } : {}),
        ...(entry.prepaid_zdr ? { prepaidZdr: true } : {}),
        ...(routedMode(entry) ? { inferenceMode: entry.inference_mode } : {}),
        tier: sharedOn.has(entry.model!) ? ("retained" as const) : entry.tier,
        ...(sharedOn.has(entry.model!) && times !== null ? { more: times } : {}),
        // Any value names it the default: the page no longer narrows it to people with no login ("no_login").
        preselect: typeof entry.preselect === "string" && entry.preselect !== "" && entry.preselect !== "never",
        ...(entry.efforts?.length
          ? { efforts: [...entry.efforts], defaultEffort: entry.default_effort ?? entry.efforts[0]! }
          : {}),
      }))
  );
}
/// The included model a new Cloud chat starts on: the offer's first.
export function includedOffer(tiers: InferenceTiers | undefined): IncludedOffer | undefined {
  return includedOffers(tiers).find((offer) => !offer.creditsRequired);
}

/// The picker entry an offer lists under: its provider's ("Particle" is `particle`), an entry of its own in the
/// rail, never a row inside the agent that runs it (Austin, 2026-12-05: "particle should be its own harness ... it
/// should not be categorized as inside of claude"). The id is also the entry's mark (shared/harnessIcons.ts).
/// The mark of the entry that lists the plan's included models, of its chip, its Ask row and its hint: cmux's own,
/// since cmux includes them, whoever serves them (Austin 2026-12-06: "instead of particle's logo, let's use the cmux
/// logo there"). A provider mark id, so no harness of the person's own answers it.
export const INCLUDED_MARK = providerMarkId("cmux");
/// That entry's name, as its tab's tooltip, its account corner and the Ask row say it: cmux, whoever serves the models
/// (Austin 2026-12-06: "it should say cmux when i hover the model picker list"). A product name, never translated.
export const INCLUDED_NAME = "cmux";

export const includedEntryId = (provider: string): string =>
  provider
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-|-$/g, "");

/// An offer's name inside its provider's entry: "GLM 5.3 Flash (Particle)" is "GLM 5.3 Flash" there.
export function includedRowName(offer: Pick<IncludedOffer, "name" | "provider">): string {
  const suffix = ` (${offer.provider})`;
  return offer.name.endsWith(suffix) && offer.name.length > suffix.length
    ? offer.name.slice(0, -suffix.length)
    : offer.name;
}

/// The offer for `model` on `agent`, if the plan includes it.
export function includedOfferFor(
  offers: readonly IncludedOffer[],
  agent: string | undefined,
  model: string | undefined,
): IncludedOffer | undefined {
  return agent && model ? offers.find((offer) => offer.agent === agent && offer.model === model) : undefined;
}

/** Resolve a local hosted pick only when the backend supplied an explicit route mode.
 * An unspecified model takes the first usable non-credit offer. An explicit model may
 * select a prepaid ZDR row, while a stale row is never allowed to fall through. */
export function localInferenceOffer(offers: readonly IncludedOffer[], model?: string): IncludedOffer | undefined {
  return offers.find((offer) => offer.inferenceMode && (model ? offer.model === model : !offer.creditsRequired));
}

/// The picker entry that shows `model` on `agent` as running: the included entry when the plan's offer names it,
/// else the agent's own.
export function includedEntryOf(
  offers: readonly IncludedOffer[],
  agent: string | undefined,
  model: string | undefined,
): string | undefined {
  const offer = includedOfferFor(offers, agent, model);
  return offer ? includedEntryId(offer.provider) : agent;
}

/// What a New Tab's Ask row names for a new Cloud chat (`onCloud`: Cloud v2 is where it starts) whose pick is one of
/// the plan's included models: the model's provider and its mark, as the chip and the picker show it, in place of
/// the agent that runs it. Undefined for any other pick.
export function includedAsk(
  tiers: InferenceTiers | undefined,
  onCloud: boolean,
  agent: string | undefined,
  model: string | undefined,
): { agent: string; mark: string; model: string } | undefined {
  const offers = includedOffers(tiers);
  const offer = onCloud
    ? includedOfferFor(offers, agent, model)
    : isLocalCmuxId(agent)
      ? offers.find((entry) => entry.model === model)
      : undefined;
  return offer ? { agent: INCLUDED_NAME, mark: INCLUDED_MARK, model: includedRowName(offer) } : undefined;
}

/// What a pick in the picker starts: an included entry is a view, so its pick is the agent that runs it with the
/// picked model (the entry's first when the entry alone was picked). Any other pick is itself.
export function includedPick(
  offers: readonly IncludedOffer[],
  entry: string,
  model?: string,
): { harness: string; model?: string; offer?: IncludedOffer } {
  let offer: IncludedOffer | undefined;
  for (let i = 0; i < offers.length; i += 1) {
    const candidate = offers[i]!;
    if (includedEntryId(candidate.provider) !== entry) continue;
    if (model ? candidate.model === model : !candidate.creditsRequired) {
      offer = candidate;
      break;
    }
  }
  if (!offer) return { harness: entry, ...(model ? { model } : {}) };
  return { harness: offer.agent, model: offer.model, offer };
}

/** Revalidate the row after setup or a catalog refresh. Included ZDR and prepaid ZDR share a
 * transport mode, so only the separate credits action can authorize the latter. */
export function resolveInferencePick(
  offer: IncludedOffer | undefined,
  mode?: IncludedOffer["inferenceMode"],
  useCredits?: true,
): IncludedOffer | undefined {
  if (!offer) return;
  if (useCredits) {
    if (mode !== "zdr" || !(offer.prepaidZdr || offer.creditsRequired)) return;
    return { ...offer, tier: "zdr", inferenceMode: "zdr", creditsRequired: true };
  }
  if (offer.creditsRequired || (mode && mode !== offer.inferenceMode)) return;
  return offer;
}

/// The row's second line: the plan covers it, and which data tier it runs in.
export const includedNoteKey = (tier: "zdr" | "retained"): StringKey =>
  tier === "retained" ? "cloudIncluded.noteShared" : "cloudIncluded.noteZdr";

/// Whether picking `offer` must ask first: a shared-data model the person has not agreed to (or whose team has it off).
export function includedNeedsConsent(tiers: InferenceTiers | undefined, offer: IncludedOffer | undefined): boolean {
  return offer?.tier === "retained" && consentView(tiers).show;
}

/** A private thread cannot contribute its history to the shared route, even after a separate account
 * agreement. A switch to a paid ZDR route also needs a new chat when the original choice was free. */
export function needsNewInferenceChat(mode: IncludedOffer["inferenceMode"], offer: IncludedOffer): boolean {
  // Older chats did not save a choice. They may already contain private messages.
  if (mode !== "free" && offer.tier === "retained") return true;
  return !!mode && !!offer.inferenceMode && mode !== offer.inferenceMode;
}

export function expiredZdrChat(
  tiers: InferenceTiers | undefined,
  summary: { harness?: string; inferenceMode?: IncludedOffer["inferenceMode"] } | undefined,
): boolean {
  // A fork using its own login remembers the route to protect its history if it returns to cmux.
  // It does not consume a cmux trial while running on that login.
  return (
    summary?.inferenceMode === "free_zdr" &&
    (isLocalCmuxId(summary.harness) || isCloudV2Chat(summary)) &&
    zdrTrialOf(tiers)?.remaining === 0
  );
}

type PickerModel = {
  id: string;
  name?: string;
  shortName?: string;
  included?: string;
  includedTitle?: string;
  inferenceMode?: IncludedOffer["inferenceMode"];
  creditsRequired?: boolean;
  prepaidZdr?: boolean;
};
/// A row's note: its words, and their long form where the words are short (the tooltip).
export type IncludedNote = string | { text: string; title?: string };
type PickerEntry<M> = {
  id: string;
  name: string;
  models: M[];
  /** Explicit false identifies a custom endpoint with a reserved cmux id. */
  requiresInferenceMode?: boolean;
  mark?: string;
  accountName?: string;
  pickable?: boolean;
  top?: readonly string[];
  topModels?: readonly string[];
};

// A machine may repeat the same hosted id under the launcher, including in an attached chat.
// Hiding only the included row would make it selectable there as an ordinary login model.
export function withoutUnroutedCloudModels<E extends PickerEntry<{ id: string }>>(
  entries: E[],
  tiers: InferenceTiers | undefined,
): E[] {
  const blocked = new Set<string>();
  const routed = new Set<string>();
  for (const row of tiers?.offer ?? []) {
    if (!particleOffer(row)) continue;
    (tiers?.state === "included" && routedMode(row) ? routed : blocked).add(`${row.agent}/${row.model}`);
  }
  return entries.map((entry) => {
    if (!blocked.size && entry.id !== "claude" && entry.id !== CLOUD_V2_HARNESS) return entry;
    const allowed = (id: string) => {
      const key = entry.id === CLOUD_V2_HARNESS ? id : `${entry.id}/${id}`;
      return routed.has(key) || (!reservedCloudModel(key) && !blocked.has(key));
    };
    if (entry.models.every((model) => allowed(model.id))) return entry;
    return {
      ...entry,
      models: entry.models.filter((model) => allowed(model.id)),
      ...(entry.top ? { top: entry.top.filter(allowed) } : {}),
      ...(entry.topModels ? { topModels: entry.topModels.filter(allowed) } : {}),
    };
  });
}

/// The Cloud picker's entries with the plan's included models listed first, under an entry of their provider's own
/// (its name, its mark): that entry leads the rail, and its rows are named as the backend names them, each with its
/// own tier's `note` beside it. The agent that runs them lists none of them. An offer whose agent the picker does not
/// list is left out (the offer is the machine's agent's; nothing starts it otherwise).
export function withIncludedEntries<M extends PickerModel, E extends PickerEntry<M>>(
  entries: readonly E[],
  offers: readonly IncludedOffer[],
  note: (tier: "zdr" | "retained", more?: number, creditsRequired?: boolean) => IncludedNote,
  /// What the entry's account corner names in place of a harness login ("Included with your plan").
  account?: string,
  // The Cloud machine can run these even when this Mac has no local launcher or personal account.
  machineAgents?: ReadonlySet<string>,
): E[] {
  const entryIds = new Set<string>();
  for (let i = 0; i < entries.length; i += 1) entryIds.add(entries[i]!.id);
  const runs: IncludedOffer[] = [];
  for (let i = 0; i < offers.length; i += 1) {
    const offer = offers[i]!;
    if (machineAgents?.has(offer.agent) || entryIds.has(offer.agent)) runs.push(offer);
  }
  if (runs.length === 0) return [...entries];
  const led = new Map<string, E>();
  const ledModels = new Map<string, Map<string, M>>();
  const ownByAgent = new Map<string, Set<string>>();
  for (let i = 0; i < runs.length; i += 1) {
    const offer = runs[i]!;
    let agentModels = ownByAgent.get(offer.agent);
    if (!agentModels) {
      agentModels = new Set<string>();
      ownByAgent.set(offer.agent, agentModels);
    }
    agentModels.add(offer.model);
    const id = includedEntryId(offer.provider);
    const name = includedRowName(offer);
    const said = note(offer.tier, offer.more, offer.creditsRequired);
    // The row's levels are the offer's (the picker's Reasoning column reads a row's `efforts` and `defaultEffort`).
    const levels = offer.efforts?.length ? { efforts: offer.efforts, defaultEffort: offer.defaultEffort } : {};
    const row = {
      id: offer.model,
      name,
      shortName: name,
      included: typeof said === "string" ? said : said.text,
      ...(typeof said !== "string" && said.title ? { includedTitle: said.title } : {}),
      ...(offer.inferenceMode ? { inferenceMode: offer.inferenceMode } : {}),
      ...(offer.creditsRequired ? { creditsRequired: true } : {}),
      ...(offer.prepaidZdr ? { prepaidZdr: true } : {}),
      ...levels,
    } as unknown as M;
    let modelMap = ledModels.get(id);
    if (!modelMap) {
      modelMap = new Map<string, M>();
      ledModels.set(id, modelMap);
      led.set(id, {
        id,
        name: INCLUDED_NAME,
        mark: INCLUDED_MARK,
        ...(account ? { accountName: account } : {}),
        pickable: true,
        models: [],
      } as unknown as E);
    }
    // Preserve exact replacement-at-end ordering of `[...models.filter(m => m.id !== offer.model), row]`.
    modelMap.delete(offer.model);
    modelMap.set(offer.model, row);
  }
  const out: E[] = [];
  for (const [id, entry] of led) {
    out.push({ ...entry, models: [...ledModels.get(id)!.values()] });
  }
  for (let i = 0; i < entries.length; i += 1) {
    const entry = entries[i]!;
    if (led.has(entry.id)) continue;
    const own = ownByAgent.get(entry.id);
    if (!own || !entry.models.some((model) => own.has(model.id))) {
      out.push(entry);
      continue;
    }
    out.push({
      ...entry,
      models: entry.models.filter((model) => !own.has(model.id)),
      ...(entry.top ? { top: entry.top.filter((id) => !own.has(id)) } : {}),
      ...(entry.topModels ? { topModels: entry.topModels.filter((id) => !own.has(id)) } : {}),
    });
  }
  return out;
}

/// A started Cloud chat's picker: what a new Cloud chat lists (`fresh`, withIncludedEntries), with the chat's own
/// entry (`own`, the bridge's, with the models its thread can run) standing where its agent's would. A chat on one
/// of the plan's included models (`agent`/`model` name an offer) is that provider's: its own entry takes the
/// provider's name and mark and keeps only the included models its thread lists, and the agent that runs it is
/// listed like any other. Every other entry's pick opens a new Cloud chat (ComposerPickers `cloudSwitch`).
export function withCloudSwitchEntries<M extends PickerModel, E extends PickerEntry<M>>(
  own: readonly E[],
  fresh: readonly E[],
  offers: readonly IncludedOffer[],
  agent: string | undefined,
  model: string | undefined,
  /// Each included row's data tier note, as a new chat's picker says it (withIncludedEntries).
  note?: (tier: "zdr" | "retained", more?: number, creditsRequired?: boolean) => IncludedNote,
): E[] {
  const offer = includedOfferFor(offers, agent, model);
  const stands = offer ? includedEntryId(offer.provider) : agent;
  let offerByRowId: Map<string, IncludedOffer> | undefined;
  if (offer) {
    offerByRowId = new Map<string, IncludedOffer>();
    for (let i = 0; i < offers.length; i += 1) {
      const listed = offers[i]!;
      if (listed.agent === agent) {
        const rowId = `${listed.agent}/${listed.model}`;
        if (!offerByRowId.has(rowId)) offerByRowId.set(rowId, listed);
      }
    }
  }
  const lead = offer
    ? own.map((entry) => ({
        ...entry,
        name: INCLUDED_NAME,
        mark: INCLUDED_MARK,
        // The thread's list names each model as it was named when the list was read. The offer is the backend's
        // word now, so a row takes its name and its data tier from there: the chip and the list then agree, and a
        // person in shared-data mode sees it on every row.
        models: entry.models.flatMap((row) => {
          const listed = offerByRowId!.get(row.id);
          if (!listed) return [];
          const name = includedRowName(listed);
          const said = note?.(listed.tier, listed.more, listed.creditsRequired);
          return [
            {
              ...row,
              name,
              shortName: name,
              ...(said ? { included: typeof said === "string" ? said : said.text } : {}),
              ...(said && typeof said !== "string" && said.title ? { includedTitle: said.title } : {}),
              ...(listed.inferenceMode ? { inferenceMode: listed.inferenceMode } : {}),
              ...(listed.creditsRequired ? { creditsRequired: true } : {}),
              ...(listed.prepaidZdr ? { prepaidZdr: true } : {}),
            } as M,
          ];
        }),
      }))
    : (() => {
        // A chat on the person's own login keeps its agent's own models: the included ones are another entry's (a
        // thread started on a login is pinned to it, so it cannot move to them in place).
        const offerIds = new Set<string>();
        for (let i = 0; i < offers.length; i += 1) {
          const listed = offers[i]!;
          offerIds.add(`${listed.agent}/${listed.model}`);
        }
        return own.map((entry) => ({
          ...entry,
          models: entry.models.filter((row) => !offerIds.has(row.id)),
        }));
      })();
  if (!stands || !fresh.some((entry) => entry.id === stands)) return [...lead, ...fresh];
  return fresh.flatMap((entry) => (entry.id === stands ? lead : [entry]));
}

/// The ids the "cmux models" endpoint takes when a person adds it (Settings > Agents > Add > Endpoint, the cmux
/// Models preset: its name's slug), built-in auto-discovery adds it, or a person names it cmux.
const LOCAL_CMUX_IDS: ReadonlySet<string> = new Set(["cmux-models", "cmux"]);

/// The id of the built-in one (acpmux `config/discover.rs` CMUX_MODELS_PROFILE).
const BUILT_IN_CMUX_ID = "cmux";

export const isLocalCmuxId = (id: string | undefined): boolean => !!id && LOCAL_CMUX_IDS.has(id);

/// This Mac's picker: the person's "cmux models" endpoint (cmux's own hosted models, signed by their cmux
/// account) reads as the cmux entry a Cloud picker has, under the same name and mark, and keeps its own id, so a
/// pick starts it as any other agent of this Mac. Where it stands in the rail is `familyTabs`' (under Antigravity,
/// over OpenCode). When `offers` are given, matching rows take the backend's friendly names, reasoning levels and
/// included tier notes; a built-in entry with no static models of its own is filled from `offers` (and omitted
/// when `offers` is empty, keeping deployments without included models clean).
export function withLocalCmuxEntry<
  E extends {
    id: string;
    name: string;
    endpoint?: true;
    requiresInferenceMode?: boolean;
    models?: readonly PickerModel[];
  },
>(
  entries: readonly E[],
  account?: string,
  offers?: readonly IncludedOffer[],
  note?: (tier: "zdr" | "retained", more?: number, creditsRequired?: boolean) => IncludedNote,
): E[] {
  let byModel: Map<string, IncludedOffer> | undefined;
  const offerByModel = (model: string): IncludedOffer | undefined => {
    if (!offers) return undefined;
    if (byModel === undefined) {
      byModel = new Map<string, IncludedOffer>();
      for (let i = 0; i < offers.length; i += 1) {
        const offer = offers[i]!;
        if (offer.inferenceMode && !byModel.has(offer.model)) byModel.set(offer.model, offer);
      }
    }
    return byModel.get(model);
  };
  const offerRow = (offer: IncludedOffer): PickerModel => {
    const name = includedRowName(offer);
    const said = note?.(offer.tier, offer.more, offer.creditsRequired);
    const levels = offer.efforts?.length ? { efforts: offer.efforts, defaultEffort: offer.defaultEffort } : {};
    return {
      id: offer.model,
      name,
      shortName: name,
      ...(said
        ? {
            included: typeof said === "string" ? said : said.text,
            ...(typeof said !== "string" && said.title ? { includedTitle: said.title } : {}),
          }
        : {}),
      ...(offer.inferenceMode ? { inferenceMode: offer.inferenceMode } : {}),
      ...(offer.creditsRequired ? { creditsRequired: true } : {}),
      ...(offer.prepaidZdr ? { prepaidZdr: true } : {}),
      ...levels,
    } as PickerModel;
  };
  return entries.flatMap((entry) => {
    if (!entry.endpoint || !LOCAL_CMUX_IDS.has(entry.id) || entry.requiresInferenceMode === false) return [entry];
    // cmux's own hosted models ride on included inference: none while its release flag is off.
    if (!releaseFlagOn("particleInferenceRelease")) return [];
    // The built-in one (acpmux `add_cmux_models`, id `cmux`, on every Mac with Claude Code) shows only while the
    // backend offers models to this person: signed out, or where nothing is offered, a pick could only be refused.
    if (entry.id === BUILT_IN_CMUX_ID && !offers?.length) return [];
    const base = {
      ...entry,
      name: INCLUDED_NAME,
      mark: INCLUDED_MARK,
      ...(account ? { accountName: account } : {}),
    };
    if (!offers) return [base];
    // Local launch needs a pinned route. A legacy offer's tier cannot establish
    // what to bill or retain. Custom endpoints have already opted out above.
    const usableOffers = offers.filter((offer) => offer.inferenceMode !== undefined);
    if (usableOffers.length === 0) return [];
    const existing = entry.models ?? [];
    // Discovery can only seed a static model. The built-in endpoint runs exactly the account's live list,
    // in rank order, including models added since this version shipped. Keep manual endpoints' own rows.
    if (entry.id === BUILT_IN_CMUX_ID) {
      const existingById = new Map<string, PickerModel>();
      for (const row of existing) {
        if (!existingById.has(row.id)) existingById.set(row.id, row);
      }
      const models = usableOffers.map((offer) => ({
        ...existingById.get(offer.model),
        ...offerRow(offer),
      }));
      return [{ ...base, models }];
    }
    if (existing.length === 0) {
      return [{ ...base, models: usableOffers.map(offerRow) }];
    }
    const models: PickerModel[] = [];
    for (const row of existing) {
      const offer = offerByModel(row.id);
      if (!offer) continue;
      const enriched = offerRow(offer);
      models.push({
        ...row,
        name: enriched.name,
        shortName: enriched.shortName,
        ...(enriched.included ? { included: enriched.included } : {}),
        ...(enriched.includedTitle ? { includedTitle: enriched.includedTitle } : {}),
        ...(enriched.inferenceMode ? { inferenceMode: enriched.inferenceMode } : {}),
        ...(enriched.creditsRequired ? { creditsRequired: true } : {}),
        ...(enriched.prepaidZdr ? { prepaidZdr: true } : {}),
        ...(offer.efforts?.length ? { efforts: offer.efforts, defaultEffort: offer.defaultEffort } : {}),
      });
    }
    return models.length ? [{ ...base, models }] : [];
  });
}

/// The plan's included model leads whatever order the rest took (Austin, 2026-12-05: "particle harness is up at the
/// top for the ones that are set up if users select cloud machines").
export function includedFirst<T extends { included?: string }>(shown: readonly T[], more: readonly T[]) {
  const led: T[] = [];
  const restShown: T[] = [];
  const restMore: T[] = [];
  for (let i = 0; i < shown.length; i += 1) {
    const choice = shown[i]!;
    if (choice.included) led.push(choice);
    else restShown.push(choice);
  }
  for (let i = 0; i < more.length; i += 1) {
    const choice = more[i]!;
    if (choice.included) led.push(choice);
    else restMore.push(choice);
  }
  if (led.length === 0) return { shown: restShown, more: restMore };
  return {
    shown: [...led, ...restShown],
    more: restMore,
  };
}

/// Whether the included model is what a new Cloud chat starts on: the backend's default (`preselect`) for everyone
/// it is offered to, with or without a model login of their own (Austin 2026-12-06: "we should put particle as the
/// top as the first default model when people are using cloud stuff"). Only the person's own Cloud pick comes
/// before it: `picked` is the pick made on this page, else Cloud's remembered one (cloudAgentPick.ts). What This
/// Mac last used is neither, so it never holds the default back.
export function includedIsDefault(
  offer: IncludedOffer | undefined,
  picked: { harness: string; model?: string } | undefined,
): boolean {
  return !!offer?.preselect && !offer.creditsRequired && !picked;
}

/// The bridge, as the pane reaches it (App.tsx gives it; a test gives a fake). `ask` sets `cloud_inference` to
/// `value` on a session nobody sees and answers the bridge's whole reply; `pressed` is a ticket taken at a press.
export type InferenceBridge = {
  ask(value: string, pressed?: string): Promise<unknown>;
  ticket(value: string): Promise<string | undefined>;
};

export type ConsentAsk = {
  tiers: InferenceTiers;
  /// The agreement is recorded.
  onAgreed?(tiers: InferenceTiers | undefined): void;
  /// "Not now", Escape or a press outside.
  onClosed?(): void;
};

type PinnedInference = Pick<IncludedOffer, "agent" | "model" | "inferenceMode"> & { handed?: true };

export type InferenceDraftTarget = {
  place: "local" | "cloud";
  agent: string;
  model: string;
};

export class CloudInferenceStore {
  private tiers: InferenceTiers | undefined;
  // The press fixes the chosen privacy and billing mode until the launcher receives it. Another pane
  // agreeing to sharing, or a trial ending between pick and first Send, must not change that choice.
  private picks: Partial<Record<"local" | "cloud", PinnedInference>> = {};
  pin(offer: IncludedOffer, place: "local" | "cloud") {
    this.picks[place] = offer;
    this.changed();
  }
  // Transfer only the choice just pinned for this exact model. Looking up the catalog here could
  // substitute a dual-route model's shared-data default for an explicit prepaid ZDR action.
  takeCloudHandoffMode(agent: string, model: string | undefined): IncludedOffer["inferenceMode"] {
    const pick = this.picks.cloud;
    if (!pick || pick.handed || pick.agent !== agent || pick.model !== model) return;
    delete this.picks.cloud;
    this.changed();
    return pick.inferenceMode;
  }
  pinHandedCloudMode(agent: string, model: string, inferenceMode: NonNullable<IncludedOffer["inferenceMode"]>) {
    this.picks.cloud = { agent, model, inferenceMode, handed: true };
    this.changed();
  }
  clearHandedCloudMode() {
    if (this.picks.cloud?.handed) {
      delete this.picks.cloud;
      this.changed();
    }
  }
  /** A pooled webview can be adopted by a different tab without being reloaded. A remembered
   * model id may match the old tab's pick, but that tab's billing choice is never a default. */
  clearDraftModes(keepHandoff = false) {
    const cloud = this.picks.cloud;
    this.picks = keepHandoff && cloud?.handed ? { cloud } : {};
    this.changed();
  }
  /** The exact unsent route selected for a picker target. Catalog metadata is never consulted here. */
  draftModeFor(target: InferenceDraftTarget | undefined): IncludedOffer["inferenceMode"] {
    if (!releaseFlagOn("particleInferenceRelease") || !target) return;
    const pick = this.picks[target.place];
    return pick && !pick.handed && pick.agent === target.agent && pick.model === target.model
      ? pick.inferenceMode
      : undefined;
  }
  modeFor(place: "local" | "cloud", model: string | undefined): IncludedOffer["inferenceMode"] {
    if (!releaseFlagOn("particleInferenceRelease")) return;
    const matches = (offer: PinnedInference) =>
      (place === "local" ? offer.model : offer.agent + "/" + offer.model) === model;
    const picked = this.picks[place];
    // A local launch can omit its default model. A previous paid choice is valid only for the
    // exact model the person selected, never for an unspecified new launch.
    if (picked && (matches(picked) || (!model && place === "local" && picked.inferenceMode !== "zdr")))
      return picked.inferenceMode;
    if (!model || !this.known()) return;
    const offer = includedOffers(this.get()).find(matches);
    // A credit-only row is visible for an explicit paid action, but its mode must never be inferred
    // from a model id. Only `pin` from that action may authorize ZDR.
    return offer?.creditsRequired ? undefined : offer?.inferenceMode;
  }
  // Remembered models and forks can reach transport without opening the picker. An unqualified
  // request would let a legacy Cloud server choose the route, including for a credit-only model.
  modeForRequest(place: "local" | "cloud", model: string | undefined): IncludedOffer["inferenceMode"] {
    const mode = this.modeFor(place, model);
    if (
      !mode &&
      model &&
      (reservedCloudModel(place === "cloud" ? model : "claude/" + model) ||
        this.tiers?.offer?.some(
          (row) => particleOffer(row) && (place === "cloud" ? `${row.agent}/${row.model}` : row.model) === model,
        ))
    )
      throw new Error(translate("turn.failure.modelAccess"));
    return mode;
  }
  private asked: ConsentAsk | undefined;
  private bridge: InferenceBridge | undefined;
  private reading: Promise<InferenceTiers | undefined> | undefined;
  private failures = 0;
  /** Changes only when the host changes account or team. `revision` also changes for every fresh answer. */
  private accountGeneration = 0;
  private tickets = new Map<string, number>();
  private invalidatedTickets = new Set<string>();
  private readonly listeners = new Set<() => void>();

  /**
   * A Cloud account or team can change without replacing this pooled page. Draft inference choices,
   * consent and status are account-owned, so invalidate them before asking the new account for its offers.
   * In-flight bridge reads cannot be cancelled, but `revision` makes their answers stale and prevents them
   * from restoring the previous account's paid route.
   */
  followAccountChange(target: EventTarget, reread = false): () => void {
    const changed = () => {
      this.settingsReturn?.cancel();
      this.accountGeneration += 1;
      this.revision += 1;
      this.reading = undefined;
      this.asking = undefined;
      this.picks = {};
      for (const ticket of this.tickets.keys()) this.invalidatedTickets.add(ticket);
      this.tickets.clear();
      this.tiers = undefined;
      this.heardAt = undefined;
      this.failures = 0;
      this.asked = undefined;
      if (this.kept) keepLast(undefined);
      this.changed();
      // cloudMachines also handles this event and may hear the replacement offer. Queue our own
      // read after every listener has invalidated its state, so an old answer can never win the race.
      if (reread) queueMicrotask(() => void this.refresh(true));
    };
    target.addEventListener(CLOUD_TEAM_CHANGE_EVENT, changed);
    return () => target.removeEventListener(CLOUD_TEAM_CHANGE_EVENT, changed);
  }

  readonly subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    // A live release flag change reaches every reader of the store (`get` and `consent` read it).
    const unflag = subscribeExperimentSwitches(listener);
    return () => {
      unflag();
      this.listeners.delete(listener);
    };
  };
  /// Nothing while included inference (Particle) is off by release flag, even an answer heard before it turned off.
  readonly get = () => (releaseFlagOn("particleInferenceRelease") ? this.tiers : undefined);
  readonly consent = () => (releaseFlagOn("particleInferenceRelease") ? this.asked : undefined);

  private changed() {
    for (const listener of Array.from(this.listeners)) listener();
  }
  connect(bridge: InferenceBridge | undefined) {
    this.settingsReturn?.cancel();
    this.bridge = bridge;
    this.follow(bridge !== undefined && this.kept);
  }
  // Settings and a chat may have separate storage origins. Only the pane that opened Settings
  // needs a fresh status on return. Keep no draft, click or consent callback across the handoff.
  private settingsReturn?: { read(): void; cancel(): void };
  beginSettingsConsent(): boolean {
    if (this.settingsReturn) {
      // Some hosts leave the pane visible and focused. The next press is also a return signal.
      this.settingsReturn.read();
      return false;
    }
    if (!this.bridge) return true;
    const win = window;
    const doc = win.document;
    let checking = false;
    const cancel = () => {
      win.removeEventListener("focus", read);
      doc.removeEventListener("visibilitychange", read);
      if (this.settingsReturn?.read === read) this.settingsReturn = undefined;
    };
    const read = () => {
      if (checking || doc.hidden) return;
      checking = true;
      // A read started before the handoff cannot answer for a decision made in Settings.
      this.revision++;
      this.reading = undefined;
      void this.refresh(true).finally(cancel);
    };
    this.settingsReturn = { read, cancel };
    win.addEventListener("focus", read);
    doc.addEventListener("visibilitychange", read);
    return true;
  }
  /// While a chat page is connected: another page of the app heard a newer answer (Settings turned shared-data
  /// mode on or off, another chat asked), and this page takes it as it is written (cloudIncludedKept.ts).
  private unfollow: (() => void) | undefined;
  private follow(on: boolean) {
    this.unfollow?.();
    this.unfollow = undefined;
    if (!on || typeof globalThis.addEventListener !== "function") return;
    const written = () => {
      const tiers = lastKept();
      if (!tiers || sameJson(tiers, this.tiers)) return;
      this.tiers = tiers;
      this.revision++;
      this.heardAt = Date.now();
      this.changed();
    };
    this.unfollow = subscribeSharedInferenceStorage(written);
  }
  /// Takes the status from a bridge answer or `_meta`; true when it carried one.
  hear(answer: unknown): boolean {
    const tiers = cloudInferenceOf(answer);
    if (!tiers) return false;
    this.tiers = tiers;
    this.revision++;
    this.heardAt = Date.now();
    if (this.kept) keepLast(tiers);
    this.changed();
    return true;
  }
  // A late status read must not undo a newer reply, especially consent or revocation.
  private revision = 0;
  private heardAt: number | undefined;
  /// Whether the answer held is one the backend gave while this page was open (heard here, or by another page of
  /// the app meanwhile), never the first guess kept from an earlier page. What the page says about the data tier
  /// (the zero data retention hint, the chip's shared-data tag) waits for it: a guess may be of a mode the person
  /// has since changed (2026-12-06: a chat said zero data retention was on after it had been turned off).
  readonly known = () => this.heardAt !== undefined;
  /// Asks again when the answer held is older than `ms` (or a guess): on a press in the chips row, so a mode
  /// changed in Settings or another window shows at the next look at the picker.
  refreshIfOlder(ms: number): Promise<InferenceTiers | undefined> {
    if (this.heardAt !== undefined && Date.now() - this.heardAt < ms) return Promise.resolve(this.tiers);
    return this.refresh(true);
  }
  /// Starts from the answer the last page of this launch heard and keeps each new one for the next, so a new
  /// page knows the included models as it opens: its chip draws the default at once instead of the agent This
  /// Mac last used and then switching. It is a first guess only: every read replaces it, and the backend decides
  /// each start whatever the page drew.
  keepAcrossPages(): this {
    this.kept = true;
    this.tiers ??= lastKept();
    return this;
  }
  private kept = false;
  /// Asks the bridge for the status. The host lets the ask through on a press (Cloud picked, the picker opened, a
  /// card's button); with none it is refused and the store keeps what it had.
  /// An ask that failed twice running (a bridge that does not know the option) is not made again by itself:
  /// each ask is a session of the bridge's. `force`: the person asked (a button), so it is always made.
  refresh(force = false): Promise<InferenceTiers | undefined> {
    const bridge = this.bridge;
    if (!bridge || (!force && this.failures >= 2)) return Promise.resolve(this.tiers);
    const revision = this.revision;
    if (this.reading) return this.reading;
    let reading: Promise<InferenceTiers | undefined>;
    reading = bridge
      .ask("status")
      .then(
        (answer) => {
          if (revision === this.revision && bridge === this.bridge)
            this.failures = this.hear(answer) ? 0 : this.failures + 1;
        },
        () => {
          this.failures += 1;
        },
      )
      .then(() => {
        if (this.reading === reading) this.reading = undefined;
        return this.tiers;
      });
    this.reading = reading;
    return reading;
  }
  /// The consent sheet's port: tickets at the press, the option set on a session nobody sees, the new status kept.
  port(): ConsentPort {
    return {
      ticket: async (_configId, value) => {
        const bridge = this.bridge;
        const generation = this.accountGeneration;
        if (!bridge) return undefined;
        const ticket = await bridge.ticket(value);
        if (typeof ticket !== "string" || generation !== this.accountGeneration || bridge !== this.bridge)
          return undefined;
        this.invalidatedTickets.delete(ticket);
        this.tickets.set(ticket, generation);
        return ticket;
      },
      set: async (_configId, value, to) => {
        // l10n-allow: never shown (the sheet says its own words).
        const bridge = this.bridge;
        const generation = this.accountGeneration;
        if (!bridge) throw new Error("no bridge");
        if (this.invalidatedTickets.has(to.ticket)) throw new Error("stale account");
        const ticketGeneration = this.tickets.get(to.ticket);
        if (ticketGeneration !== undefined && ticketGeneration !== generation) throw new Error("stale account");
        const answer = await bridge.ask(value, to.ticket);
        if (generation !== this.accountGeneration || bridge !== this.bridge) throw new Error("stale account");
        this.tickets.delete(to.ticket);
        const inference = cloudInferenceOf(answer);
        if (!inference?.retention?.active) throw new Error(""); // l10n-allow: the dialog shows its own error.
        this.hear(answer);
        return { inference };
      },
    };
  }
  /// Opens the consent sheet. Answers "shown", "agreed" (nothing to ask: `onAgreed` ran) or "unavailable" (the mode
  /// is not offered: nothing shows). "unknown": the backend's answer could not be read (no press to ask with):
  /// nothing shows, and the caller keeps a button whose press asks again.
  ///
  /// When the store already holds an answer that needs the person's agreement (always so where a button offered
  /// it: the composer's hint, a picker row) the sheet shows at once, on the same press, and the fresh read runs
  /// behind it (Austin 2026-12-06, on "See how": "i have to click it a few times and wait for the modal to
  /// appear"; the read is a round trip on a session of the bridge's, seconds long). That read still decides: an
  /// agreement made elsewhere (Settings, another window) closes the sheet as agreed, a mode no longer offered
  /// closes it, and a changed answer (the team's switch) redraws it. Only with nothing known is the read awaited,
  /// and presses during it share that one read: one sheet, never two.
  ///
  /// The status read takes no ticket, so it spends nothing the sheet's own buttons need: "Agree and use" takes its
  /// ticket at its own press (`port`).
  askConsent(ask: Omit<ConsentAsk, "tiers"> = {}): Promise<"shown" | "agreed" | "unavailable" | "unknown"> {
    // Included inference off by release flag: there is nothing to agree to.
    if (!releaseFlagOn("particleInferenceRelease")) return Promise.resolve("unavailable");
    const known = this.tiers;
    if (known && consentView(known).show) {
      if (!this.asked) {
        this.asked = { ...ask, tiers: known };
        this.changed();
      }
      const shown = this.asked;
      void this.refresh(true).then((fresh) => this.settleAsked(shown, fresh));
      return Promise.resolve("shown");
    }
    if (this.asking) return this.asking;
    const accountGeneration = this.accountGeneration;
    let asking: Promise<"shown" | "agreed" | "unavailable" | "unknown">;
    asking = this.refresh(true)
      .then((fresh) => {
        if (accountGeneration !== this.accountGeneration) return "unknown" as const;
        const tiers = fresh ?? this.tiers;
        if (!tiers) return "unknown" as const;
        const view = consentView(tiers);
        if (!view.show) {
          if (view.reason === "agreed") ask.onAgreed?.(tiers);
          return view.reason;
        }
        if (!this.asked) {
          this.asked = { ...ask, tiers };
          this.changed();
        }
        return "shown" as const;
      })
      .finally(() => {
        if (this.asking === asking) this.asking = undefined;
      });
    this.asking = asking;
    return asking;
  }
  /// One read for every press made while nothing was known.
  private asking: Promise<"shown" | "agreed" | "unavailable" | "unknown"> | undefined;
  /// The fresh read behind a sheet shown from what was known: it closes a sheet with nothing left to ask and
  /// redraws one whose answer changed. A sheet the person already answered (or another ask's) is left alone.
  private settleAsked(shown: ConsentAsk, fresh: InferenceTiers | undefined) {
    if (this.asked !== shown || !fresh) return;
    const view = consentView(fresh);
    if (!view.show) {
      if (view.reason === "agreed") this.closeConsent({ tiers: fresh });
      else this.closeConsent();
      return;
    }
    if (sameJson(fresh, shown.tiers)) return;
    this.asked = { ...shown, tiers: fresh };
    this.changed();
  }
  /// What the start card's consent does with the answer (App.tsx gives it while the card shows): the card's own
  /// Review button and the app's first ask both go through `reviewForStart`.
  private startHandlers: (Omit<ConsentAsk, "tiers"> & { onUnavailable?(): void }) | undefined;
  setStartHandlers(handlers: (Omit<ConsentAsk, "tiers"> & { onUnavailable?(): void }) | undefined) {
    this.startHandlers = handlers;
  }
  async reviewForStart(): Promise<"shown" | "agreed" | "unavailable" | "unknown"> {
    const handlers = this.startHandlers;
    const outcome = await this.askConsent(handlers ?? {});
    if (outcome === "unavailable") handlers?.onUnavailable?.();
    return outcome;
  }
  /// The sheet closed: by its "Not now" (`agreed` undefined) or with the agreement recorded.
  closeConsent(agreed?: { tiers: InferenceTiers | undefined }) {
    const asked = this.asked;
    if (!asked) return;
    this.asked = undefined;
    this.changed();
    if (agreed) asked.onAgreed?.(agreed.tiers ?? this.tiers);
    else asked.onClosed?.();
  }
  /// Turns shared-data mode off at once, on the person's press (the ticket is taken before anything is awaited).
  async revoke(): Promise<InferenceTiers | undefined> {
    const bridge = this.bridge;
    const accountGeneration = this.accountGeneration;
    // l10n-allow: never shown.
    if (!bridge) throw new Error("no bridge");
    const ticket = await bridge.ticket("revoke");
    if (accountGeneration !== this.accountGeneration || bridge !== this.bridge) throw new Error("stale account");
    const answer = await bridge.ask("revoke", ticket);
    if (accountGeneration !== this.accountGeneration || bridge !== this.bridge) throw new Error("stale account");
    this.hear(answer);
    return this.tiers;
  }
  /// A team admin's switch: the mode on or off for the whole team.
  async team(on: boolean): Promise<InferenceTiers | undefined> {
    const bridge = this.bridge;
    const accountGeneration = this.accountGeneration;
    // l10n-allow: never shown.
    if (!bridge) throw new Error("no bridge");
    const value = on ? "team:on" : "team:off";
    const ticket = await bridge.ticket(value);
    if (accountGeneration !== this.accountGeneration || bridge !== this.bridge) throw new Error("stale account");
    const answer = await bridge.ask(value, ticket);
    if (accountGeneration !== this.accountGeneration || bridge !== this.bridge) throw new Error("stale account");
    this.hear(answer);
    return this.tiers;
  }
  /// Ask for the selected pack type explicitly. If the bridge cannot sell it, the card opens Billing.
  async checkout(kind: "inference" | "machine_minutes"): Promise<string> {
    // l10n-allow: never shown. Nothing is sold while pricing is off by release flag.
    if (!releaseFlagOn("pricingRelease")) throw new Error("no checkout");
    const bridge = this.bridge;
    // l10n-allow: never shown (the card says its own words).
    if (!bridge) throw new Error("no bridge");
    const accountGeneration = this.accountGeneration;
    // Older bridges interpret every selector except an explicit pack ID as a model purchase.
    const pack = kind === "machine_minutes" ? "pack_minutes_10" : "pack_10";
    const answer = record(await bridge.ask(`checkout:${pack}`));
    if (accountGeneration !== this.accountGeneration || bridge !== this.bridge) throw new Error("stale account");
    const cloud = record((record(answer?._meta) ?? answer)?.["cmux.cloud"]);
    const url = record(cloud?.checkout)?.url;
    // Only a web page over TLS is ever handed to the host to open.
    // l10n-allow: never shown.
    if (typeof url !== "string" || !/^https:\/\//i.test(url)) throw new Error("no checkout");
    return url;
  }
  resetForTests() {
    this.settingsReturn?.cancel();
    this.accountGeneration += 1;
    this.revision += 1;
    this.follow(false);
    this.tiers = undefined;
    this.picks = {};
    this.heardAt = undefined;
    this.asked = undefined;
    this.bridge = undefined;
    this.reading = undefined;
    this.asking = undefined;
    this.failures = 0;
    this.tickets.clear();
    this.invalidatedTickets.clear();
    this.startHandlers = undefined;
    if (this.kept) keepLast(undefined);
    this.changed();
  }
}

const inferenceStorageFollowers = new Set<() => void>();

function onSharedInferenceStorage(event: Event): void {
  const { key, newValue } = event as StorageEvent;
  if (key !== CLOUD_INCLUDED_KEPT_KEY || newValue === null) return;
  for (const follower of inferenceStorageFollowers) follower();
}

function subscribeSharedInferenceStorage(follower: () => void): () => void {
  if (inferenceStorageFollowers.size === 0 && typeof globalThis.addEventListener === "function") {
    globalThis.addEventListener("storage", onSharedInferenceStorage);
  }
  inferenceStorageFollowers.add(follower);
  return () => {
    if (!inferenceStorageFollowers.delete(follower)) return;
    if (inferenceStorageFollowers.size === 0 && typeof globalThis.removeEventListener === "function") {
      globalThis.removeEventListener("storage", onSharedInferenceStorage);
    }
  };
}

let cachedLastKept: { raw: string; parsed: unknown } | undefined;

function lastKept(): InferenceTiers | undefined {
  try {
    const raw = keptCloudIncluded();
    if (raw === null) return undefined;
    let parsed: unknown;
    if (cachedLastKept && cachedLastKept.raw === raw) {
      parsed = cachedLastKept.parsed;
    } else {
      parsed = JSON.parse(raw);
      cachedLastKept = { raw, parsed };
    }
    return cloudInferenceOf({ "cmux.cloud": { inference: parsed } });
  } catch {
    return undefined;
  }
}
const keepLast = keepCloudIncluded;

/// The page's one store.
export const cloudInference = new CloudInferenceStore().keepAcrossPages();
if (typeof window !== "undefined") cloudInference.followAccountChange(window, true);
export { CLOUD_INFERENCE_OPTION };

/// Whether the page's answer is the backend's own while it was open (`CloudInferenceStore.known`).
export function useCloudInferenceKnown(store: CloudInferenceStore = cloudInference): boolean {
  return useSyncExternalStore(store.subscribe, store.known, store.known);
}
export function useCloudInference(store: CloudInferenceStore = cloudInference): InferenceTiers | undefined {
  return useSyncExternalStore(store.subscribe, store.get, store.get);
}
export function useInferenceConsentAsk(store: CloudInferenceStore = cloudInference): ConsentAsk | undefined {
  return useSyncExternalStore(store.subscribe, store.consent, store.consent);
}

export function useCloudInferenceDraft(
  target: InferenceDraftTarget | undefined,
  store: CloudInferenceStore = cloudInference,
): IncludedOffer["inferenceMode"] {
  return useSyncExternalStore(
    store.subscribe,
    () => store.draftModeFor(target),
    () => store.draftModeFor(target),
  );
}
