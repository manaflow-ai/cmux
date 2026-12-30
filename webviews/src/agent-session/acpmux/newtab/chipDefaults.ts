// The New Tab chip before a pick (cx-e2aa decision, chief 2026-10-09): it names the shown agent's
// default model from the model catalog, never a bare "Model" or "Default".
import { useMemo } from "react";
import {
  cloudPickShown,
  isCloudPickerActive,
  localPickForCloud,
  resolveCloudPick,
  useCloudAgentPicked,
} from "../cloudAgentPick";
import { isDefaultChoice } from "../defaultChoice";
import { defaultModel } from "../harnessSwitch";
import { type LastPick, lastPick, useLastModelLookup } from "../lastPick";
import type { AcpmuxSnapshot } from "../model";
import { buildPickerCatalog, type PickerCatalog } from "../modelCatalogData";
import { useModelCatalogState } from "../modelCatalogHost";
import { defaultHarness, type ScreenAgent } from "./screenModel";

function findById<T extends { id: string }>(list: readonly T[] | undefined, id: string | undefined): T | undefined {
  if (!list || id === undefined) return undefined;
  for (let i = 0; i < list.length; i += 1) {
    if (list[i]!.id === id) return list[i];
  }
  return undefined;
}

function resolveModelName(
  acpmuxEntry: AcpmuxSnapshot["catalog"][number] | undefined,
  pickerEntry: PickerCatalog["harnesses"][number] | undefined,
  summaryModel: string | undefined,
  model: string | undefined,
): string | undefined {
  const acpmuxModels = acpmuxEntry?.models;
  const pickerModels = pickerEntry?.models;
  if (summaryModel !== undefined) {
    const direct = findById(acpmuxModels, summaryModel);
    if (direct !== undefined) return direct.name;
  }
  if (model !== undefined) {
    const fromAcpmux = findById(acpmuxModels, model);
    if (fromAcpmux !== undefined) return fromAcpmux.name;
    const fromPicker = findById(pickerModels, model);
    if (fromPicker !== undefined) return fromPicker.name;
  }
  return undefined;
}

function findPickerHarness(
  harnesses: PickerCatalog["harnesses"] | undefined,
  harness: string | undefined,
): PickerCatalog["harnesses"][number] | undefined {
  if (!harnesses || harness === undefined) return undefined;
  for (let i = 0; i < harnesses.length; i += 1) {
    const candidate = harnesses[i]!;
    if ((candidate.acpmuxHarness ?? candidate.id) === harness) return candidate;
  }
  return undefined;
}

/// The New Tab page's agent and model before a pick: the chip's pick (drawn into the summary), else
/// the harness and model picked last in `folder` or anywhere (lastPick.ts, Leo 2026-10-11), else
/// the remembered agent or the first installed with its default model; none while acpmux names no
/// default (listedNoDefault).
export function newTabStart(
  snapshot: AcpmuxSnapshot,
  agents: readonly ScreenAgent[],
  lastAgent: string | undefined,
  folder: string | undefined,
  remembered: LastPick | undefined = lastPick(folder),
  /// acpmux answered with its harnesses (`useHarnessesListed`), even with none.
  harnessesListed = false,
  /// Page-scoped per-harness model lookup (`useLastModelLookup`) so fallback harnesses stay
  /// isolated from another tab's later localStorage writes.
  rememberedModelFor?: (harness: string, folder?: string) => string | undefined,
): { harness: string | undefined; snapshot: AcpmuxSnapshot } {
  if (snapshot.summary?.harness) return { harness: snapshot.summary.harness, snapshot };
  // The last pick's harness while it is here and its launcher runs (a failed model probe alone
  // does not count): a harness that could not start does not keep taking New Tabs.
  // Before acpmux lists its harnesses (the launch's first page keeps no catalog), the app's copy of
  // the last pick stands: it started a chat when it was picked. Its harness and model are then named
  // from the first frame, and acpmux's list confirms or replaces them (Lucas 2026-10-24: the harness
  // and the effort popped in a moment after the page showed).
  const picked = remembered?.harness;
  // An empty list acpmux answered is a listing too: the remembered harness is gone (Add harness shows).
  let listed = harnessesListed;
  let entry: AcpmuxSnapshot["catalog"][number] | undefined;
  for (let i = 0; i < snapshot.catalog.length; i += 1) {
    const candidate = snapshot.catalog[i]!;
    if (!listed && !candidate.folder) listed = true;
    if (picked !== undefined && entry === undefined && candidate.id === picked) entry = candidate;
  }
  const runs = entry !== undefined && (!entry.unavailable || entry.probeFailed === true);
  const kept = picked !== undefined && !listed;
  const harness =
    picked && ((runs && findById(agents, picked) !== undefined) || kept)
      ? picked
      : listedNoDefault(snapshot.catalog) && findById(agents, lastAgent) === undefined
        ? undefined
        : defaultHarness(agents, lastAgent);
  if (!harness) return { harness, snapshot };
  const rememberedModel =
    harness === picked && remembered
      ? remembered.model
      : rememberedModelFor
        ? (rememberedModelFor(harness, folder) ?? null)
        : undefined;
  return {
    harness,
    snapshot: {
      ...snapshot,
      summary: {
        ...snapshot.summary,
        sessionId: snapshot.summary?.sessionId ?? "",
        turnCount: snapshot.summary?.turnCount ?? 0,
        harness,
        // The agent's model, named on the chip (its own "default" when none is known yet).
        // Pass the page's snapshotted model into `defaultModel` so a live composer never re-reads
        // another tab's later localStorage write via `lastModel`.
        model:
          (kept && harness === picked && remembered && !isDefaultChoice({ id: remembered.model })
            ? remembered.model
            : undefined) ??
          defaultModel(harness, snapshot.catalog, undefined, folder, true, rememberedModel) ??
          "default",
      },
    },
  };
}

/// acpmux listed its harnesses and named none the default: a Mac with only the built-in Chief and
/// UniiChat (default_harness.rs). New Tab then starts on no agent, so its Add harness setup shows
/// instead of a first tab signed out of UniiChat (onboarding probe 2026-11-22).
export function listedNoDefault(catalog: AcpmuxSnapshot["catalog"]): boolean {
  let sawListed = false;
  for (let i = 0; i < catalog.length; i += 1) {
    const entry = catalog[i]!;
    if (entry.folder) continue;
    if (entry.noDefault !== true) return false;
    sawListed = true;
  }
  return sawListed;
}

/// `snapshot` with the catalog's default model for its agent when it names none (or only the
/// agent's own "default"), listed in the agent's session catalog with the catalog's name so the
/// chip reads it ("Opus 5.5"); otherwise unchanged.
/// `newTabStart`, kept while its inputs are: the chips take its snapshot, and a new one each render rendered every
/// chip (and their menus) again on each key in the New Tab field (typing lag, Lawrence 2026-11-19).
export function useNewTabStart(
  snapshot: AcpmuxSnapshot,
  agents: readonly ScreenAgent[],
  lastAgent: string | undefined,
  folder: string | undefined,
  remembered: LastPick | undefined,
  harnessesListed: boolean,
): { harness: string | undefined; snapshot: AcpmuxSnapshot } {
  const rememberedModelFor = useLastModelLookup();
  return useMemo(
    () => newTabStart(snapshot, agents, lastAgent, folder, remembered, harnessesListed, rememberedModelFor),
    [snapshot, agents, lastAgent, folder, remembered, harnessesListed, rememberedModelFor],
  );
}

export function newTabChipSnapshot(snapshot: AcpmuxSnapshot, catalog: PickerCatalog | undefined): AcpmuxSnapshot {
  const summary = snapshot.summary;
  const harness = summary?.harness;
  if (!summary || !harness || (summary.model && !isDefaultChoice({ id: summary.model }))) return snapshot;
  const entry = findPickerHarness(catalog?.harnesses, harness);
  const model = entry?.defaultModel;
  if (!model) return snapshot;
  const name = findById(entry.models, model)?.name ?? model;
  let sessionCatalog = snapshot.catalog;
  for (let i = 0; i < snapshot.catalog.length; i += 1) {
    const agent = snapshot.catalog[i]!;
    if (agent.id === harness && findById(agent.models, model) === undefined) {
      if (sessionCatalog === snapshot.catalog) sessionCatalog = snapshot.catalog.slice();
      sessionCatalog[i] = { ...agent, models: [...agent.models, { id: model, name }] };
    }
  }
  return { ...snapshot, catalog: sessionCatalog, summary: { ...summary, model, confirmedModel: model } };
}

export type NewTabChipPick = {
  /// Whether Cloud's own picker is active (Cloud or Auto before the first turn).
  onCloud: boolean;
  /// The agent the model chip currently names (Cloud's pick on Cloud/Auto, else This Mac's).
  harness: string | undefined;
  /// The model ID the model chip currently names (undefined when only "default").
  model: string | undefined;
  /// Human-readable model name for the Ask row detail, when the catalog lists it.
  modelName: string | undefined;
  /// Human-readable agent name from the catalog (acpmux or bundled model catalog), if known.
  catalogAgentName: string | undefined;
  /// Agent family from the catalog, if known.
  family: string | undefined;
};

/// The agent and model the New Tab chip currently draws, staying in sync with `ComposerChips`
/// across This Mac, Cloud, and Auto (cloudAgentPick.ts).
export function useNewTabChipPick(snapshot: AcpmuxSnapshot): NewTabChipPick {
  const { catalog, user, provisional } = useModelCatalogState();
  const picked = useCloudAgentPicked();
  const onCloud = isCloudPickerActive(snapshot);
  const thisMac = useMemo(() => localPickForCloud(snapshot), [snapshot]);
  const cloudAgent = onCloud ? cloudPickShown(thisMac, undefined, picked ?? null).harness : undefined;
  const sessionHarness = onCloud ? cloudAgent : snapshot.summary?.harness;
  const picker = useMemo(
    () =>
      buildPickerCatalog({
        catalog,
        user,
        acpmux: snapshot.catalog,
        session: { harness: sessionHarness },
        provisional,
      }),
    [catalog, user, snapshot.catalog, sessionHarness, provisional],
  );
  if (onCloud) {
    const cloud = resolveCloudPick(thisMac, picker.harnesses, picked);
    const harness = cloud.harness;
    const model = cloud.model && !isDefaultChoice({ id: cloud.model }) ? cloud.model : undefined;
    const acpmuxEntry = findById(snapshot.catalog, harness);
    const pickerEntry = findPickerHarness(picker.harnesses, harness);
    const modelName = resolveModelName(acpmuxEntry, pickerEntry, undefined, model);
    return {
      onCloud: true,
      harness,
      model,
      modelName,
      catalogAgentName: acpmuxEntry?.name ?? pickerEntry?.name,
      family: acpmuxEntry?.family ?? pickerEntry?.family,
    };
  }
  const harness = snapshot.summary?.harness;
  const resolved = newTabChipSnapshot(snapshot, picker).summary?.model;
  const model = resolved && !isDefaultChoice({ id: resolved }) ? resolved : undefined;
  const acpmuxEntry = findById(snapshot.catalog, harness);
  const pickerEntry = findPickerHarness(picker.harnesses, harness);
  const modelName = resolveModelName(acpmuxEntry, pickerEntry, snapshot.summary?.model, model);
  return {
    onCloud: false,
    harness,
    model,
    modelName,
    catalogAgentName: acpmuxEntry?.name,
    family: acpmuxEntry?.family,
  };
}

/// The model the New Tab chip names for `snapshot` (newTabChipSnapshot over the model catalog), the
/// one Return asks the agent on: else the chat started on the agent's own default, which can be
/// another model than the chip promised (cx-sljrg). Undefined when the chip names only "default".
export function useNewTabChipModel(snapshot: AcpmuxSnapshot): string | undefined {
  return useNewTabChipPick(snapshot).model;
}
