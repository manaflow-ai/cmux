// Settings rows that only the first Cloud reads: hidden (not dimmed) while Cloud v2 is the Cloud
// (`cloud.backend: v2`), so a row never offers a choice that changes nothing for the chats a person starts
// (SettingRow.tsx). Rows Cloud v2 honours stay: Use My GitHub Login (the bridge reads it,
// cloud-ts/apps/cmux-bridge/src/github.ts) and Default Machine Size (config.ts). Rows that still do what they
// say whatever the chats run on stay too: new workspaces in Cloud, agents using Cloud without asking, and
// agent memory are the app's own Cloud machines, not a chat's.

/// The setting that picks the Cloud (cmux-tui acpmux config/discover.rs `CLOUD_BACKEND_SETTING`).
export const CLOUD_BACKEND = "cloud.backend";

/// Its value for Cloud v2.
export const CLOUD_BACKEND_V2 = "v2";

/// Rows a Cloud v2 chat has no counterpart for:
/// - `cloud.defaultImage`: the first Cloud's environments. Cloud v2 has its own, picked per chat.
/// - `cloud.turnCheckpoints`: the first Cloud's machine checkpoints before a turn.
/// - `cloud.addFolderLive`: Cloud v2 serves a chat's folder as it is read; there is no Add Folder to turn on.
/// - `cloud.autoCloud`, `cloud.autoCloudEnroll`: the first Cloud's AutoCloud. Cloud v2's is a moved chat's own
///   choice on its machine row (cloudV2Place.ts), with no default to set here.
const V1_ONLY_ROWS: ReadonlySet<string> = new Set([
  "cloud.defaultImage",
  "cloud.turnCheckpoints",
  "cloud.addFolderLive",
  "cloud.autoCloud",
  "cloud.autoCloudEnroll",
]);

/// Whether the row `key` is the first Cloud's only.
export function cloudV1Only(key: string): boolean {
  return V1_ONLY_ROWS.has(key);
}
