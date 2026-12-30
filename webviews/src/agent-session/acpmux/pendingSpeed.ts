import type { AcpmuxCatalogModel, AcpmuxSnapshot } from "./model";
import { harnessProfiles } from "./harnessProfiles";

/** A new chat uses the model's advertised tiers before it has session options of its own. */
export function pendingSpeed(snapshot: AcpmuxSnapshot, advertised?: Pick<AcpmuxCatalogModel, "fast" | "serviceTiers">) {
  const summary = snapshot.summary;
  if (!summary?.harness || (summary.sessionId && !snapshot.switching)) return undefined;
  const harness = summary.harness;
  const modelId = summary.model;
  let model: AcpmuxCatalogModel | undefined;
  const catalog = snapshot.catalog;
  for (let i = 0; i < catalog.length; i += 1) {
    const entry = catalog[i]!;
    if (entry.id === harness) {
      const models = entry.models;
      for (let j = 0; j < models.length; j += 1) {
        const candidate = models[j]!;
        if (candidate.id === modelId) {
          model = candidate;
          break;
        }
      }
      break;
    }
  }
  const rawTiers = model?.serviceTiers ?? advertised?.serviceTiers;
  if (rawTiers && rawTiers.length > 0) {
    let options: { value: string; name?: string; description?: string }[] | undefined;
    for (let i = 0; i < rawTiers.length; i += 1) {
      const tier = rawTiers[i]!;
      if (typeof tier === "string") {
        if (tier === "default") continue;
        if (options === undefined) options = [{ value: "default" }];
        options.push({ value: tier, name: tier });
      } else {
        if (tier.id === "default") continue;
        if (options === undefined) options = [{ value: "default" }];
        options.push({ value: tier.id, name: tier.name, description: tier.description });
      }
    }
    if (options) {
      return {
        id: "fast-mode",
        currentValue: "default",
        options,
      };
    }
  }
  const profile = harnessProfiles.get(harness);
  if (profile && profile.model === modelId) {
    const configOptions = profile.configOptions;
    if (configOptions) {
      for (let i = 0; i < configOptions.length; i += 1) {
        const option = configOptions[i]!;
        if (option.id === "fast-mode") return option;
      }
    }
  }
  // A bundled model catalog can promise Fast before a new session has reported its config
  // options. Keep that control in the New Tab model menu instead of waiting for the first frame.
  if (model?.fast === true || advertised?.fast === true)
    return {
      id: "fast-mode",
      currentValue: "off",
      options: [{ value: "off" }, { value: "on" }],
    };
  return undefined;
}
