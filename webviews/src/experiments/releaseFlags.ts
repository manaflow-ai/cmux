// Release flags: server-side feature flags (cmux-next PlanetScale flags, CmuxFeatureFlags.swift) that hide whole
// product areas until they ship. The app sends each one in the same `experiments` object as the Settings switches
// (window.cmuxExperimentSettings on every page, the agent bridge's `experiments` event on agent pages), always as an
// explicit boolean. Only an explicit `false` hides: a page with no host (the gallery, tests, a browser) leaves the
// key out and draws everything.
import { useSyncExternalStore } from "react";
// The theme route: a page that reads a release flag listens to the host's switches even if nothing else on it does.
import "./hostSettings";
import { experimentSwitchOff, subscribeExperimentSwitches } from "./switches";

/// `cloudRelease`: cmux Cloud and Environments (Cloud run modes, machines, Move to Cloud, Environments, Cloud Settings).
/// `particleInferenceRelease`: included hosted inference (Particle-1) and the cmux models it rides on.
/// `pricingRelease`: plans, upgrades, checkout, and billing.
export type ReleaseFlag = "cloudRelease" | "particleInferenceRelease" | "pricingRelease";

/// Whether the area behind `name` is shown now: everything but an explicit `false` from the host.
export function releaseFlagOn(name: ReleaseFlag): boolean {
  return !experimentSwitchOff(name);
}

/// ``releaseFlagOn`` for a component; re-renders when the flag changes (a live flag refresh in the app).
export function useReleaseFlag(name: ReleaseFlag): boolean {
  const read = () => releaseFlagOn(name);
  return useSyncExternalStore(subscribeExperimentSwitches, read, read);
}
