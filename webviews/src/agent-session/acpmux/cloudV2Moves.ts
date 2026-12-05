/// Cloud v2 (cloudV2.ts) beyond the start: Move to Cloud and Bring Back for a chat, the GitHub card's connect,
/// and the composer's Cloud options of a start (environment, snapshot, variables, a repository with no folder
/// here). Each is asked of the bridge as a config option of the chat named `cloud_...`
/// (cloud-ts/apps/cmux-bridge/src/extras.ts): `session/set_config_option` is the one request of the page's that
/// acpmux passes to a harness, and its answer's `_meta["cmux.cloud"]` says where a move or the GitHub status
/// stands. Off (no `cloud-v2` harness in the catalog) nothing here runs and every call site takes its old path.

import { isSecretEnvName } from "./cloudOptions/envVars";
import type { CloudStart } from "./cloudRun";
import { CLOUD_V2_HARNESS } from "./cloudV2";
import type { OffloadKind } from "./environments";
import { GIT_URL_FOLDER_PREFIX, githubFolderRepo } from "./githubRepos";

/// The bridge's option ids (extras.ts `CLOUD`).
export const CLOUD_V2_OPTION = {
  moveFrom: "cloud_move_from",
  move: "cloud_move",
  policy: "cloud_policy",
  github: "cloud_github",
  environment: "cloud_environment",
  snapshot: "cloud_snapshot",
  repo: "cloud_repo",
  env: "cloud_env",
  folder: "cloud_folder",
  envRefs: "cloud_env_refs",
  /// One of the person's machines for the start (`<id>[:/folder on it]`), and the machine list's asks
  /// (cloudV2Machines.ts).
  machine: "cloud_machine",
  machines: "cloud_machines",
} as const;

const START_OPTIONS: readonly string[] = [
  CLOUD_V2_OPTION.environment,
  CLOUD_V2_OPTION.snapshot,
  CLOUD_V2_OPTION.repo,
  CLOUD_V2_OPTION.env,
  CLOUD_V2_OPTION.envRefs,
  CLOUD_V2_OPTION.folder,
  CLOUD_V2_OPTION.machine,
];

/// What the bridge says of a chat in `_meta["cmux.cloud"]`, as far as the page reads it.
export type CloudV2Meta = {
  threadId?: string | null;
  /// The move asked for last.
  move?: {
    state: "moving" | "returning" | "done" | "failed";
    to: "cloud" | "local";
    code?: string;
    message?: string;
    files?: string[];
  };
  /// A chat that has a face on this computer: the local chat's id, and where the chat runs now.
  moved?: { local: string | null; place: "local" | "cloud"; policy: "here" | "auto" | "cloud" };
  github?: { login?: string; user?: string | null; repo?: string | null; needs?: string | null; connectUrl?: string };
};

/// `_meta["cmux.cloud"]` of a `session/set_config_option` answer.
export function cloudV2Meta(answer: unknown): CloudV2Meta | undefined {
  const meta = (answer as { _meta?: Record<string, unknown> } | undefined)?._meta?.["cmux.cloud"];
  return meta && typeof meta === "object" ? (meta as CloudV2Meta) : undefined;
}

/// The Cloud options of a start as the bridge's options: the environment, the snapshot, the variables, and a
/// repository picked with no folder on this computer. A variable with a value goes as that value. One picked
/// from the chat's folder goes by reference (`folder:<file>#<NAME>`, no value leaves the page): the bridge reads
/// it on this Mac when the chat starts (cloud-ts catalog.ts `resolveRefs`), and withholds a credential-shaped
/// name: such a value goes only through the vault, which this start cannot write. The environment is the one
/// cmux's own store lists (`cloud.environment.*`, the same in both Clouds), named by id: the control plane
/// applies it (variables, setup script, its secrets' grants), so a saved environment's variables (`env:<id>`)
/// are no option of the start.
export function cloudV2StartOptions(request: CloudStart): Record<string, string> {
  const options: Record<string, string> = {};
  if (request.environment) options[CLOUD_V2_OPTION.environment] = request.environment;
  if (request.snapshot) options[CLOUD_V2_OPTION.snapshot] = request.snapshot;
  const repo = githubFolderRepo(request.cwd) ?? githubURLRepo(request.cwd);
  if (repo) options[CLOUD_V2_OPTION.repo] = repo;
  const variables: Record<string, string> = {};
  const references: Record<string, string> = {};
  for (const variable of request.envVars ?? []) {
    if (!variable.name) continue;
    // A secret (the app's mark or its name's shape, kept with the pick) never goes as a plain variable: Cloud v2
    // has no vault to send it through, so it is left out here, before the bridge is told its name.
    if (variable.secret || isSecretEnvName(variable.name)) continue;
    if (variable.value !== undefined) variables[variable.name] = variable.value;
    else if (variable.secretRef?.startsWith("folder:")) references[variable.name] = variable.secretRef;
  }
  if (Object.keys(variables).length) options[CLOUD_V2_OPTION.env] = JSON.stringify(variables);
  if (Object.keys(references).length) options[CLOUD_V2_OPTION.envRefs] = JSON.stringify(references);
  return options;
}

/// The repository of a Git URL pick (`git:https://github.com/owner/name[.git]`) that is on GitHub: Cloud v2's
/// machines clone GitHub repositories by name. A URL on another host names nothing here yet (that chat starts in
/// the machine's own folder).
export function githubURLRepo(folder: string | undefined): string | undefined {
  if (!folder?.startsWith(GIT_URL_FOLDER_PREFIX)) return undefined;
  const match = /^https:\/\/(?:[^@/]+@)?github\.com\/([\w.-]+)\/([\w.-]+?)(?:\.git)?\/?$/i.exec(
    folder.slice(GIT_URL_FOLDER_PREFIX.length).trim(),
  );
  return match ? `${match[1]}/${match[2]}` : undefined;
}

/// A start's options in two parts: `held` go through the harness switch (it sends only options the chat lists:
/// effort, machine size); `direct` are the bridge's own, set on the opened chat before the prompt.
export function splitCloudV2Options(options: Readonly<Record<string, string>>): {
  held: Record<string, string>;
  direct: [string, string][];
} {
  const held: Record<string, string> = {};
  const direct: [string, string][] = [];
  for (const [id, value] of Object.entries(options))
    if (START_OPTIONS.includes(id)) direct.push([id, value]);
    else held[id] = value;
  return { held, direct };
}

/// What a move needs from the pane (App.tsx wires it).
export type CloudV2MovePort = {
  /// Cloud v2 is on.
  on(): boolean;
  /// The chat on screen: its id, harness and folder.
  chat(): { sessionId?: string; harness?: string; cwd?: string };
  /// Opens a chat on the `cloud-v2` harness in `folder` and shows it; its id once open.
  open(folder: string): Promise<string | undefined>;
  /// Sets an option of the chat on screen; the answer's `_meta["cmux.cloud"]`.
  set(configId: string, value: string): Promise<CloudV2Meta | undefined>;
  /// Shows the chat `sessionId`.
  show(sessionId: string): void;
  /// A line for the person (the pane's transient notice).
  notice(text: string): void;
  /// Resolves after `ms`.
  wait(ms: number): Promise<void>;
};

/// How often a running move is asked about, and for how long.
const POLL_MS = 500;
const POLL_LIMIT = 1200;

/// Chats whose Bring Back was refused because the folder here changed: the next Bring Back replaces the local
/// state (the bridge keeps it under a backup ref), as the refusal's words say.
const conflicted = new Set<string>();

/// Move to Cloud or Bring Back on Cloud v2. Answers false when Cloud v2 is off or the move is not its own (the
/// caller then runs the app's move as before); true once it took the move, whatever its end. Failures are said
/// through `notice` in the bridge's words.
export async function cloudV2Offload(kind: OffloadKind, port: CloudV2MovePort): Promise<boolean> {
  if (!port.on()) return false;
  const chat = port.chat();
  const onBridge = chat.harness === CLOUD_V2_HARNESS;
  // Bring Back is for a chat on the bridge; a local chat's Move to Cloud opens one.
  if (kind === "bringBack" && !onBridge) return false;
  try {
    if (kind === "move" && !onBridge) {
      if (!chat.sessionId || !chat.cwd) return false;
      const opened = await port.open(chat.cwd);
      if (!opened) return true;
      await port.set(CLOUD_V2_OPTION.moveFrom, chat.sessionId);
    } else if (kind === "move") {
      await port.set(CLOUD_V2_OPTION.move, "cloud");
    } else {
      const force = chat.sessionId !== undefined && conflicted.delete(chat.sessionId);
      await port.set(CLOUD_V2_OPTION.move, force ? "here_force" : "here");
    }
    const end = await moveEnd(port);
    if (end?.move?.state === "failed") {
      if (end.move.code === "conflict" && kind === "bringBack" && chat.sessionId) conflicted.add(chat.sessionId);
      port.notice([end.move.message, ...(end.move.files ?? []).slice(0, 5)].filter(Boolean).join("\n"));
    } else if (kind === "bringBack" && end?.moved?.place === "local" && end.moved.local) port.show(end.moved.local);
  } catch (error) {
    port.notice(error instanceof Error ? error.message : String(error));
  }
  return true;
}

async function moveEnd(port: CloudV2MovePort): Promise<CloudV2Meta | undefined> {
  for (let asked = 0; asked < POLL_LIMIT; asked += 1) {
    const meta = await port.set(CLOUD_V2_OPTION.move, "status");
    const state = meta?.move?.state;
    if (state !== "moving" && state !== "returning") return meta;
    await port.wait(POLL_MS);
  }
  return undefined;
}

/// The GitHub card's Connect for a Cloud v2 chat: Cloud v2's own connect page (the cmux GitHub App for the team),
/// opened in the browser. Answers false when the chat is not on the bridge (the app's connect runs as before).
export async function cloudV2GitHubConnect(
  port: Pick<CloudV2MovePort, "on" | "chat" | "set"> & { openURL(url: string): void },
): Promise<boolean> {
  if (!port.on() || port.chat().harness !== CLOUD_V2_HARNESS) return false;
  const url = (await port.set(CLOUD_V2_OPTION.github, "connect"))?.github?.connectUrl;
  if (!url || !url.startsWith("https://")) throw new Error("");
  port.openURL(url);
  return true;
}
