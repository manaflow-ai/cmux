/// Cloud as where a new chat runs (Labs, leo-workspace design/cloud-work-mode.md): the environment
/// picker's Cloud row (EnvironmentPicker `runMode` "cloud") makes the chat's first send a
/// `cloud.startChat` to the host (AgentPaneCloudStart). The host takes a Cloud machine sized for
/// the chat, copies the chat's folder there and opens the chat there with this prompt; this tab,
/// which never started a chat, then closes. Nothing asks for a machine, a size or an environment.
/// The host shows the progress and any failure as its own toast, and the chat shows them under the
/// message (CloudStartView, cloudStartProgress.ts); the prompt stays in the composer until the chat
/// opens on the machine.

import { keepCloudLanding, takeCloudLanding, type AutoLanding } from "./autoWhereModel";
import { shownChatFolder } from "./folderlessCloud";
import { isCloneFolder } from "./githubRepos";
import { isAgentHome } from "./sessionList";
import { pickFolder } from "./startFolderModel";
import type { ComposerAttachment } from "./attachments";
import { currentCloudPlan } from "./cloudMachines";
import type { CloudSize } from "./cloudPlans";

/// What the page hands the host. `home`: the chat has no project folder on this Mac, so nothing is
/// copied and the chat starts in the machine's own home folder (cloudStartFolder).
export type CloudStart = {
  task: string;
  autoLanding?: AutoLanding;
  attachments?: ComposerAttachment[];
  cwd?: string;
  home?: boolean;
  harness?: string;
  model?: string;
  /** The Cloud picker made this selection independently of this Mac's selection. */
  cloudOnly?: true;
  /** The permission mode picked before the first send (cloudModePick.ts); none: the machine's own start mode. */
  mode?: string;
  /** The picker's effort for `model`: the machine's agent starts on it (AgentPaneCloudStart `effort`). */
  effort?: string;
  /** The connection the picker's Account menu chose (a route id); none is the family default. The machine's
   *  agent names it to the edge as `x-cmux-connection` (cmux-tui/docs/model-connections.md). */
  account?: string;
  environment?: string;
  machine?: string;
  reservationKey?: string;
  /** A native gesture ticket reserved before waiting for a Cloud machine lease. */
  gestureTicket?: string;
  /** The send again after `cloud.signIn` signed in: the host's kept click authorizes it (cloudSignIn.ts startAfterSignIn). */
  signedIn?: true;
  /** The plan card's Switch to <team>: the host switches to this team (as the team picker does), then starts. */
  team?: string;
  /** This tab's empty local chat, which the start replaces: the host accepts a start from a tab whose
   *  chat is this one, and closes the tab with it once the Cloud chat opens (AgentPaneHandOff). */
  replacesChat?: string;
  /** The largest size the account's plan gives; none: the plan the page last read (`cloudMachine.list`), when active.
   *  The host asks it, its disk grown, for a folder past it that the plan's disk holds (AgentPaneCloudStart `planMax`). */
  planMax?: CloudSize;
};

/// Which folder a Cloud chat starts in: the chat's project on this Mac, copied to the machine, when
/// it has one; else the machine's home folder, with nothing copied (a chat in no project, or one
/// whose folder is home or above it, which is never copied). Leo, 2026-10-31: "whenever i start a
/// chat it should be able to send me to cloud autommatically".
export function cloudStartFolder(project: string | undefined): { cwd: string } | { home: true } {
  // A GitHub repository or a Git URL picked in the folder menu (githubRepos.ts): the machine clones it, nothing is copied.
  if (isCloneFolder(project)) return { cwd: project! };
  const folder = project?.replace(/\/+$/, "");
  // `/`, `/Users`, a home folder: never copied (NewTabScreen's homeOrAbove, CloudMoveFolder isTooBroad).
  if (!folder?.startsWith("/") || /^(?:\/(?:Users|home)(?:\/[^/]+)?)?$/.test(folder)) return { home: true };
  // A no-project chat's private agent-home folder (sessionList.ts isAgentHome) is no project either:
  // never copied.
  if (isAgentHome(folder)) return { home: true };
  // Chief's own home (`~/.cmux/chief/<account>`, BuildIdentity.swift): the folder a tab with "No folder"
  // reports. RED before: a no-folder Cloud start copied it (3,602 files, 1.2 GB, refused as not git).
  if (/\/\.cmux\/chief(?:\/|$)/.test(folder)) return { home: true };
  return { cwd: folder };
}

/// The Cloud start of a new chat sent from its composer: the folder the composer's chip names (the
/// chat's own folder on this Mac, `shownChatFolder`), and with none, `home`, nothing copied. Never a
/// folder the chip does not show: a New Tab page's inherited `cwd` (the host's start folder, which can
/// be any folder the app was launched from) once went as the project of a chip that said "No folder",
/// and its 23 GB copy was asked about instead of starting in the machine's own folder.
/// `summary` is the one the composer draws (App.tsx `composerSnapshot`, a picked folder included).
export function composerCloudStartFolder(
  summary: Parameters<typeof shownChatFolder>[0],
): ReturnType<typeof cloudStartFolder> {
  return cloudStartFolder(shownChatFolder(summary, "local", false));
}

/// The folder chip a New Tab page's Cloud send puts back on the chat composer when it ends without
/// opening its chat (a refusal, a failure): the folder that send named, so the chip says what the
/// start card said and a send from the composer names it again; `""` (No folder) for a start in the
/// machine's home; undefined (the chip unchanged) for a start that named neither. Before, the
/// composer took the prompt back but kept its own chip: the card read "cmuxterm-hq" over a chip
/// reading "No folder" (cmux#63348).
export function cloudPageFolderBack(start: { cwd?: string; home?: boolean }): string | undefined {
  if (start.cwd) return start.cwd;
  return start.home ? "" : undefined;
}

type Native = (method: string, params?: Record<string, unknown>) => Promise<unknown>;

/// The New Tab page's project pick goes to the host on its click (workspace.useFolder), so a Cloud
/// send copies it (#29789): cloud.startChat copies only the pane's own folders. It is attached
/// whenever Cloud may be offered to this new chat (`offerable`), not only once the host answered
/// what the tab already sent (`sandbox.checked`): a pick made while that check was out was never
/// sent, and the Cloud start then failed with pathOutsideRoots. A project folder granted to a tab
/// the check then hands to a run is harmless. Only a folder Cloud would copy (cloudStartFolder);
/// a home or root answer asks nothing here (the local start still asks on Return).
/// `granted` gets the folder and its grant's promise, so a Cloud send of that folder made right
/// after the pick waits for it instead of racing it (cloudFolderGrants).
export function newTabProjectPick(
  callNative: Native,
  offerable: boolean,
  granted?: (cwd: string, grant: Promise<unknown>) => void,
): { onProjectPicked?: (cwd: string) => void } {
  if (!offerable) return {};
  return {
    onProjectPicked: (cwd) => {
      // A GitHub repository is no folder on this Mac: nothing to grant.
      if (!("cwd" in cloudStartFolder(cwd)) || isCloneFolder(cwd)) return;
      const grant = pickFolder(callNative, cwd, () => undefined);
      granted?.(cwd, grant);
    },
  };
}

/// How long a Cloud send waits for its folder's grant (workspace.useFolder) before it goes anyway.
/// A grant that never answers must not hold the composer forever: past this the start goes, and a
/// folder still not granted gets the host's worded "pick the folder" refusal (#34406), with the
/// prompt still in the composer.
export const CLOUD_FOLDER_GRANT_WAIT_MS = 3000;

/// The folder grants the page's Cloud picks made (the composer's Cloud row, the New Tab project
/// pick), by folder as cloudStartFolder spells it. A Cloud start waits for the grant of the folder it
/// sends, never another pick's, and at most `waitMs`. A grant leaves once it settles.
export function cloudFolderGrants(waitMs: number = CLOUD_FOLDER_GRANT_WAIT_MS) {
  const grants = new Map<string, Promise<unknown>>();
  return {
    /// A grant of `cwd` is out. A folder Cloud never copies is never sent, so nothing waits for it.
    granting(cwd: string, grant: Promise<unknown>): void {
      const folder = cloudStartFolder(cwd);
      if (!("cwd" in folder) || isCloneFolder(folder.cwd)) return;
      grants.set(folder.cwd, grant);
      const leave = () => {
        if (grants.get(folder.cwd) === grant) grants.delete(folder.cwd);
      };
      grant.then(leave, leave);
    },
    /// Settles once the grant of `cwd` settles (either way), or after `waitMs`; at once with none.
    /// The timer is cleared when the grant wins, so nothing is left running.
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

/// The pane's Cloud start (App.tsx `startCloud`): one at a time (oneCloudStart), and the host call
/// goes once the grant of the folder it sends has settled or the wait ran out (cloudFolderGrants).
export function grantedCloudStart(
  callNative: (method: string, params?: Record<string, unknown>) => Promise<unknown>,
  grants: CloudFolderGrants,
): (start: CloudStart, key?: string) => Promise<CloudStartAnswer> | undefined {
  return oneCloudStart((method, params) =>
    grants.settled(typeof params.cwd === "string" ? params.cwd : undefined).then(() => callNative(method, params)),
  );
}

/// How long a Cloud start waits for the local start a pick on its page began (``pickedChatCloudCall``).
/// Bounded well under the Send gesture's 30 s life: past it the start goes as it is.
export const PICK_SESSION_WAIT_MS = 8000;

/// A Cloud start from a new chat that holds an agent or model pick (GPT-6.1 Sol picked on a Claude
/// page): that pick started a local session the page never showed, and the host counts it as a chat
/// opened in this tab. The start waits for that session (`pickSession`, bounded) and names it as the
/// chat it replaces, so the host lets the Cloud start go instead of refusing it as "A chat is already
/// starting in this tab" (cmux#45946). A start that already names one, or a page with no pick, goes as is.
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

/// A new chat whose only start is the person's agent or model pick (a harness switch on a page with no
/// chat yet): Cloud is still where it runs. The pick goes with the Cloud start (`heldPick`) and the
/// local session it began is the one the start replaces (``pickedChatCloudCall``).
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

/// The host's answer: ok, or a code with the host's own words when it has them.
/// `retryable`: another try of the same start can help (the machine didn't connect, a copy timed out), so the card offers Retry.
export type CloudStartAnswer =
  | { ok: true }
  | { ok: false; code: string; message?: string; retryable?: boolean; details?: unknown };

/// Keeps the failed first-send prompt in the composer while Cloud account sign-in runs, then
/// resumes it once. Concurrent clicks share one browser callback, and a later click after a
/// successful callback cannot send the prompt a second time.
export type CloudSignInRetry = (() => Promise<boolean>) & { reset: () => void };

export function makeCloudSignInRetry(resume: () => Promise<CloudStartAnswer> | undefined): CloudSignInRetry {
  let inFlight: Promise<boolean> | undefined;
  let resumed = false;
  // A reset (another card) makes an older retry's late answer count for nothing.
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

/// Whether this page's chat runs on another machine: a Cloud machine's (a new tab or split in a Cloud chat's
/// workspace, whose handshake names the machine), an SSH machine's, or a chat whose summary names one. Its
/// new chat already starts on that machine, and the host refuses `cloud.startChat` from it (AgentPaneHandOff
/// `chatIsElsewhere`, CloudStartChat's runner). Offering Cloud there made Enter end in "Cloud isn't available
/// for this chat" instead of starting the chat in this pane (cmux#47679): Cloud is never offered or picked there.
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
/// - `cloud_checking`: the host hasn't said yet what this tab holds (`sandbox.checked`: the
///   handshake's `sandbox.state` read is out, or didn't answer in its 15 s on a busy Mac). The send
///   waits for that answer and then goes by itself (``cloudSendAfterCheck``); it is never refused.
/// - `cloud_chat_starting`: a chat is starting or opening in this tab, so its session would replace
///   the Cloud start: the person opens a new chat for Cloud.
/// Leo 2026-11-10 got "Cloud isn't available for this chat" with no reason and no action for every
/// folder and team: his tab's check hadn't answered yet, the line stayed, and his next Return started.
/// Attachment contents go with the prompt; the native host checks them before provisioning and
/// uploads them before opening the chat. A refused prompt stays in the composer.
export type CloudNotNow = "cloud_checking" | "cloud_chat_starting";
export function cloudPageRefusal(tab: { offerable: boolean; checked: boolean }): CloudNotNow | undefined {
  if (!tab.offerable) return "cloud_chat_starting";
  return tab.checked ? undefined : "cloud_checking";
}

/// Whether the composer still shows what it showed when a Cloud send was held (its raw text and
/// chips), so the send's start may take it out: once the held send goes, a second Return can't send
/// it again. A prompt the person changed meanwhile stays. Compared raw: the send's own text is
/// trimmed and expanded, so it never matches an untouched composer's.
export function heldPromptShown(
  shown: { text: string; attachments: { id: string }[] } | undefined,
  sent: { text: string; attachments: { id: string }[] } | undefined,
): boolean {
  if (!shown || !sent || shown.text !== sent.text || shown.attachments.length !== sent.attachments.length) return false;
  return shown.attachments.every((attachment, index) => attachment.id === sent.attachments[index]?.id);
}

/// The one Cloud send that waits on the tab's check (`cloud_checking`): the newest send replaces an
/// older one, it goes once Cloud is offered, and leaving Cloud (another mode, a chat here, another
/// New Tab) drops it, so a held prompt never starts anywhere the person no longer looks.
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
    /// The check said the send can't go here: it is dropped, and what it carried comes back.
    take(): { prompt: string; cwd?: string } | undefined {
      const carried = held ? what : undefined;
      held = undefined;
      what = undefined;
      return carried;
    },
    /// Cloud is offered now: the held send goes, once. True when one went.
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

/// Whether the composer's agent runs on this Mac, given that the chat itself is this Mac's
/// (`chatLocal`): a new chat with Cloud picked runs its agent on the Cloud machine, whose sign-in the
/// start handles (the login copy, or the machine's own sign-in). This Mac's harness health and sign-in
/// then neither show nor hold Send: a Mac with no agent CLI signed in, whose composer then names a
/// built-in such as UniiChat, kept every Cloud send under "unii isn't signed in", for a harness the
/// start never runs (Cloud composer journey, run 42953585969).
export function composerAgentLocal(chatLocal: boolean, runMode: string | undefined, sessionId?: string | null) {
  return chatLocal && !(runMode === "cloud" && !sessionId);
}

/// Sends `start` to the host and resolves to its answer; never rejects. The host answers once the
/// chat opens on the machine (a new machine boots in minutes), or with why it didn't.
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
  // The mode picked for this start (cloudModePick.ts); the host starts the chat in it on the
  // person's own machine (AgentPaneCloudStart `mode`).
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

/// One start at a time from a page: while one waits on the host (a new machine boots in minutes),
/// another Return starts nothing and says nothing, instead of a second start the host refuses.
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
/// one in-memory web data store (AgentPaneView+Warmup), so it outlives a page reload or a closed tab
/// but not an app relaunch.
export type CloudStartKeyStore = {
  getItem(name: string): string | null;
  setItem(name: string, value: string): void;
};

const CLOUD_START_KEYS = "cmux.cloudStart.keys";
/// A kept key older than this is a new send: the host's ledger has long settled that start.
const CLOUD_START_KEY_TTL_MS = 24 * 60 * 60 * 1000;

/// What makes two sends the same start: the prompt, its chips (by id, name and size, never their
/// bytes), the folder, the agent, the model and the environment. An edited prompt is a new start, and so
/// is a send in another team (the plan card's Switch to <team>): the first team's ledger entry is not its.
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
    // Only a send that switches team names it, so every other start keeps the key it had.
    ...(start.team ? [start.team] : []),
    // A start in another mode is another start; one with no pick keeps the key it had.
    ...(start.mode ? [`mode:${start.mode}`] : []),
    // The same for the picker's effort and account: a start that names neither keeps its key.
    ...(start.effort || start.account ? [start.effort ?? null, start.account ?? null] : []),
  ]);
  // FNV-1a, two 32-bit lanes: a short stable name for the entry, never the prompt itself.
  let a = 0x811c9dc5;
  let b = 0x01000193;
  for (let index = 0; index < text.length; index++) {
    const code = text.charCodeAt(index);
    a = Math.imul(a ^ code, 0x01000193) >>> 0;
    b = Math.imul(b ^ code, 0x811c9dc5) >>> 0;
  }
  return `${a.toString(16).padStart(8, "0")}${b.toString(16).padStart(8, "0")}`;
}

/// The page's store, or none (a page with no `localStorage`, or one that throws): keys then live
/// only as long as the page.
function pageKeyStore(): CloudStartKeyStore | undefined {
  try {
    return typeof localStorage === "undefined" ? undefined : localStorage;
  } catch {
    return undefined;
  }
}

/// One key per start the person asked for (#33493). A retry of a start whose answer was lost or
/// failed (the same prompt sent again from the composer, also after a page reload) reuses its first
/// key, so the host's ledger (cmux-tui `link/start_chat_cli.rs`, keyed by it) reaches the machine
/// that start made or is making instead of creating a second one. The key is forgotten once the
/// start opened its chat, or the cap card sent the prompt here instead; a changed prompt, folder,
/// agent, model or environment is a new start with a new key.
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
  // This page's own keys, so a store that refuses writes still dedupes the retries made here.
  const local: Kept = {};
  const fresh = (entry: { key: string; at: number } | undefined, at: number) =>
    entry && typeof entry.key === "string" && typeof entry.at === "number" && at - entry.at < CLOUD_START_KEY_TTL_MS
      ? entry
      : undefined;
  return {
    /// The key for `start`: the kept one while its start has not opened a chat, else a new one, kept.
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
    /// The start sent with `start` ended in `answer`: one that opened its chat, or whose prompt goes
    /// to a chat on this Mac, is done, and the next send of the same prompt is a new start. A failure
    /// keeps the key: the start may have made its machine, and the retry must reach it.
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

/// The team a Cloud send switches to (the plan card's Switch to <team>). It stays with the start it
/// began, so the card's Retry of that start names the team too and reaches the same start key (its
/// machine and copy); it goes once that start ends in a chat (or on this Mac), or the person leaves
/// Cloud or the chat (`reset`).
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

/// A failure the card already says in the host's words (with Retry when another try can help, or the
/// sign-in's own reason), so the page says nothing more.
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

/// The host's card at the plan's machine cap answered Run on This Mac (CloudMachineCap.runHereCode): no machine was
/// made, and the page sends the kept prompt to a chat on this Mac instead.
export function cloudRunsHere(answer: CloudStartAnswer): boolean {
  return !answer.ok && answer.code === "run_on_this_mac";
}

/// The picker's effort and account for a Cloud start (cmux-tui/docs/model-connections.md, "The picker's
/// model and account in Cloud"): the effort the composer shows, and the chat's route when the Account
/// menu bound one. A route that is not a connection id (acpmux `cloud_model_plane::is_connection_id`) is left out.
/// `machine`: the agent picked for the machine (cloudAgentPick.ts). Its level goes first; this Mac's chat's
/// level goes only for that same agent, never another agent's (cmux#59716).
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
