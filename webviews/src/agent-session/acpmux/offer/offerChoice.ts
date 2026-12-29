// A suggested task's Options (SuggestedTasks.tsx): where and how its new chat starts, as Claude
// desktop's suggested-session card has it (Environment, the folder, Worktree, Model, Effort,
// Permissions). Environment and the folder are where it runs. Model, Effort and Permissions list
// this chat's agent's choices and start at "Default", the new chat's own; only what the person
// picks rides on Start (`chat.offer.start`, direct.ts `startOffer`). An Effort or Permissions pick
// is a grant, so it carries a gesture ticket bound to that exact pick (`transport.gesture`), and a
// pick the new chat cannot take stops the start before its prompt. Leo, 2026-11-05, on that card: "I want to be able
// to, like, recommend Claude to be able to do that as well. in our cmux-next app. and have it be
// rendered."
import { createContext, useContext } from "react";
import type { AcpmuxSnapshot, AcpmuxSessionOffer } from "../model";
import { resolvedModel } from "../defaultChoice";
import { isEffortOption } from "../heldOptions";
import { modelLabel, sessionModels } from "../modelCatalog";

type Summary = AcpmuxSnapshot["summary"];
type Catalog = AcpmuxSnapshot["catalog"];

/// What a task's Start carries: the worktree switch, and the agent, model, effort and permission
/// mode picked in Options (or inherited from the suggesting chat / offer).
export type OfferChoice = {
  worktree: boolean;
  harness?: string;
  model?: string;
  effort?: { configId: string; value: string };
  mode?: string;
};

type Choice = { value: string; name: string; disabled?: boolean };

/// One pickable agent from the catalog, with its models for the Options popover.
export type OfferHarness = {
  value: string;
  name: string;
  disabled?: boolean;
  models: Choice[];
};

/// This chat's machine, agent and active model, and the choices its agent (and catalog) offer,
/// which a task's Options list.
export type OfferDefaults = {
  /// The machine the chat runs on: unset for this computer.
  machine?: string;
  harness?: string;
  /// The suggesting chat's active model id (resolved when the session runs on "default").
  model?: string;
  /// Pickable agents in the catalog so the user can switch agent in Options.
  harnesses?: OfferHarness[];
  /// A model acpmux will not run is listed, disabled.
  models: Choice[];
  effort?: { configId: string; options: Choice[] };
  modes: Choice[];
};

/// The shown chat's defaults (App.tsx provides them around the transcript); unset outside a chat.
export const OfferDefaultsContext = createContext<OfferDefaults | undefined>(undefined);

export function useOfferDefaults(): OfferDefaults | undefined {
  return useContext(OfferDefaultsContext);
}

function isNonDefaultModelString(value: unknown): value is string {
  return typeof value === "string" && value.length > 0 && !(value.length === 7 && value.toLowerCase() === "default");
}

/// The active model id of `summary` (e.g. `gemini-4-neon`), resolved past literal `"default"`.
export function activeOfferModel(
  summary: Pick<NonNullable<Summary>, "model" | "confirmedModel" | "configOptions"> | undefined,
): string | undefined {
  const resolved = resolvedModel(summary);
  if (resolved) return resolved;
  if (!summary) return undefined;
  if (isNonDefaultModelString(summary.model)) return summary.model;
  const configOptions = summary.configOptions;
  if (!configOptions) return undefined;
  for (let i = 0; i < configOptions.length; i += 1) {
    const candidate = configOptions[i]!;
    if (candidate.category === "model" || candidate.id === "model") {
      const current = candidate.currentValue;
      return isNonDefaultModelString(current) ? current : undefined;
    }
  }
  return undefined;
}

/// The defaults of the chat `summary` describes.
export function offerDefaults(summary: Summary | undefined, catalog: Catalog): OfferDefaults {
  let effort: NonNullable<NonNullable<Summary>["configOptions"]>[number] | undefined;
  const configOptions = summary?.configOptions;
  if (configOptions) {
    for (let i = 0; i < configOptions.length; i += 1) {
      const candidate = configOptions[i]!;
      if (isEffortOption(candidate)) {
        effort = candidate;
        break;
      }
    }
  }
  const model = activeOfferModel(summary);
  const summaryHarness = summary?.harness;
  let unavailable: Set<string> | undefined;
  const harnesses: OfferHarness[] = [];
  for (let i = 0; i < catalog.length; i += 1) {
    const entry = catalog[i]!;
    const isSummaryHarness = entry.id === summaryHarness;
    if (isSummaryHarness) {
      const entryModels = entry.models;
      for (let j = 0; j < entryModels.length; j += 1) {
        const m = entryModels[j]!;
        if (m.unavailable) {
          unavailable ??= new Set();
          unavailable.add(m.id);
        }
      }
    }
    if (entry.pickable !== false || isSummaryHarness) {
      const entryModels = entry.models;
      const mappedModels: Choice[] = [];
      for (let j = 0; j < entryModels.length; j += 1) {
        const item = entryModels[j]!;
        const choice: Choice = { value: item.id, name: modelLabel(item) };
        if (item.unavailable) choice.disabled = true;
        mappedModels.push(choice);
      }
      const harness: OfferHarness = {
        value: entry.id,
        name: entry.name || entry.id,
        models: mappedModels,
      };
      if (entry.unavailable) harness.disabled = true;
      harnesses.push(harness);
    }
  }

  const rawModels = sessionModels(catalog, summary);
  const models: Choice[] = [];
  for (let i = 0; i < rawModels.length; i += 1) {
    const item = rawModels[i]!;
    const choice: Choice = { value: item.id, name: item.name };
    if (unavailable !== undefined && unavailable.has(item.id)) choice.disabled = true;
    models.push(choice);
  }

  const availableModes = summary?.modes?.availableModes;
  const modes: Choice[] = [];
  if (availableModes) {
    for (let i = 0; i < availableModes.length; i += 1) {
      const mode = availableModes[i]!;
      modes.push({ value: mode.id, name: mode.name || mode.id });
    }
  }

  const out: OfferDefaults = { models, modes };
  if (summary?.hostKind === "cloud" || summary?.peer) {
    out.machine = summary.machine ?? summary.peer ?? summary.host;
  }
  if (summaryHarness) out.harness = summaryHarness;
  if (model) out.model = model;
  if (harnesses.length > 0) out.harnesses = harnesses;
  if (effort) {
    const rawOpts = effort.options;
    const options: Choice[] = [];
    for (let i = 0; i < rawOpts.length; i += 1) {
      const option = rawOpts[i]!;
      options.push({ value: option.value, name: option.name || option.value });
    }
    out.effort = { configId: effort.id, options };
  }
  return out;
}

/// Whether this chat's model, effort and mode lists apply to `offer`: it runs on this chat's agent.
export function sameAgent(
  offer: AcpmuxSessionOffer,
  defaults: OfferDefaults | undefined,
  choice?: Pick<OfferChoice, "harness">,
): defaults is OfferDefaults {
  const activeHarness = choice?.harness ?? offer.harness ?? defaults?.harness;
  return Boolean(defaults) && (!activeHarness || activeHarness === defaults!.harness);
}

/// The choice a task starts with untouched: the agent's worktree ask plus the offer's harness and
/// model, inheriting the suggesting chat's harness and active model when the offer names none.
export function initialChoice(offer: AcpmuxSessionOffer, defaults?: OfferDefaults): OfferChoice {
  const harness = offer.harness ?? defaults?.harness;
  const sameAsChat = !harness || harness === defaults?.harness;
  const model = offer.model ?? (sameAsChat ? defaults?.model : undefined);
  const out: OfferChoice = { worktree: offer.worktree };
  if (harness) out.harness = harness;
  if (model) out.model = model;
  return out;
}

/// A pick from Options (Agent, Model, Effort, Permissions).
export type OfferPick = Pick<OfferChoice, "harness" | "model" | "effort" | "mode">;

/// `choice` with a pick from Options: switching agent drops any model, effort or permission pick
/// from the previous agent so incompatible settings never carry across harnesses.
export function withPick(
  choice: OfferChoice,
  offer: AcpmuxSessionOffer,
  defaults: OfferDefaults,
  pick: OfferPick,
): OfferChoice {
  const currentHarness = choice.harness ?? offer.harness ?? defaults.harness;
  if (pick.harness && pick.harness !== currentHarness) {
    return { worktree: choice.worktree, harness: pick.harness };
  }
  const harness = currentHarness;
  return harness ? { ...choice, harness, ...pick } : { ...choice, ...pick };
}

/// Resolves the final harness and model for `startOffer`: explicit Options picks win, else the
/// offer's explicit harness/model, else the suggesting session's own harness and active model.
export function resolveOfferStart(
  offer: Pick<AcpmuxSessionOffer, "harness" | "model">,
  picks: Pick<OfferPicks, "harness" | "model">,
  suggesting: Pick<NonNullable<Summary>, "harness" | "model" | "confirmedModel" | "configOptions"> | undefined,
): { harness?: string; model?: string } {
  const inheritedHarness = offer.harness ?? suggesting?.harness;
  const harness = picks.harness ?? inheritedHarness;
  const switchedHarness = Boolean(picks.harness && picks.harness !== inheritedHarness);
  const sameAsSuggesting = !harness || harness === suggesting?.harness;
  const inheritedModel = switchedHarness
    ? undefined
    : (offer.model ?? (sameAsSuggesting ? activeOfferModel(suggesting) : undefined));
  const model = picks.model ?? inheritedModel;
  const out: { harness?: string; model?: string } = {};
  if (harness) out.harness = harness;
  if (model) out.model = model;
  return out;
}

/// A grant's gesture intent (`transport.gesture`): its ticket redeems only that exact pick.
export type OfferGrant = { method: string; params: Record<string, string> };

/// The tickets a Start's Effort and Permissions picks go under.
export type OfferTickets = { mode?: Promise<string | undefined>; effort?: Promise<string | undefined> };

/// The gesture intent that grants `pick` to the new chat.
export function pickIntent(pick: { mode: string } | { effort: { configId: string; value: string } }): OfferGrant {
  return "mode" in pick
    ? { method: "session/set_mode", params: { modeId: pick.mode } }
    : { method: "session/set_config_option", params: { configId: pick.effort.configId, value: pick.effort.value } };
}

/// The last part of a folder path (`/Users/you/Projects` is `Projects`), and the folder holding it.
export function folderParts(cwd: string): { name: string; parent: string } {
  let end = cwd.length;
  while (end > 0 && cwd.charCodeAt(end - 1) === 47) end -= 1;
  if (end === 0) return { name: "/", parent: "" };
  const trimmed = end === cwd.length ? cwd : cwd.slice(0, end);
  const at = trimmed.lastIndexOf("/");
  if (at <= 0) return { name: trimmed, parent: at === 0 && trimmed !== "/" ? "/" : "" };
  return { name: trimmed.slice(at + 1), parent: trimmed.slice(0, at) };
}

/// The Options picks a Start carries to the new chat (direct.ts `startOffer`), with the gesture
/// ticket each grant goes under.
export type OfferPicks = Omit<OfferChoice, "worktree"> & { modeTicket?: string; effortTicket?: string };

/// `chat.offer.start`'s picks, read from its params: only well-formed values.
export function offerPicks(params: Record<string, unknown>): OfferPicks {
  const out: OfferPicks = {};
  const harness = params.harness;
  if (typeof harness === "string" && harness.length > 0) out.harness = harness;
  const model = params.model;
  if (typeof model === "string" && model.length > 0) out.model = model;
  const effort = params.effort;
  if (effort && typeof effort === "object") {
    const pick = effort as Record<string, unknown>;
    const configId = pick.configId;
    const value = pick.value;
    if (typeof configId === "string" && configId.length > 0 && typeof value === "string" && value.length > 0) {
      out.effort = { configId, value };
    }
  }
  const mode = params.mode;
  if (typeof mode === "string" && mode.length > 0) out.mode = mode;
  const modeTicket = params.modeTicket;
  if (typeof modeTicket === "string" && modeTicket.length > 0) out.modeTicket = modeTicket;
  const effortTicket = params.effortTicket;
  if (typeof effortTicket === "string" && effortTicket.length > 0) out.effortTicket = effortTicket;
  return out;
}
