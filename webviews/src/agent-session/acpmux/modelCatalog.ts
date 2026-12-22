import { isDefaultChoice } from "./defaultChoice";
import { catalogModel, harnessRefusal, normalizeCatalog } from "./harnessCatalog";
import type { AcpmuxSnapshot } from "./model";

// The composer's model catalog. acpmux keeps its harness list (`_acpmux/harnesses`: names,
// launchers, availability) apart from the models it probed from each harness
// (`_acpmux/models`), so the catalog is the one filled from the other.

type Catalog = AcpmuxSnapshot["catalog"];
type Summary = NonNullable<AcpmuxSnapshot["summary"]>;

/// `names` (_acpmux/harnesses) with each harness's models from `probed` (_acpmux/models);
/// the local harness list alone determines what can start here. Peer model probes never add
/// harnesses or replace local models. A list that already carries models
/// (the mock daemon) keeps them. A harness acpmux will not start keeps the reason as
/// `unavailable`: its launcher check (`unavailable` on the _acpmux/harnesses entry) first, else its
/// failed model probe (`probeError`, on either list's entry).
export function mergeModelCatalog(names: unknown, probed: unknown): Catalog {
  const catalog = normalizeCatalog(names);
  const entries = (probed as { harnesses?: unknown } | undefined)?.harnesses;
  if (!Array.isArray(entries)) return catalog;
  const byHarness = new Map<string, Catalog[number]["models"]>();
  const refused = new Map<string, string>();
  // Harnesses acpmux is retrying a failed probe of (`probeChecking`): checking, not unavailable.
  const checking = new Set<string>();
  // Harnesses whose chat start was refused (`probeErrorConfirmed`): unavailable until acpmux clears it.
  const confirmed = new Set<string>();
  // Harnesses whose probe acpmux refused for the agent's own sign-in (`probeSignIn`).
  const signIn = new Set<string>();
  const topModels = new Map<string, string[]>();
  for (const entry of entries as {
    harness?: unknown;
    models?: unknown;
    topModels?: unknown;
    probeError?: unknown;
    probeChecking?: unknown;
    probeErrorConfirmed?: unknown;
    probeSignIn?: unknown;
    peer?: unknown;
  }[]) {
    if (entry?.peer != null && entry.peer !== "") continue;
    if (typeof entry?.harness === "string" && entry.probeChecking === true) checking.add(entry.harness);
    if (typeof entry?.harness === "string" && entry.probeErrorConfirmed === true) confirmed.add(entry.harness);
    if (typeof entry?.harness === "string" && entry.probeSignIn === true) signIn.add(entry.harness);
    const reason = harnessRefusal({ probeError: entry?.probeError });
    if (typeof entry?.harness === "string" && reason) refused.set(entry.harness, reason);
    if (typeof entry?.harness !== "string" || !Array.isArray(entry.models)) continue;
    if (Array.isArray(entry.topModels) && entry.topModels.every((id) => typeof id === "string"))
      topModels.set(entry.harness, entry.topModels as string[]);
    byHarness.set(
      entry.harness,
      (entry.models as unknown[]).map((model) => catalogModel(model)),
    );
  }
  const withReason = (harness: Catalog[number]): Catalog[number] => {
    if (harness.unavailable) {
      return !harness.signInRefusal && harness.probeFailed && signIn.has(harness.id)
        ? { ...harness, signInRefusal: true as const }
        : harness;
    }
    const reason = refused.get(harness.id);
    if (reason)
      return {
        ...harness,
        unavailable: reason,
        probeFailed: true,
        ...(confirmed.has(harness.id) ? { refusalConfirmed: true as const } : {}),
        ...(signIn.has(harness.id) ? { signInRefusal: true as const } : {}),
      };
    if (signIn.has(harness.id)) {
      const { checking: _checking, ...rest } = harness;
      return { ...rest, signInRefusal: true as const };
    }
    if (checking.has(harness.id)) return { ...harness, checking: true };
    if (harness.checking && byHarness.get(harness.id)?.some((model) => !isDefaultChoice(model))) {
      const { checking: _checking, ...ready } = harness;
      return ready;
    }
    return harness;
  };
  const merged = catalog.map((harness) =>
    withReason({
      ...harness,
      models: harness.models.some((model) => !isDefaultChoice(model))
        ? withProbedFields(harness.models, byHarness.get(harness.id))
        : byHarness.get(harness.id)?.length
          ? byHarness.get(harness.id)!
          : harness.models,
      ...(topModels.has(harness.id) ? { topModels: topModels.get(harness.id) } : {}),
    }),
  );
  return merged;
}

/// A declared model keeps what its profile says and takes what it leaves out from the probed model
/// of the same id. Its levels and default level come as a pair: the profile's when it lists levels,
/// else the probe's.
function withProbedFields(
  declared: Catalog[number]["models"],
  probed: Catalog[number]["models"] | undefined,
): Catalog[number]["models"] {
  if (!probed?.length) return declared;
  const byId = new Map(probed.map((model) => [model.id, model]));
  return declared.map((model) => {
    const live = byId.get(model.id);
    if (!live) return model;
    const { efforts, defaultEffort, ...rest } = live;
    const levels = model.efforts
      ? {}
      : { ...(efforts ? { efforts } : {}), ...(defaultEffort ? { defaultEffort } : {}) };
    return { ...rest, ...levels, ...model };
  });
}

/// The models offered for the session: its harness's catalog entry, else the choices of the
/// session's own model option (an agent reports them before acpmux's probe finishes).
export function sessionModels(
  catalog: Catalog,
  summary: Pick<Summary, "harness" | "configOptions"> | undefined,
): { id: string; name: string }[] {
  const listed = catalog.find((harness) => harness.id === summary?.harness)?.models ?? [];
  if (listed.length > 0) return listed.map((model) => ({ id: model.id, name: modelLabel(model) }));
  const option = summary?.configOptions?.find(
    (candidate) => candidate.category === "model" || candidate.id === "model",
  );
  return (option?.options ?? []).map((choice) => ({ id: choice.value, name: choice.name || choice.value }));
}

/// A model's label; one acpmux will not run says so, with the start of the reason.
export function modelLabel(model: { id: string; name?: string; unavailable?: string }): string {
  const name = model.name || model.id;
  if (!model.unavailable) return name;
  const reason = model.unavailable.length > 60 ? `${model.unavailable.slice(0, 59)}…` : model.unavailable;
  return `${name} · unavailable: ${reason}`;
}
