// Settings rows that a Labs feature flag gates: hidden (not dimmed) while the flag is off, so a feature
// that is not ready for launch shows nowhere in Settings (SettingRow.tsx, HostSections.tsx).

/// AutoCloud's feature flag (Labs, default off): AutoCloud is gated for launch.
export const LABS_AUTO_CLOUD = "labs.autoCloud";

/// Each gated row's key and the Labs flag that must be on for it to show.
const GATED_ROWS: Readonly<Record<string, string>> = {
  "cloud.autoCloud": LABS_AUTO_CLOUD,
  "cloud.autoCloudEnroll": LABS_AUTO_CLOUD,
};

/// The Labs flag gating the row `key`, if any.
export function labsGateOf(key: string): string | undefined {
  return GATED_ROWS[key];
}
