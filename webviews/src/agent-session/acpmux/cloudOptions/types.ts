// The composer's Cloud options (team, machine size, snapshot, environment, variables, MCP servers) for a new
// chat that starts on a Cloud machine. Each section of the menu (CloudOptionsMenu.tsx) reads `value` and sends a
// `patch` through `onChange`; the pane keeps the state per chat (chatCloudOptions.ts) and a Cloud send names it
// (cloudOptionsModel.ts `cloudOptionsForSend`: `cloud.startChat` `team`, `size`, `snapshot`, `envVars`, `mcpServers`).

/// One variable the Cloud machine gets: a plain `value`, or a vault secret by name (`secretRef`). `folder`: for the
/// chat's project folder; `dependency`: for the services and dependencies the folder runs with.
/// `secret`: a folder pick the app or its name marks a secret (envVars.ts `isFolderSecret`). The page's own note:
/// the app's start never gets it (cloudRun.ts `appEnvVars`; the app decides again from the file), and a Cloud v2
/// start, which has no vault to send a secret through, leaves such a variable out (cloudV2Moves.ts).
export type CloudEnvVar = {
  name: string;
  value?: string;
  secretRef?: string;
  scope: "folder" | "dependency";
  secret?: true;
};

export type CloudOptionsState = {
  /// The team the start runs in (a team id); none: the active team.
  team?: string;
  /// The machine size (cloudPlans.ts `CloudSize`); none: Settings > Cloud > Default Machine Size.
  size?: string;
  /// The snapshot the machine boots from (a snapshot id); none: a fresh machine.
  snapshot?: string;
  /// The Cloud environment (cloudEnvironmentChoice.ts); none: the environment chip's own pick.
  environment?: string;
  envVars?: CloudEnvVar[];
  /// Hosted MCP server ids the chat reaches; none: every server the account has.
  mcpServers?: string[];
};

export type CloudOptionsSectionProps = {
  value: CloudOptionsState;
  onChange(patch: Partial<CloudOptionsState>): void;
  disabled?: boolean;
};

/// What the composer's run rows carry for the menu (sandboxRun.ts `RunModeRows.cloudOptions`).
export type FolderEnvironmentPick = {
  current?: string;
  onPick(environment: string | undefined, team: string): void;
};

export type CloudOptionsPick = {
  value: CloudOptionsState;
  folderEnvironment?: FolderEnvironmentPick;
  onChange(patch: Partial<CloudOptionsState>): void;
};
