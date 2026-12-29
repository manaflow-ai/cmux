import { isDefaultChoice } from "./defaultChoice";
import { catalogModel, normalizeCatalog } from "./harnessCatalog";
import type { AcpmuxSnapshot } from "./model";

// The composer's model catalog. acpmux keeps its harness list (`_acpmux/harnesses`: names,
// launchers, availability) apart from the models it probed from each harness
// (`_acpmux/models`), so the catalog is the one filled from the other.

type Catalog = AcpmuxSnapshot["catalog"];
type Summary = NonNullable<AcpmuxSnapshot["summary"]>;

type ProbedEntry = {
  harness?: unknown;
  models?: unknown;
  topModels?: unknown;
  probeError?: unknown;
  probeChecking?: unknown;
  probeErrorConfirmed?: unknown;
  probeSignIn?: unknown;
  peer?: unknown;
};

type ProbedHarness = {
  models?: Catalog[number]["models"];
  hasNonDefaultModel: boolean;
  topModels?: string[];
  refused?: string;
  // Harnesses acpmux is retrying a failed probe of (`probeChecking`): checking, not unavailable.
  checking: boolean;
  // Harnesses whose chat start was refused (`probeErrorConfirmed`): unavailable until acpmux clears it.
  confirmed: boolean;
  // Harnesses whose probe acpmux refused for the agent's own sign-in (`probeSignIn`).
  signIn: boolean;
};

function hasNonDefaultChoice(models: readonly Catalog[number]["models"][number][]): boolean {
  for (let i = 0; i < models.length; i += 1) {
    if (!isDefaultChoice(models[i]!)) return true;
  }
  return false;
}

/// `names` (_acpmux/harnesses) with each harness's models from `probed` (_acpmux/models);
/// the local harness list alone determines what can start here. Peer model probes never add
/// harnesses or replace local models. A list that already carries models
/// (the mock daemon) keeps them. A harness acpmux will not start keeps the reason as
/// `unavailable`: its launcher check (`unavailable` on the _acpmux/harnesses entry) first, else its
/// failed model probe (`probeError`, on either list's entry).
export function mergeModelCatalog(names: unknown, probed: unknown): Catalog {
  const catalog = normalizeCatalog(names);
  const entries = (probed as { harnesses?: unknown } | undefined)?.harnesses;
  if (!Array.isArray(entries) || entries.length === 0) return catalog;
  const byHarness = new Map<string, ProbedHarness>();
  const probedEntries = entries as ProbedEntry[];
  for (let i = 0; i < probedEntries.length; i += 1) {
    const entry = probedEntries[i];
    if (!entry || (entry.peer != null && entry.peer !== "")) continue;
    const harnessId = entry.harness;
    if (typeof harnessId !== "string") continue;
    const isChecking = entry.probeChecking === true;
    const isConfirmed = entry.probeErrorConfirmed === true;
    const isSignIn = entry.probeSignIn === true;
    const probeError = entry.probeError;
    const reason = typeof probeError === "string" && probeError ? probeError : undefined;
    const rawModels = Array.isArray(entry.models) ? entry.models : undefined;
    if (!isChecking && !isConfirmed && !isSignIn && !reason && !rawModels) continue;
    let info = byHarness.get(harnessId);
    if (!info) {
      info = { hasNonDefaultModel: false, checking: false, confirmed: false, signIn: false };
      byHarness.set(harnessId, info);
    }
    if (isChecking) info.checking = true;
    if (isConfirmed) info.confirmed = true;
    if (isSignIn) info.signIn = true;
    if (reason) info.refused = reason;
    if (!rawModels) continue;
    const rawTop = entry.topModels;
    if (Array.isArray(rawTop)) {
      let allStrings = true;
      for (let j = 0; j < rawTop.length; j += 1) {
        if (typeof rawTop[j] !== "string") {
          allStrings = false;
          break;
        }
      }
      if (allStrings) info.topModels = rawTop as string[];
    }
    const mapped: Catalog[number]["models"] = [];
    let hasReal = false;
    for (let j = 0; j < rawModels.length; j += 1) {
      const m = catalogModel(rawModels[j]);
      if (!hasReal && !isDefaultChoice(m)) hasReal = true;
      mapped.push(m);
    }
    info.models = mapped;
    info.hasNonDefaultModel = hasReal;
  }
  if (byHarness.size === 0) return catalog;
  for (let i = 0; i < catalog.length; i += 1) {
    const harness = catalog[i]!;
    const info = byHarness.get(harness.id);
    if (!info) continue;
    if (info.models && info.models.length > 0 && !hasNonDefaultChoice(harness.models)) {
      harness.models = info.models;
    }
    if (info.topModels !== undefined) harness.topModels = info.topModels;
    if (harness.unavailable) {
      if (!harness.signInRefusal && harness.probeFailed && info.signIn) harness.signInRefusal = true;
    } else if (info.refused) {
      harness.unavailable = info.refused;
      harness.probeFailed = true;
      if (info.confirmed) harness.refusalConfirmed = true;
      if (info.signIn) harness.signInRefusal = true;
    } else if (info.signIn) {
      if (harness.checking !== undefined) {
        const { checking: _checking, ...rest } = harness;
        rest.signInRefusal = true;
        catalog[i] = rest;
      } else {
        harness.signInRefusal = true;
      }
    } else if (info.checking) {
      harness.checking = true;
    } else if (harness.checking && info.hasNonDefaultModel) {
      const { checking: _checking, ...ready } = harness;
      catalog[i] = ready;
    }
  }
  return catalog;
}

/// The models offered for the session: its harness's catalog entry, else the choices of the
/// session's own model option (an agent reports them before acpmux's probe finishes).
export function sessionModels(
  catalog: Catalog,
  summary: Pick<Summary, "harness" | "configOptions"> | undefined,
): { id: string; name: string }[] {
  const targetHarness = summary?.harness;
  if (targetHarness !== undefined) {
    for (let i = 0; i < catalog.length; i += 1) {
      const harness = catalog[i]!;
      if (harness.id === targetHarness) {
        const listed = harness.models;
        if (listed.length > 0) {
          const out: { id: string; name: string }[] = [];
          for (let j = 0; j < listed.length; j += 1) {
            const model = listed[j]!;
            out.push({ id: model.id, name: modelLabel(model) });
          }
          return out;
        }
        break;
      }
    }
  }
  const configOptions = summary?.configOptions;
  if (!configOptions) return [];
  for (let i = 0; i < configOptions.length; i += 1) {
    const candidate = configOptions[i]!;
    if (candidate.category === "model" || candidate.id === "model") {
      const options = candidate.options;
      if (!options || options.length === 0) return [];
      const out: { id: string; name: string }[] = [];
      for (let j = 0; j < options.length; j += 1) {
        const choice = options[j]!;
        out.push({ id: choice.value, name: choice.name || choice.value });
      }
      return out;
    }
  }
  return [];
}

/// A model's label; one acpmux will not run says so, with the start of the reason.
export function modelLabel(model: { id: string; name?: string; unavailable?: string }): string {
  const name = model.name || model.id;
  if (!model.unavailable) return name;
  const reason = model.unavailable.length > 60 ? `${model.unavailable.slice(0, 59)}…` : model.unavailable;
  return `${name} · unavailable: ${reason}`;
}
