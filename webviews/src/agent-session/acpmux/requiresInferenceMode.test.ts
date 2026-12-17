// l10n-allow-file: marker fixtures, not shipped UI.
import { afterEach, expect, test } from "bun:test";
import { setExperimentSwitches } from "../../experiments/switches";
import { localInferenceEndpoint, normalizeCatalog } from "./direct/catalog";
import { mergeModelCatalog } from "./modelCatalog";
import { withLocalCmuxEntry, type IncludedOffer } from "./cloudV2Inference";

afterEach(() => setExperimentSwitches({}));

const offer: IncludedOffer = {
  id: "included:particle-ai/particle-1",
  agent: "claude",
  model: "particle-ai/particle-1",
  name: "Particle-1",
  provider: "Particle",
  tier: "zdr",
  preselect: true,
  inferenceMode: "free_zdr",
};

test("explicit-false same-name endpoint stays custom and keeps its own name and models", () => {
  for (const id of ["cmux", "cmux-models"]) {
    const names = {
      harnesses: { [id]: { displayName: "My cmux gateway", endpoint: true, requiresInferenceMode: false } },
    };
    const models = [{ id: offer.model, name: "Custom model" }];
    const custom = mergeModelCatalog(names, { harnesses: [{ harness: id, models, requiresInferenceMode: true }] });
    expect(custom[0]).toMatchObject({ id, name: "My cmux gateway", requiresInferenceMode: false, models });
    expect(localInferenceEndpoint(names, id)).toBe(false);
    for (const offered of [offer, { ...offer, inferenceMode: "zdr" as const, creditsRequired: true }]) {
      expect(withLocalCmuxEntry(custom, "Included with your plan", [offered])).toEqual(custom);
    }
    setExperimentSwitches({ particleInferenceRelease: false });
    expect(withLocalCmuxEntry(custom, "Included with your plan", [])).toEqual(custom);
    setExperimentSwitches({});
  }
});

test("explicit-true cmux endpoint receives hosted Particle metadata", () => {
  const entry = {
    id: "cmux",
    name: "cmux",
    endpoint: true as const,
    requiresInferenceMode: true,
    models: [] as { id: string }[],
  };
  const [hosted] = withLocalCmuxEntry([entry], "Included with your plan", [offer]);
  expect(localInferenceEndpoint({ harnesses: [entry] }, entry.id)).toBe(true);
  expect<unknown>(hosted).toMatchObject({
    id: "cmux",
    name: "cmux",
    endpoint: true,
    requiresInferenceMode: true,
    mark: "provider:cmux",
    accountName: "Included with your plan",
    models: [
      {
        id: offer.model,
        inferenceMode: "free_zdr",
      },
    ],
  });
});

test("legacy cmux endpoint without marker retains hosted behavior", () => {
  const entry = { id: "cmux-models", name: "cmux Models", endpoint: true as const, models: [] };
  expect(localInferenceEndpoint({ harnesses: [entry] }, entry.id)).toBe(true);
  expect(localInferenceEndpoint(undefined, entry.id)).toBe(false);
  expect(localInferenceEndpoint({ harnesses: [] }, entry.id)).toBe(false);
  expect(localInferenceEndpoint({ harnesses: [{ id: entry.id }] }, entry.id)).toBe(false);
  expect(
    localInferenceEndpoint(
      { harnesses: [entry], folderProfiles: [{ id: entry.id, state: "enabled", folder: "/project" }] },
      entry.id,
    ),
  ).toBe(false);
  const [hosted] = withLocalCmuxEntry([entry], "Included with your plan", [offer]);
  expect<unknown>(hosted).toMatchObject({
    id: "cmux-models",
    name: "cmux",
    mark: "provider:cmux",
    models: [{ id: offer.model, inferenceMode: "free_zdr" }],
  });
});

test("catalog parser carries the marker only for cmux endpoint ids", () => {
  const [custom, hosted, other] = normalizeCatalog({
    harnesses: [
      { id: "cmux", name: "My cmux gateway", endpoint: true, requiresInferenceMode: false },
      { id: "cmux-models", name: "cmux Models", endpoint: true, requiresInferenceMode: true },
      { id: "other", name: "Other", endpoint: true, requiresInferenceMode: false },
    ],
  });
  expect(custom).toMatchObject({
    id: "cmux",
    name: "My cmux gateway",
    endpoint: true,
    requiresInferenceMode: false,
  });
  expect(hosted).toMatchObject({ id: "cmux-models", requiresInferenceMode: true });
  expect(other).not.toHaveProperty("requiresInferenceMode");
});
