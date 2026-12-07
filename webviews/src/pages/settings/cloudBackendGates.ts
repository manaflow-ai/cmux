// Settings rows that only the first Cloud read: never drawn, now that Cloud is cloud-ts (the `cloud.backend`
// setting that once chose between the two is retired), so a row never offers a choice that changes nothing for
// the chats a person starts (SettingRow.tsx). Rows Cloud honours stay: Use My GitHub Login (the bridge reads it,
// cloud-ts/apps/cmux-bridge/src/github.ts) and Default Machine Size (config.ts).

/// Rows a Cloud v2 chat has no counterpart for:
/// - `cloud.defaultImage`: the first Cloud's environments. Cloud v2 has its own, picked per chat.
/// - `cloud.turnCheckpoints`: the first Cloud's machine checkpoints before a turn.
/// - `cloud.addFolderLive`: Cloud v2 serves a chat's folder as it is read; there is no Add Folder to turn on.
/// - `cloud.autoCloud`, `cloud.autoCloudEnroll`: the first Cloud's AutoCloud. Cloud v2's is a moved chat's own
///   choice on its machine row (cloudV2Place.ts), with no default to set here.
/// - `cloud.newWorkspacesInCloud`, `cloud.newWorkspaceFolder`: New Workspace on a machine of the first Cloud,
///   whose chats would be the first Cloud's. The app no longer follows the switch
///   (`CloudService.newWorkspacesGoToCloud`), so the rows offer nothing.
/// - `cloud.agentsStartWithoutAsking`: the first Cloud's card that asked before an agent made a machine or moved
///   a chat. Nothing of Cloud v2 shows that card, so off would promise an ask that never comes.
/// - `cloud.agentMemory.follow`: the first Cloud copied CLAUDE.md, AGENTS.md, skills and memory notes to its
///   machines. Cloud v2 carries none of them yet, so on would promise files that never arrive.
const V1_ONLY_ROWS: ReadonlySet<string> = new Set([
  "cloud.defaultImage",
  "cloud.turnCheckpoints",
  "cloud.addFolderLive",
  "cloud.autoCloud",
  "cloud.autoCloudEnroll",
  "cloud.newWorkspacesInCloud",
  "cloud.newWorkspaceFolder",
  "cloud.agentsStartWithoutAsking",
  "cloud.agentMemory.follow",
]);

/// Whether the row `key` is the first Cloud's only.
export function cloudV1Only(key: string): boolean {
  return V1_ONLY_ROWS.has(key);
}
