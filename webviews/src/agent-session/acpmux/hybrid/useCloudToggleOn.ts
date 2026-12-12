import { useReleaseFlag } from "../../../experiments/releaseFlags";
import { useExperimentSwitch } from "../../../experiments/switches";
import { CLOUD_TOGGLE_SWITCH } from "./hybridModel";

/// The Cloud Toggle experiment (`cloudToggle`, hybridModel.ts) is on and cmux Cloud is not off by release flag: its
/// place chip, cloud toggle, move card, Session Info cloud rows and chat cards' place rows draw only then.
export function useCloudToggleOn(): boolean {
  const toggle = useExperimentSwitch(CLOUD_TOGGLE_SWITCH);
  const cloud = useReleaseFlag("cloudRelease");
  return toggle && cloud;
}
