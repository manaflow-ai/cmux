/// Cloud as where a new chat runs (Labs, leo-workspace design/cloud-work-mode.md): the environment
/// picker's Cloud row (EnvironmentPicker `runMode` "cloud") makes the first send a `cloud.startChat`
/// to the host (AgentPaneCloudStart). The host takes a sized Cloud machine, copies the chat's folder
/// there and opens the chat with this prompt; this tab then closes. Nothing asks for a machine, size
/// or environment. The host toasts progress and failure; the chat shows them under the message
/// (CloudStartView, cloudStartProgress.ts). The prompt stays in the composer until the chat opens.

import { keepCloudLanding, takeCloudLanding, type AutoLanding } from "./autoWhereModel";
import { shownChatFolder } from "./folderlessCloud";
import { isCloneFolder } from "./githubRepos";
import { isAgentHome } from "./sessionList";
import { pickFolder } from "./startFolderModel";
import type { ComposerAttachment } from "./attachments";
import { currentCloudPlan } from "./cloudMachines";
import type { CloudSize } from "./cloudPlans";
import type { CloudEnvVar } from "./cloudOptions/types";

/// What the page hands the host. `home`: the chat has no project folder on this Mac, so nothing is
/// copied and it starts in the machine's home (cloudStartFolder).
export type CloudStart = {
  task: string;
  autoLanding?: AutoLanding;
  attachments?: ComposerAttachment[];
  cwd?: string;
  home?: boolean;
  harness?: string;
  model?: string;
  /** The Cloud picker's selection, made independently of this Mac's. */
  cloudOnly?: true;
  /** Permission mode picked before the first send (cloudModePick.ts); none: the machine's start mode. */
  mode?: string;
  /** The picker's effort for `model` (AgentPaneCloudStart `effort`). */
  effort?: string;
  /** Connection (route id) chosen in the Account menu; none: family default. Sent to the edge as
   *  `x-cmux-connection` (cmux-tui/docs/model-connections.md). */
  account?: string;
  environment?: string;
  machine?: string;
  reservationKey?: string;
  /** Native gesture ticket reserved before waiting for a Cloud machine lease. */
  gestureTicket?: string;
  /** Resend after `cloud.signIn`: the host's kept click authorizes it (cloudSignIn.ts startAfterSignIn). */
  signedIn?: true;
  /** The plan card's Switch to <team>: the host switches team, then starts. */
  team?: string;
  /** This tab's empty local chat, which the start replaces; the host closes the tab once the Cloud chat
   *  opens (AgentPaneHandOff). */
  replacesChat?: string;
  /** Largest size the plan gives; none: the plan last read (`cloudMachine.list`), when active. The host
   *  asks it, disk grown, for a folder past it that the plan's disk holds (AgentPaneCloudStart `planMax`). */
  planMax?: CloudSize;
  /** The Cloud options' machine size (cloudOptions/); none: Settings > Cloud > Default Machine Size. */
  size?: CloudSize;
  /** The Cloud options' snapshot id the machine boots from; none: a fresh machine. */
  snapshot?: string;
  /** The Cloud options' variables, each for the folder or its dependencies (a value or a vault secret's name). */
  envVars?: CloudEnvVar[];
  /** The Cloud options' hosted MCP server ids; none: every server the account has. */
  mcpServers?: string[];
};

/// The variables as the app's `cloud.startChat` takes them: without the page's own `secret` note (types.ts), so
/// what the app is sent, and a start's key, are what they were before the note existed.
export function appEnvVars(vars: readonly CloudEnvVar[]): Omit<CloudEnvVar, "secret">[] {
  return vars.map(({ secret: _secret, ...rest }) => rest);
}

/// Folder a Cloud chat starts in: the chat's Mac project, copied over, else the machine's home with
/// nothing copied (no project, or a folder that is home or above, never copied). Leo, 2026-10-31:
/// "whenever i start a
/// chat it should be able to send me to cloud autommatically".
export function cloudStartFolder(project: string | undefined): { cwd: string } | { home: true } {
  // A GitHub repo or Git URL from the folder menu (githubRepos.ts): the machine clones it, nothing copied.
  if (isCloneFolder(project)) return { cwd: project! };
  const folder = project?.replace(/\/+$/, "");
  // `/`, `/Users`, a home folder: never copied (NewTabScreen homeOrAbove, CloudMoveFolder isTooBroad).
  if (!folder?.startsWith("/") || /^(?:\/(?:Users|home)(?:\/[^/]+)?)?$/.test(folder)) return { home: true };
  // A no-project chat's agent-home folder (sessionList.ts isAgentHome) is never copied.
  if (isAgentHome(folder)) return { home: true };
  // Chief's home (`~/.cmux/chief/<account>`, BuildIdentity.swift) is what a "No folder" tab reports;
  // copying it once took 3,602 files, 1.2 GB, refused as not git.
  if (/\/\.cmux\/chief(?:\/|$)/.test(folder)) return { home: true };
  return { cwd: folder };
}

/// Cloud start folder for a composer send: the folder the chip shows (`shownChatFolder`), else `home`,
/// nothing copied. Never one the chip doesn't show: a New Tab page's inherited `cwd` once went as the
/// project of a "No folder" chip, asking about a 23 GB copy. `summary` is the composer's
/// (App.tsx `composerSnapshot`, picked folder included).
export function composerCloudStartFolder(
  summary: Parameters<typeof shownChatFolder>[0],
): ReturnType<typeof cloudStartFolder> {
  return cloudStartFolder(shownChatFolder(summary, "local", false));
}

/// Folder chip a New Tab Cloud send restores on the composer when it ends without opening a chat: the
/// folder it named, `""` (No folder) for a home start, undefined (unchanged) if neither. Before, the
/// card read "cmuxterm-hq" over a "No folder" chip (cmux#63348).
export function cloudPageFolderBack(start: { cwd?: string; home?: boolean }): string | undefined {
  if (start.cwd) return start.cwd;
  return start.home ? "" : undefined;
}

type Native = (method: string, params?: Record<string, unknown>) => Promise<unknown>;

/// The New Tab project pick goes to the host on click (workspace.useFolder) so a Cloud send copies it
/// (#29789): cloud.startChat copies only the pane's own folders. Attached whenever Cloud may be
/// offered (`offerable`), not only after `sandbox.checked`: a pick made during the check was never
/// sent and the start failed with pathOutsideRoots. Only folders Cloud would copy (cloudStartFolder);
/// home or root asks nothing. `granted` gets the folder and its grant promise so a Cloud send right
/// after the pick waits for it (cloudFolderGrants).
export function newTabProjectPick(
  callNative: Native,
  offerable: boolean,
  granted?: (cwd: string, grant: Promise<unknown>) => void,
): { onProjectPicked?: (cwd: string) => void } {
  if (!offerable) return {};
  return {
    onProjectPicked: (cwd) => {
      // A GitHub repository is no Mac folder: nothing to grant.
      if (!("cwd" in cloudStartFolder(cwd)) || isCloneFolder(cwd)) return;
      const grant = pickFolder(callNative, cwd, () => undefined);
      granted?.(cwd, grant);
    },
  };
}

/// Max wait for a Cloud send's folder grant (workspace.useFolder) before it goes anyway. A grant that
/// never answers must not hold the composer; an ungranted folder gets the host's "pick the folder"
/// refusal (#34406), prompt kept.
export const CLOUD_FOLDER_GRANT_WAIT_MS = 3000;

/// Folder grants made by the page's Cloud picks (composer Cloud row, New Tab pick), keyed as
/// cloudStartFolder spells it. A start waits only for its own folder's grant, at most `waitMs`. A
/// settled grant is removed.
export function cloudFolderGrants(waitMs: number = CLOUD_FOLDER_GRANT_WAIT_MS) {
  const grants = new Map<string, Promise<unknown>>();
  return {
    /// A grant of `cwd` is out. Folders Cloud never copies are never sent, so nothing waits.
    granting(cwd: string, grant: Promise<unknown>): void {
      const folder = cloudStartFolder(cwd);
      if (!("cwd" in folder) || isCloneFolder(folder.cwd)) return;
      grants.set(folder.cwd, grant);
      const leave = () => {
        if (grants.get(folder.cwd) === grant) grants.delete(folder.cwd);
      };
      grant.then(leave, leave);
    },
    /// Settles when the grant of `cwd` settles (either way) or after `waitMs`; at once with none. The
    /// timer is cleared when the grant wins.
    settled(cwd: string | undefined): Promise<void> {
      const grant = cwd ? grants.get(cwd) : undefined;
      if (!grant) return Promise.resolve();
      return new Promise<void>((resolve) => {
        const timer = setTimeout(resolve, waitMs);
        const done = () => {
          clearTimeout(timer);
          resolve();
        };
        grant.then(done, done);
      });
    },
  };
}

export type CloudFolderGrants = ReturnType<typeof cloudFolderGrants>;

/// The pane's Cloud start (App.tsx `startCloud`): one at a time (oneCloudStart); the host call goes
/// once its folder's grant settled or the wait ran out (cloudFolderGrants).
export function grantedCloudStart(
  callNative: (method: string, params?: Record<string, unknown>) => Promise<unknown>,
  grants: CloudFolderGrants,
): (start: CloudStart, key?: string) => Promise<CloudStartAnswer> | undefined {
  return oneCloudStart((method, params) =>
    grants.settled(typeof params.cwd === "string" ? params.cwd : undefined).then(() => callNative(method, params)),
  );
}

/// Max wait for the local start a pick began (``pickedChatCloudCall``); well under the Send gesture's
/// 30 s life, then the start goes as is.
export const PICK_SESSION_WAIT_MS = 8000;

/// Cloud start from a new chat holding an agent or model pick (GPT-6.1 Sol on a Claude page): the pick
/// started an unseen local session that the host counts as a chat in this tab. The start waits for it
/// (`pickSession`, bounded) and names it as the chat it replaces, avoiding "A chat is already starting
/// in this tab" (cmux#45946). A start already naming one, or with no pick, goes as is.
export function pickedChatCloudCall(
  call: (method: string, params?: Record<string, unknown>) => Promise<unknown>,
  pickSession: (timeoutMs: number) => Promise<string | undefined>,
): (method: string, params?: Record<string, unknown>) => Promise<unknown> {
  return async (method, params = {}) => {
    if (method !== "cloud.startChat" || typeof params.replacesChat === "string") return call(method, params);
    const picked = await pickSession(PICK_SESSION_WAIT_MS);
    return call(method, picked ? { ...params, replacesChat: picked } : params);
  };
}

/// A new chat whose only start is an agent or model pick (harness switch, no chat yet) still runs in
/// Cloud: the pick goes with the start (`heldPick`) and its local session is the one replaced
/// (``pickedChatCloudCall``).
export function pickOnlyNewChat(page: {
  fresh: boolean;
  sessionId?: string;
  summarySessionId?: string;
  switching: boolean;
  selectionPending: boolean;
  quick: boolean;
}): boolean {
  return (
    page.fresh && !page.sessionId && !page.summarySessionId && page.switching && !page.selectionPending && !page.quick
  );
}

/// The host's answer: ok, or a code with the host's words. `retryable`: retrying can help (machine
/// didn't connect, copy timed out), so the card offers Retry.
export type CloudStartAnswer =
  | { ok: true }
  | { ok: false; code: string; message?: string; retryable?: boolean; details?: unknown };

/// Keeps the failed first-send prompt in the composer during Cloud sign-in, then resumes it once.
/// Concurrent clicks share one browser callback; a later click can't send it twice.
export type CloudSignInRetry = (() => Promise<boolean>) & { reset: () => void };

export function makeCloudSignInRetry(resume: () => Promise<CloudStartAnswer> | undefined): CloudSignInRetry {
  let inFlight: Promise<boolean> | undefined;
  let resumed = false;
  // A reset (another card) voids an older retry's late answer.
  let epoch = 0;
  const retry = (() => {
    if (resumed) return Promise.resolve(false);
    if (inFlight) return inFlight;
    const started = resume();
    if (!started) return Promise.resolve(false);
    const mine = epoch;
    const attempt = started
      .then((answer) => {
        if (mine !== epoch || !answer.ok || resumed) return false;
        resumed = true;
        return true;
      })
      .catch(() => false)
      .finally(() => {
        if (inFlight === attempt) inFlight = undefined;
      });
    inFlight = attempt;
    return attempt;
  }) as CloudSignInRetry;
  retry.reset = () => {
    epoch += 1;
    inFlight = undefined;
    resumed = false;
  };
  return retry;
}

/// Whether this page's chat runs on another machine (Cloud machine via handshake, SSH, or a summary
/// naming one). New chats already start there and the host refuses `cloud.startChat` from it
/// (AgentPaneHandOff `chatIsElsewhere`, CloudStartChat). Offering Cloud made Enter end in "Cloud isn't
/// available for this chat" (cmux#47679): never offered or picked there.
export function pageOnOtherMachine(page: {
  cloudMachineID?: string | undefined;
  origin?: string | undefined;
  summary?: { peer?: string | undefined; hostKind?: string | undefined } | undefined;
}): boolean {
  return (
    page.cloudMachineID !== undefined ||
    page.origin === "remote" ||
    page.origin === "peer" ||
    Boolean(page.summary?.peer) ||
    page.summary?.hostKind === "cloud"
  );
}

/// Why Cloud can't start from this tab yet, before anything goes to the host:
/// - `cloud_checking`: the host hasn't said what this tab holds (`sandbox.checked`: the `sandbox.state`
///   read is out or took over 15 s). The send waits and then goes itself (``cloudSendAfterCheck``).
/// - `cloud_chat_starting`: a chat is starting in this tab and its session would replace the Cloud
///   start: open a new chat for Cloud.
/// Leo 2026-11-10 got a reasonless "Cloud isn't available for this chat" because his tab's check
/// hadn't answered. Attachments go with the prompt; the host checks and uploads them. A refused prompt
/// stays in the composer.
export type CloudNotNow = "cloud_checking" | "cloud_chat_starting";
export function cloudPageRefusal(tab: { offerable: boolean; checked: boolean }): CloudNotNow | undefined {
  if (!tab.offerable) return "cloud_chat_starting";
  return tab.checked ? undefined : "cloud_checking";
}

/// Whether the composer still shows what it showed when a Cloud send was held (raw text and chips),
/// so the start may clear it and a second Return can't resend. An edited prompt stays. Compared raw:
/// the send's text is trimmed and expanded.
export function heldPromptShown(
  shown: { text: string; attachments: { id: string }[] } | undefined,
  sent: { text: string; attachments: { id: string }[] } | undefined,
): boolean {
  if (!shown || !sent || shown.text !== sent.text || shown.attachments.length !== sent.attachments.length) return false;
  return shown.attachments.every((attachment, index) => attachment.id === sent.attachments[index]?.id);
}

/// The one Cloud send waiting on the tab's check (`cloud_checking`): a newer send replaces it, it goes
/// once Cloud is offered, and leaving Cloud (other mode, a chat here, another New Tab) drops it.
export function cloudSendAfterCheck() {
  let held: (() => void) | undefined;
  let what: { prompt: string; cwd?: string } | undefined;
  return {
    /// `prompt` and `cwd`: what the send carries, for a refusal's New Cloud chat (``take``).
    hold(send: () => void, carried?: { prompt: string; cwd?: string }) {
      held = send;
      what = carried;
    },
    waiting: () => held !== undefined,
    /// The check refused: the held send is dropped and what it carried comes back.
    take(): { prompt: string; cwd?: string } | undefined {
      const carried = held ? what : undefined;
      held = undefined;
      what = undefined;
      return carried;
    },
    /// Cloud is offered: the held send goes, once. True if one went.
    offered(): boolean {
      const send = held;
      held = undefined;
      what = undefined;
      send?.();
      return send !== undefined;
    },
    drop() {
      held = undefined;
      what = undefined;
    },
  };
}

/// Whether the composer's agent runs on this Mac, given `chatLocal`: a new chat with Cloud picked runs
/// its agent on the machine, whose sign-in the start handles. This Mac's harness health then neither
/// shows nor holds Send: a Mac with a built-in such as UniiChat unsigned kept every Cloud send under
/// "unii isn't signed in" (Cloud composer journey, run 42953585969).
export function composerAgentLocal(chatLocal: boolean, runMode: string | undefined, sessionId?: string | null) {
  return chatLocal && !(runMode === "cloud" && !sessionId);
}

/// Sends `start` to the host; resolves to its answer, never rejects. The host answers once the chat
/// opens on the machine (a new one boots in minutes), or says why not.
export async function startCloudChat(
  call: (method: string, params: Record<string, unknown>) => Promise<unknown>,
  start: CloudStart,
  key: string = crypto.randomUUID(),
): Promise<CloudStartAnswer> {
  const params: Record<string, unknown> = { task: start.task, key };
  if (start.attachments?.length) params.attachments = start.attachments;
  if (start.cwd) params.cwd = start.cwd;
  else if (start.home) params.home = true;
  if (start.harness) params.harness = start.harness;
  if (start.model) params.model = start.model;
  if (start.cloudOnly) params.cloudOnly = true;
  // Mode picked for this start (cloudModePick.ts); the host starts the chat in it (AgentPaneCloudStart `mode`).
  if (start.mode) params.mode = start.mode;
  if (start.effort) params.effort = start.effort;
  if (start.account) params.account = start.account;
  if (start.environment) params.environment = start.environment;
  if (start.machine) params.machine = start.machine;
  if (start.reservationKey) params.reservationKey = start.reservationKey;
  if (start.gestureTicket) params.gestureTicket = start.gestureTicket;
  if (start.signedIn) params.signedIn = true;
  if (start.team) params.team = start.team;
  if (start.replacesChat) params.replacesChat = start.replacesChat;
  const plan = currentCloudPlan();
  const planMax = start.planMax ?? (plan.state === "active" ? plan.maxSize : null);
  if (planMax) params.planMax = planMax;
  if (start.size) params.size = start.size;
  if (start.snapshot) params.snapshot = start.snapshot;
  if (start.envVars?.length) params.envVars = appEnvVars(start.envVars);
  if (start.mcpServers) params.mcpServers = start.mcpServers;
  if (start.autoLanding) {
    keepCloudLanding(start.autoLanding, key);
    params.autoPlaced = true;
  }
  try {
    await call("cloud.startChat", params);
    return { ok: true };
  } catch (error) {
    if (start.autoLanding) takeCloudLanding(key);
    const { code, message, userMessage, retryable, details } = (error ?? {}) as {
      code?: unknown;
      message?: unknown;
      userMessage?: unknown;
      retryable?: unknown;
      details?: unknown;
    };
    const words = typeof userMessage === "string" ? userMessage : typeof message === "string" ? message : undefined;
    return {
      ok: false,
      code: typeof code === "string" && code ? code : "unavailable",
      ...(words ? { message: words } : {}),
      ...(retryable === true ? { retryable: true } : {}),
      ...(details !== undefined && details !== null ? { details } : {}),
    };
  }
}

/// One start at a time per page: while one waits on the host (new machines boot in minutes), another
/// Return does nothing instead of a second start the host refuses.
export function oneCloudStart(
  call: (method: string, params: Record<string, unknown>) => Promise<unknown>,
): (start: CloudStart, key?: string) => Promise<CloudStartAnswer> | undefined {
  let waiting = false;
  return (start, key) => {
    if (waiting) return undefined;
    waiting = true;
    return startCloudChat(call, start, key).finally(() => {
      waiting = false;
    });
  };
}

/// Where a Cloud start's key is kept between sends: the page's `localStorage`. The agent panes share
/// one in-memory web data store (AgentPaneView+Warmup): survives reload or tab close, not relaunch.
export type CloudStartKeyStore = {
  getItem(name: string): string | null;
  setItem(name: string, value: string): void;
};

const CLOUD_START_KEYS = "cmux.cloudStart.keys";
/// A kept key older than this is a new send: the host's ledger has settled that start.
const CLOUD_START_KEY_TTL_MS = 24 * 60 * 60 * 1000;

/// What makes two sends the same start: prompt, chips (id, name, size, never bytes), folder, agent,
/// model, environment. An edited prompt or another team (plan card's Switch to <team>) is a new start.
export function cloudStartFingerprint(start: CloudStart): string {
  const chips = (start.attachments ?? []).map((chip) => [chip.id, chip.kind, chip.name, chip.size]);
  const text = JSON.stringify([
    start.task,
    chips,
    start.cwd ?? null,
    start.home === true,
    start.harness ?? null,
    start.model ?? null,
    start.environment ?? null,
    ...(start.machine ? [`machine:${start.machine}`] : []),
    // Only a team-switching send names it, so other starts keep their key.
    ...(start.team ? [start.team] : []),
    // Another mode is another start; no pick keeps the old key.
    ...(start.mode ? [`mode:${start.mode}`] : []),
    // Same for effort and account: naming neither keeps the key.
    ...(start.effort || start.account ? [start.effort ?? null, start.account ?? null] : []),
    // The Cloud options: another size, snapshot, variables or servers is another start; none keeps the key.
    ...(start.size ? [`size:${start.size}`] : []),
    ...(start.snapshot ? [`snapshot:${start.snapshot}`] : []),
    ...(start.envVars?.length ? [`env:${JSON.stringify(appEnvVars(start.envVars))}`] : []),
    ...(start.mcpServers ? [`mcp:${start.mcpServers.join(",")}`] : []),
  ]);
  // FNV-1a over two 32-bit lanes: a short stable name for the entry, never the prompt.
  let a = 0x811c9dc5;
  let b = 0x01000193;
  for (let index = 0; index < text.length; index++) {
    const code = text.charCodeAt(index);
    a = Math.imul(a ^ code, 0x01000193) >>> 0;
    b = Math.imul(b ^ code, 0x811c9dc5) >>> 0;
  }
  return `${a.toString(16).padStart(8, "0")}${b.toString(16).padStart(8, "0")}`;
}

/// The page's store, or none if `localStorage` is missing or throws; keys then last only as long as the page.
function pageKeyStore(): CloudStartKeyStore | undefined {
  try {
    return typeof localStorage === "undefined" ? undefined : localStorage;
  } catch {
    return undefined;
  }
}

/// One key per start the person asked for (#33493). A retry of a start whose answer was lost or failed (same prompt, even after a reload) reuses its key, so the host's ledger (cmux-tui `link/start_chat_cli.rs`) reaches the machine already made or being made instead of creating a second.
/// The key is forgotten once the start opened its chat or the cap card sent the prompt here. A changed prompt, folder, agent, model or environment is a new start.
export function cloudStartKeys(
  store: CloudStartKeyStore | undefined = pageKeyStore(),
  now: () => number = Date.now,
  newKey: () => string = () => crypto.randomUUID(),
) {
  type Kept = Record<string, { key: string; at: number }>;
  const read = (): Kept => {
    if (!store) return {};
    try {
      const value = JSON.parse(store.getItem(CLOUD_START_KEYS) ?? "{}") as unknown;
      return value && typeof value === "object" && !Array.isArray(value) ? (value as Kept) : {};
    } catch {
      return {};
    }
  };
  const write = (kept: Kept) => {
    if (!store) return;
    try {
      store.setItem(CLOUD_START_KEYS, JSON.stringify(kept));
    } catch {
      // A full or refused store keeps nothing: the key still holds for this page's retries below.
    }
  };
  // Local keys, so a store that refuses writes still dedupes retries made here.
  const local: Kept = {};
  const fresh = (entry: { key: string; at: number } | undefined, at: number) =>
    entry && typeof entry.key === "string" && typeof entry.at === "number" && at - entry.at < CLOUD_START_KEY_TTL_MS
      ? entry
      : undefined;
  return {
    /// The kept key while its start has not opened a chat, else a new kept one.
    keyFor(start: CloudStart): string {
      const at = now();
      const name = cloudStartFingerprint(start);
      const kept = read();
      const found = fresh(kept[name], at) ?? fresh(local[name], at);
      const key = found?.key ?? newKey();
      for (const [other, entry] of Object.entries(kept)) if (!fresh(entry, at)) delete kept[other];
      kept[name] = { key, at: found?.at ?? at };
      local[name] = kept[name];
      write(kept);
      return key;
    },
    /// A start that opened its chat, or whose prompt goes to a chat on this Mac, is done; the next send of the same prompt is new. A failure keeps the key: the machine may exist, and the retry must reach it.
    ended(start: CloudStart, answer: CloudStartAnswer) {
      if (!answer.ok && !cloudRunsHere(answer)) return;
      const name = cloudStartFingerprint(start);
      const kept = read();
      delete kept[name];
      delete local[name];
      write(kept);
    },
  };
}

/// The team a Cloud send switches to (the plan card's Switch to <team>). It stays with its start, so the card's Retry names the same team and start key. It clears when that start ends in a chat (or on this Mac), or on `reset` (leaving Cloud or the chat).
export function cloudStartTeam() {
  let team: string | undefined;
  return {
    pick(id: string) {
      team = id;
    },
    forSend(): string | undefined {
      return team;
    },
    ended(answer: CloudStartAnswer) {
      if (answer.ok || cloudRunsHere(answer)) team = undefined;
    },
    reset() {
      team = undefined;
    },
  };
}

/// A failure the card already states in the host's words (with Retry if useful, or the sign-in reason), so the page adds nothing.
export function cloudStartSaid(answer: CloudStartAnswer): boolean {
  return (
    !answer.ok &&
    [
      "cloud_start_failed",
      "cloud_plan_required",
      "cloud_chat_already_started",
      "cloud_prompt_changed",
      "cloud_setup_required",
    ].includes(answer.code)
  );
}

/// The host's cap card answered Run on This Mac (CloudMachineCap.runHereCode): no machine was made; the page sends the kept prompt to a chat on this Mac.
export function cloudRunsHere(answer: CloudStartAnswer): boolean {
  return !answer.ok && answer.code === "run_on_this_mac";
}

/// The picker's effort and account for a Cloud start (cmux-tui/docs/model-connections.md, "The picker's model and account in Cloud"): the composer's effort, and the chat's route if the Account menu bound one. A route that is not a connection id (acpmux `cloud_model_plane::is_connection_id`) is dropped.
/// `machine`: the agent picked for the machine (cloudAgentPick.ts). Its level goes first; this Mac's chat level only for that same agent (cmux#59716).
export function cloudPickExtras(
  summary: { effort?: string; route?: string; harness?: string } | undefined,
  machine?: { harness: string; effort?: string },
): {
  effort?: string;
  account?: string;
} {
  const picked = machine?.effort ?? (machine && machine.harness !== summary?.harness ? undefined : summary?.effort);
  const effort = picked && picked !== "default" && picked.length <= 128 ? picked : undefined;
  const account = summary?.route && /^[A-Za-z0-9._:@-]{1,128}$/.test(summary.route) ? summary.route : undefined;
  return { ...(effort ? { effort } : {}), ...(account ? { account } : {}) };
}
