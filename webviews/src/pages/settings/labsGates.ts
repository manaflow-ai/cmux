// Settings rows that a Labs feature flag gates: hidden (not dimmed) while the flag is off, so a feature
// that is not ready for launch shows nowhere in Settings (SettingRow.tsx, HostSections.tsx).
import { releaseFlagOn, type ReleaseFlag } from "../../experiments/releaseFlags";

/// AutoCloud's feature flag (Labs, default off): AutoCloud is gated for launch.
export const LABS_AUTO_CLOUD = "labs.autoCloud";

/// Each gated row's key and the Labs flag that must be on for it to show.
const GATED_ROWS: Readonly<Record<string, string>> = {
  "cloud.autoCloudEnroll": LABS_AUTO_CLOUD,
};

/// The Labs flag gating the row `key`, if any.
export function labsGateOf(key: string): string | undefined {
  return GATED_ROWS[key];
}

/// Rows of cmux Cloud's, hidden (like a Labs-gated row) while it is off by release flag (experiments/releaseFlags.ts).
const CLOUD_RELEASE_ROWS: ReadonlySet<string> = new Set([
  "agentPane.newChatsIn",
  "experiments.cloudToggle",
  "experiments.cloudDiskBar",
  "labs.autoCloud",
  "phone.cloudDesktop",
  "phone.cloudReplica",
]);

/// The release flag gating the row `key`, if any: every `cloud.*` row and the Cloud rows homed elsewhere.
export function releaseGateOf(key: string): ReleaseFlag | undefined {
  return key.startsWith("cloud.") || CLOUD_RELEASE_ROWS.has(key) ? "cloudRelease" : undefined;
}

/// Whether the row `key` is hidden now by its release flag.
export function releaseGated(key: string): boolean {
  const flag = releaseGateOf(key);
  return flag !== undefined && !releaseFlagOn(flag);
}
