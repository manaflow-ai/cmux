// The AutoCloud feature flag (Labs `labs.autoCloud`, default off): AutoCloud is not ready for launch,
// so while the flag is off no chat offers Auto / AutoCloud as a place, the Where menu has no Auto row,
// Session Info's machine row has no AutoCloud choice, and `cloud.autoCloud: true` counts as off
// (chatDisplay.ts). Turn it on in Settings > Labs, or `"labs.autoCloud": true` in cmux-next.json.
// chatDisplay.ts writes the flag from the chat's settings keys; useAutoCloudLab() is the reactive read.
import { releaseFlagOn } from "../../experiments/releaseFlags";

/// The Labs key of the AutoCloud feature flag. Sent with the chat's keys (Swift AgentPaneDisplaySetting.followedAppPaths).
export const LABS_AUTO_CLOUD_KEY = "labs.autoCloud";

let labOn = false;

/// Whether the AutoCloud feature flag is on now (chatDisplay.ts keeps it); off by default.
export const autoCloudLabOn = (): boolean => labOn;

/// chatDisplay.ts only: the flag as the chat's settings say.
export function setAutoCloudLab(on: boolean): void {
  labOn = on;
}

/// A place-mode list without Auto (AutoCloud) while the flag is off; the list itself when it is on. When dropping
/// Auto leaves only Local there is nothing to pick, so the list is empty, as from an app that offers no choices.
/// With cmux Cloud off by release flag (`cloudRelease`) Cloud and Auto are never choices, so the list is empty.
export function gatedPlaceModes<T extends string>(modes: readonly T[], lab: boolean = labOn): T[] {
  if (!releaseFlagOn("cloudRelease")) return [];
  if (lab) return [...modes];
  const kept = modes.filter((mode) => mode !== "auto");
  return kept.length === modes.length || kept.some((mode) => mode !== "local") ? kept : [];
}
