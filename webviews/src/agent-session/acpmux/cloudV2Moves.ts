/// Cloud v2 (cloudV2.ts) beyond the start: Move to Cloud and Bring Back for a chat, the GitHub card's connect,
/// and the composer's Cloud options of a start (environment, snapshot, variables, a repository with no folder
/// here). Each is asked of the bridge as a config option of the chat named `cloud_...`
/// (cloud-ts/apps/cmux-bridge/src/extras.ts): `session/set_config_option` is the one request of the page's that
/// acpmux passes to a harness, and its answer's `_meta["cmux.cloud"]` says where a move or the GitHub status
/// stands. Off (no `cloud-v2` harness in the catalog) nothing here runs and every call site takes its old path.

import { isSecretEnvName } from "./cloudOptions/envVars";
import type { CloudStart } from "./cloudRun";
import { CLOUD_V2_HARNESS } from "./cloudV2";
import { cloudV2MoveReason, type CloudV2MoveNow } from "./cloudV2Place";
import type { OffloadKind } from "./environments";
import { GIT_URL_FOLDER_PREFIX, githubFolderRepo } from "./githubRepos";
import { translate } from "./i18n";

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
  /// A standby machine for the draft being written (cloudV2Prewarm.ts): `<size>:<agent>`.
  prewarm: "cloud_prewarm",
  /// The person writes this chat's next prompt: its machine, if it sleeps, is woken now (cloudV2TypeWake.ts).
  wake: "cloud_wake",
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
    /// When the bridge was asked for this move: names it among the chat's moves.
    at?: number;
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
  /// Makes the moved chat's folder one this pane may name, before `open` (cloudV2MoveGrant).
  grant?(folder: string): Promise<void>;
  /// Opens a chat on the `cloud-v2` harness in `folder` and shows it; its id once open.
  open(folder: string): Promise<string | undefined>;
  /// After an `open` that gave no chat: takes its failed start off the pane and answers why it failed ("" when it
  /// did not say). Undefined when it did not fail: the person went elsewhere meanwhile.
  dropFailedOpen?(): string | undefined;
  /// Reserves the press that asked for the move for one option set later (`transport.gesture`): the host lets a
  /// `session/set_config_option` through only on the person's press or on the ticket of that exact pick, and the
  /// bridge chat's start spends the press.
  ticket?(configId: string, value: string): Promise<string | undefined>;
  /// Sets an option of the chat on screen (or of `to.sessionId`), with `to.ticket` when the press is spent; the
  /// answer's `_meta["cmux.cloud"]`.
  set(
    configId: string,
    value: string,
    to?: { ticket?: string | undefined; sessionId?: string | undefined },
  ): Promise<CloudV2Meta | undefined>;
  /// The bridge's latest word of the chat on screen, read from the chat's journal: needs no press, so a running
  /// move is followed through it. Without it the move is asked about (`cloud_move status`).
  status?(): Promise<CloudV2Meta | undefined>;
  /// Shows the chat `sessionId`.
  show(sessionId: string): void;
  /// A move that did not happen, in the bridge's words (the pane's transient notice), as the app says its own
  /// refusals. Never a running move's progress or success: those are `report`'s.
  notice(text: string): void;
  /// The move of chat `sessionId` as it stands: running, failed with the bridge's reason, or over (none). Session
  /// Info's machine row is where it shows, and nowhere else (cmux#74299; cloudV2Place.ts).
  report?(sessionId: string, move: CloudV2MoveNow | undefined): void;
  /// Resolves after `ms`.
  wait(ms: number): Promise<void>;
};

/// A local chat's own folder need not be one this pane may name: a chat started elsewhere (the CLI's `--cwd`,
/// another tab) runs in a folder nobody picked here, and the bridge chat's `session/new` there was refused
/// (`transport.path_outside_roots`). Move to Cloud is the person's click on that chat, so its folder is asked of
/// the host as a pick is (`workspace.useFolder`): the click makes it a folder of this pane. The move opens in the
/// chat's folder whatever the host says; a folder it will not grant (the home folder, `/`) is refused at the
/// open as before, with the host's reason.
export async function cloudV2MoveGrant(
  callNative: (action: string, payload?: Record<string, unknown>) => Promise<unknown>,
  cwd: string,
): Promise<void> {
  await callNative("workspace.useFolder", { cwd }).catch(() => undefined);
}

/// How often a running move is asked about, and for how long.
const POLL_MS = 500;
const POLL_LIMIT = 1200;

/// Chats whose Bring Back was refused because the folder here changed: the next Bring Back replaces the local
/// state (the bridge keeps it under a backup ref), as the refusal's words say.
const conflicted = new Set<string>();

/// Shows `sessionId` in the pane and tells the app, whose tab is that chat's from then on. Without the second half the
/// tab stayed the empty Cloud chat's after a move that did not happen: its name, its cloud, and it again on reopening.
export async function cloudV2ShowChat(
  client: { select(sessionId: string): Promise<string | undefined> } | null | undefined,
  sessionId: string,
  persist: (sessionId: string) => Promise<unknown>,
): Promise<void> {
  try {
    const shown = await client?.select(sessionId);
    if (shown) await persist(shown);
  } catch {
    // The chat did not open: the pane says so itself, and the tab stays as it is.
  }
}

/// What is said for a move that did not happen and gave no reason: the row's own title for it.
const notMoved = () => translate("place.move.failed");

/// Move to Cloud or Bring Back on Cloud v2. Answers false when Cloud v2 is off or the move is not its own (the
/// caller then runs the app's move as before); true once it took the move, whatever its end. The move's state goes
/// to `report` (Session Info's machine row): running, then nothing once done, or failed with the bridge's reason
/// and the files a conflict names. A move that did not happen is also said through `notice`, the only sign of it
/// while Session Info is closed (cmux#74299), and one to Cloud leaves the person on the chat they moved.
export async function cloudV2Offload(kind: OffloadKind, port: CloudV2MovePort): Promise<boolean> {
  if (!port.on()) return false;
  const chat = port.chat();
  const onBridge = chat.harness === CLOUD_V2_HARNESS;
  // Bring Back is for a chat on the bridge; a local chat's Move to Cloud opens one.
  if (kind === "bringBack" && !onBridge) return false;
  const startedMs = Date.now();
  // The chat the row is drawn for: the bridge chat once the move opened one.
  let shown = chat.sessionId;
  const report = (move: Omit<CloudV2MoveNow, "kind" | "startedMs"> | undefined) => {
    if (shown) port.report?.(shown, move ? { kind, startedMs, ...move } : undefined);
  };
  /// A move to Cloud that did not happen: the bridge chat opened for it is empty and the chat goes on here, so the
  /// pane shows that one again (unless the person went to another meanwhile) and its row has the Retry.
  const stay = () => {
    if (kind !== "move" || !chat.sessionId || shown === chat.sessionId) return;
    if (port.chat().sessionId === shown) port.show(chat.sessionId);
    shown = chat.sessionId;
  };
  try {
    let asked: CloudV2Meta | undefined;
    if (kind === "move" && !onBridge) {
      if (!chat.sessionId || !chat.cwd) return false;
      report({ state: "moving" });
      // Before anything is awaited: the press is still the person's. The folder's grant and the bridge chat's
      // start both spend it, and the option that names the chat to move was then refused: the bridge chat opened
      // and was never told to move anything (the next prompt started a new Cloud chat with no conversation).
      const ticket = port.ticket?.(CLOUD_V2_OPTION.moveFrom, chat.sessionId);
      await port.grant?.(chat.cwd);
      const opened = await port.open(chat.cwd);
      report(undefined);
      if (!opened) {
        // The bridge chat could not start: the pane goes back to the chat, which was not moved. The failed start's
        // own Retry would have started an empty Cloud chat and moved nothing. Undefined: the person went elsewhere.
        const reason = port.dropFailedOpen?.();
        if (reason === undefined) return true;
        port.show(chat.sessionId);
        const message = reason.trim();
        report({ state: "failed", ...(message ? { message } : {}) });
        port.notice(cloudV2MoveReason({ message }) ?? notMoved());
        return true;
      }
      shown = opened;
      asked = await port.set(CLOUD_V2_OPTION.moveFrom, chat.sessionId, { ticket: await ticket, sessionId: opened });
    } else if (kind === "move") {
      asked = await port.set(CLOUD_V2_OPTION.move, "cloud");
    } else {
      const force = chat.sessionId !== undefined && conflicted.delete(chat.sessionId);
      asked = await port.set(CLOUD_V2_OPTION.move, force ? "here_force" : "here");
    }
    report({ state: "moving" });
    const end = await moveEnd(port, asked);
    if (end?.move?.state === "failed") {
      if (end.move.code === "conflict" && kind === "bringBack" && chat.sessionId) conflicted.add(chat.sessionId);
      const { code, message, files } = end.move;
      report(undefined);
      stay();
      report({
        state: "failed",
        ...(code ? { code } : {}),
        ...(message ? { message } : {}),
        ...(files?.length ? { files } : {}),
      });
      port.notice(cloudV2MoveReason({ message, files }) ?? notMoved());
    } else {
      report(undefined);
      if (kind === "bringBack" && end?.moved?.place === "local" && end.moved.local) port.show(end.moved.local);
    }
  } catch (error) {
    report(undefined);
    stay();
    port.notice((error instanceof Error ? error.message : String(error)).trim() || notMoved());
  }
  return true;
}

/// AutoCloud for a moved chat on the bridge (`cloud_policy`): `auto` lets the bridge move it when this computer
/// sleeps and bring it back when it wakes; `here` and `cloud` pin it. A refusal is said in the bridge's words.
export async function cloudV2SetPolicy(
  policy: "here" | "auto" | "cloud",
  port: Pick<CloudV2MovePort, "on" | "chat" | "set" | "notice">,
): Promise<CloudV2Meta | undefined> {
  if (!port.on() || port.chat().harness !== CLOUD_V2_HARNESS) return undefined;
  try {
    return await port.set(CLOUD_V2_OPTION.policy, policy);
  } catch (error) {
    port.notice(error instanceof Error ? error.message : String(error));
    return undefined;
  }
}

const running = (meta: CloudV2Meta | undefined) => meta?.move?.state === "moving" || meta?.move?.state === "returning";

/// The move's end. `asked`: the bridge's answer to the ask that started it. With `port.status` the end is read from
/// what the bridge tells the chat unasked (its journal), never asked for: each ask needs a press of the person's,
/// and the one press there was is spent, so `cloud_move status` was refused and the move never showed its end.
/// The move is known by its stamp (`move.at`): an earlier move's end in the journal is not this one's.
async function moveEnd(port: CloudV2MovePort, asked: CloudV2Meta | undefined): Promise<CloudV2Meta | undefined> {
  const stamp = asked?.move?.at;
  // The ask answered with a move that is already over (refused at once, or nothing to move).
  if (asked?.move && !running(asked)) return asked;
  const read = port.status && stamp !== undefined ? port.status.bind(port) : undefined;
  for (let polled = 0; polled < POLL_LIMIT; polled += 1) {
    const meta = read ? await read().catch(() => undefined) : await port.set(CLOUD_V2_OPTION.move, "status");
    const current = read ? meta?.move?.at === stamp : true;
    if (current && !running(meta)) return meta;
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
