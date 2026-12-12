// AutoCloud is a normal Cloud placement choice. The Labs key remains in the page payload for
// compatibility with older hosts, while the Cloud release flag remains the availability gate.
import { releaseFlagOn } from "../../experiments/releaseFlags";

/// The Labs key of the AutoCloud feature flag. Sent with the chat's keys (Swift AgentPaneDisplaySetting.followedAppPaths).
export const LABS_AUTO_CLOUD_KEY = "labs.autoCloud";

let labOn = true;

/// Whether AutoCloud is available in the current chat page.
export const autoCloudLabOn = (): boolean => labOn;

/// chatDisplay.ts only: retain the legacy setter while keeping AutoCloud shipped on.
export function setAutoCloudLab(_on: boolean): void {
  labOn = true;
}

/// A place-mode list while Cloud is available. The `lab` argument remains for callers compiled
/// against the old Labs-gated API.
/// With cmux Cloud off by release flag (`cloudRelease`) Cloud and Auto are never choices, so the list is empty.
export function gatedPlaceModes<T extends string>(modes: readonly T[], _lab: boolean = labOn): T[] {
  if (!releaseFlagOn("cloudRelease")) return [];
  return [...modes];
}
