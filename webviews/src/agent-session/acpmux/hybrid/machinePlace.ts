// The machine row's place choices (SessionInfoCloud.tsx `MachinePlace` draws them; the native
// Session Info builds its menu from the same keys).
import type { HybridPin } from "../../../chat/transcript/hybrid/hybridModel";

/// How the machine row offers its place (SessionInfoCloud.gallery.tsx compares them). `menu` (shipped):
/// the row's end word is the choice and opens a menu with a hint under each; `segmented`: Local,
/// AutoCloud and Cloud side by side at the row's end; `stacked`: the row as before, the three side
/// by side on a full-width line under it.
export type MachinePlaceLook = "menu" | "segmented" | "stacked";

/// The machine row's three choices, in order: this Mac only, AutoCloud (this Mac up to the share the
/// AutoCloud slider allows, the rest on a Cloud VM), and Cloud (forced onto the VM).
export const MACHINE_PLACE_KEYS = {
  local: "place.local",
  auto: "sessionInfo.place.autoCloud",
  cloud: "place.cloud",
} as const;
export const MACHINE_PLACE_HINT_KEYS = {
  local: "hybrid.pin.local.hint",
  auto: "sessionInfo.place.autoCloud.hint",
  cloud: "hybrid.pin.cloud.hint",
} as const;
const MACHINE_PLACE_ORDER: readonly HybridPin[] = ["local", "auto", "cloud"];

/// The offered choices in the row's order (Local, AutoCloud, Cloud), whatever order the app sent.
export function machinePlaceModes(modes: readonly HybridPin[]): HybridPin[] {
  return MACHINE_PLACE_ORDER.filter((mode) => modes.includes(mode));
}
