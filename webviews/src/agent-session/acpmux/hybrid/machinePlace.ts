// The machine row's place choices (SessionInfoCloud.tsx `MachinePlace` draws them; the native
// Session Info builds its menu from the same keys).
import { gatedPlaceModes } from "../autoCloudLab";
import type { HybridBlocked, HybridPin } from "./hybridModel";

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
  const offered = gatedPlaceModes(modes);
  const out: HybridPin[] = [];
  for (let i = 0; i < MACHINE_PLACE_ORDER.length; i += 1) {
    const mode = MACHINE_PLACE_ORDER[i]!;
    if (offered.includes(mode)) out.push(mode);
  }
  return out;
}

/// The choices a blocked control still offers: only Local, which can always bring a chat home.
export function machinePlaceOpen(mode: HybridPin, blocked: HybridBlocked | undefined): boolean {
  return !blocked || mode === "local";
}

/// The one line under the machine row while Cloud and AutoCloud are closed: what they need, and its way in.
const GATE_KEYS = { "signed-out": "hybrid.gate.signed-out", "no-plan": "hybrid.gate.no-plan" } as const;
const GATE_ACTION_KEYS = {
  "signed-out": "hybrid.blocked.signed-out",
  "no-plan": "cloudStart.plans.subscribe",
} as const;

export function machinePlaceGate(blocked: HybridBlocked | undefined):
  | {
      note: (typeof GATE_KEYS)[keyof typeof GATE_KEYS];
      action: (typeof GATE_ACTION_KEYS)[keyof typeof GATE_ACTION_KEYS];
      why: "signed-out" | "no-plan";
    }
  | undefined {
  if (blocked?.why !== "signed-out" && blocked?.why !== "no-plan") return undefined;
  return { note: GATE_KEYS[blocked.why], action: GATE_ACTION_KEYS[blocked.why], why: blocked.why };
}
