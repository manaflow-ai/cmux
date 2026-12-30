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

/// The active model id of `summary` (e.g. `gemini-4-neon`), resolved past literal `"default"`.
export function activeOfferModel(
  summary: Pick<NonNullable<Summary>, "model" | "confirmedModel" | "configOptions"> | undefined,
): string | undefined {
  const resolved = resolvedModel(summary);
  if (resolved) return resolved;
  if (typeof summary?.model === "string" && summary.model && summary.model.toLowerCase() !== "default") {
    return summary.model;
  }
  const option = summary?.configOptions?.find(
    (candidate) => candidate.category === "model" || candidate.id === "model",
  );
  const current = option?.currentValue;
  return typeof current === "string" && current && current.toLowerCase() !== "default" ? current : undefined;
}

/// The defaults of the chat `summary` describes.
export function offerDefaults(summary: Summary | undefined, catalog: Catalog): OfferDefaults {
  const effort = summary?.configOptions?.find(isEffortOption);
  const model = activeOfferModel(summary);
  const summaryHarness = summary?.harness;
  let unavailable: Set<string> | undefined;
  const harnesses: OfferHarness[] = [];
  for (let i = 0; i < catalog.length; i += 1) {
    const entry = catalog[i]!;
    if (entry.id === summaryHarness) {
      for (let j = 0; j < entry.models.length; j += 1) {
        const item = entry.models[j]!;
        if (item.unavailable) {
          if (!unavailable) unavailable = new Set();
          unavailable.add(item.id);
        }
      }
    }
    if (entry.pickable === false && entry.id !== summaryHarness) continue;
    const entryModels: Choice[] = [];
    for (let j = 0; j < entry.models.length; j += 1) {
      const item = entry.models[j]!;
      entryModels.push(
        item.unavailable
          ? { value: item.id, name: modelLabel(item), disabled: true }
          : { value: item.id, name: modelLabel(item) },
      );
    }
    const offerHarness: OfferHarness = {
      value: entry.id,
      name: entry.name || entry.id,
      models: entryModels,
    };
    if (entry.unavailable) offerHarness.disabled = true;
    harnesses.push(offerHarness);
  }
  const rawModels = sessionModels(catalog, summary);
  const models: Choice[] = [];
  for (let i = 0; i < rawModels.length; i += 1) {
    const item = rawModels[i]!;
    models.push(
      unavailable?.has(item.id)
        ? { value: item.id, name: item.name, disabled: true }
        : { value: item.id, name: item.name },
    );
  }
  const rawModes = summary?.modes?.availableModes;
  const modes: Choice[] = [];
  if (rawModes) {
    for (let i = 0; i < rawModes.length; i += 1) {
      const mode = rawModes[i]!;
      modes.push({ value: mode.id, name: mode.name || mode.id });
    }
  }
  const out: OfferDefaults = { models, modes };
  if (summary?.hostKind === "cloud" || summary?.peer) out.machine = summary.machine ?? summary.peer ?? summary.host;
  if (summaryHarness) out.harness = summaryHarness;
  if (model) out.model = model;
  if (harnesses.length > 0) out.harnesses = harnesses;
  if (effort) {
    const options: Choice[] = [];
    for (let i = 0; i < effort.options.length; i += 1) {
      const option = effort.options[i]!;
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
  return {
    worktree: offer.worktree,
    ...(harness ? { harness } : {}),
    ...(model ? { model } : {}),
  };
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
  const harness = choice.harness ?? offer.harness ?? defaults.harness;
  return { ...choice, ...(harness ? { harness } : {}), ...pick };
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
  return {
    ...(harness ? { harness } : {}),
    ...(model ? { model } : {}),
  };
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

const TRAILING_SLASHES_RE = /\/+$/;

/// The last part of a folder path (`/Users/you/Projects` is `Projects`), and the folder holding it.
export function folderParts(cwd: string): { name: string; parent: string } {
  const trimmed = cwd.replace(TRAILING_SLASHES_RE, "") || "/";
  const at = trimmed.lastIndexOf("/");
  if (at <= 0) return { name: trimmed, parent: at === 0 && trimmed !== "/" ? "/" : "" };
  return { name: trimmed.slice(at + 1), parent: trimmed.slice(0, at) };
}

/// The Options picks a Start carries to the new chat (direct.ts `startOffer`), with the gesture
/// ticket each grant goes under.
export type OfferPicks = Omit<OfferChoice, "worktree"> & { modeTicket?: string; effortTicket?: string };

function nonEmptyText(value: unknown): string | undefined {
  return typeof value === "string" && value ? value : undefined;
}

/// `chat.offer.start`'s picks, read from its params: only well-formed values.
export function offerPicks(params: Record<string, unknown>): OfferPicks {
  const out: OfferPicks = {};
  const harness = nonEmptyText(params.harness);
  if (harness) out.harness = harness;
  const model = nonEmptyText(params.model);
  if (model) out.model = model;
  const pick =
    params.effort && typeof params.effort === "object" ? (params.effort as Record<string, unknown>) : undefined;
  const configId = nonEmptyText(pick?.configId);
  const value = nonEmptyText(pick?.value);
  if (configId && value) out.effort = { configId, value };
  const mode = nonEmptyText(params.mode);
  if (mode) out.mode = mode;
  const modeTicket = nonEmptyText(params.modeTicket);
  if (modeTicket) out.modeTicket = modeTicket;
  const effortTicket = nonEmptyText(params.effortTicket);
  if (effortTicket) out.effortTicket = effortTicket;
  return out;
}
