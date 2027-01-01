/// Cloud v2 (cloud-ts/, experimental) as what a Cloud pick starts. Off unless this computer's acpmux lists the
/// `cloud-v2` harness: the bridge profile `cmux-cloud-v2 enable` writes (cloud-ts/apps/cmux-bridge). With it listed,
/// a new chat's Cloud send (the composer's Cloud or Auto pick, a page's Cloud send) starts a chat on that harness
/// instead of `cloud.startChat`: the bridge makes the Cloud v2 thread with the first prompt and the chat streams as
/// any acpmux chat does. Without it every call below passes through untouched, and Cloud runs as it always has.
/// The map of both paths is cloud-ts/docs/composer-integration.md.

import type { ComposerAttachment } from "./attachments";
import type { CloudMachine } from "./cloudMachines";
import type { CloudStart, CloudStartAnswer } from "./cloudRun";
import { cloudV2MachineOption, cloudV2MachinePick, setCloudV2MachinePick } from "./cloudV2Machines";
import { cloudV2StartOptions, CLOUD_V2_OPTION } from "./cloudV2Moves";
import { isCloneFolder } from "./githubRepos";
import { cloudStartMode } from "./harnessModes";
import type { StringKey } from "./i18n";
import { cachedStartMode } from "./startMode";

/// The harness id the bridge's profile carries (cloud-ts/apps/cmux-bridge/src/config.ts `HARNESS_ID`).
export const CLOUD_V2_HARNESS = "cloud-v2";

/// The bridge's config option for the machine size (cloud-ts/apps/cmux-bridge/src/bridge.ts `OPTION`).
export const CLOUD_V2_SIZE_OPTION = "cloud_machine_size";
/// Its effort option.
export const CLOUD_V2_EFFORT_OPTION = "effort";

/// The agents a Cloud v2 machine runs; any other Cloud pick starts the bridge's default.
const isCloudV2Agent = (name: string): boolean => name === "claude" || name === "codex";
const LOOPBACK_REPO_RE =
  /https?:\/\/(?:127\.0\.0\.1|localhost|\[::1\])(?::\d+)?\/([\w.-]+\/[\w.-]+?)(?:\.git)?\/?(?=$|[^\w./-])/g;
const TERMINAL_HOME_RE = /^(?:\/home\/[^/]+|\/root|\/Users\/[^/]+|~)$/;
const TERMINAL_CHATS_RE = /\/chats\/[^/]+$/;
const HTTP_URL_RE = /^https?:\/\//i;
/// Every agent id the bridge may put before a model id (cloud-ts/apps/cmux-bridge/src/bridge.ts `AGENTS`): the
/// chat's own list never shows another's ("Gemini CLI default" in a Claude chat's list, 2026-12-06).
const CLOUD_V2_LISTED_AGENTS = new Set([
  "echo",
  "claude",
  "codex",
  "gemini",
  "opencode",
  "pi",
  "cursor",
  "antigravity",
  "hermes",
  "openclaw",
  "muse",
]);

/// Whether Cloud v2 is on: acpmux's catalog lists the bridge harness.
export function cloudV2On(catalog: readonly { id: string }[] | undefined): boolean {
  if (!catalog) return false;
  for (let i = 0; i < catalog.length; i += 1) {
    if (catalog[i]!.id === CLOUD_V2_HARNESS) return true;
  }
  return false;
}

/// The bridge's model id for a Cloud pick: `<agent>/<model>`, the agent alone (`<agent>/default`) when the pick
/// names no model. The bridge reads the agent from it, so the machine runs what the chips show. A pick of an agent
/// Cloud v2 does not run names nothing: the bridge's default starts.
export function cloudV2Model(harness: string | undefined, family: string | undefined, model: string | undefined) {
  const agent =
    family !== undefined && isCloudV2Agent(family)
      ? family
      : harness !== undefined && isCloudV2Agent(harness)
        ? harness
        : undefined;
  return agent ? `${agent}/${model || "default"}` : undefined;
}

/// What the start needs from the pane: its harness switch and client (App.tsx wires it).
export type CloudV2Port = {
  /// Whether this build has Cloud (`cloudV2On` of the catalog drawn now).
  on(): boolean;
  /// The harness family of a catalog entry (`claude-sr` is `claude`), if known.
  family(harness: string): string | undefined;
  /// Whether Cloud let the opened chat's start in (App.tsx reads the chat's `_meta["cmux.cloud"]`): the bridge's
  /// refusal (no sign-in, no plan, a size or a limit of the plan), or undefined once it is let in. Absent: never asked.
  admitted?(sessionId: string): Promise<CloudV2Refusal | undefined>;
  /// Resolves the Cloud environment id synchronously from the pane's preloaded cache when the start
  /// didn't pin an explicit environment (matches the chat's folder/repo to Settings > Environments).
  resolveEnvironment?(cwd: string | undefined, repo: string | undefined): string | undefined;
  /// Starts a new chat on `harness`, shows it and sends `prompt` there (HarnessSwitch `switchTo`, `pickMode`, then
  /// `send`: the switch holds the prompt and sends it to the chat it opened, after the picks). The chat's session
  /// once open, else why not, in the switch's words.
  open(
    harness: string,
    folder: string | null,
    picks: { model?: string; mode?: string; options: Record<string, string> },
    prompt: { text: string; attachments: ComposerAttachment[] },
  ): Promise<{ sessionId: string } | { error?: string }>;
};

type StartCloud = (start: CloudStart, key?: string) => Promise<CloudStartAnswer> | undefined;

/// The pane's Cloud start: it opens a chat on the bridge harness and sends the prompt there. One start at a time.
/// A build whose acpmux lists no bridge has no Cloud: the start ends `cloud_start_failed`.
///
/// The answer is what the page's card, prompt hand-back and Retry read (cloudRun.ts `CloudStartAnswer`): ok once
/// the chat is open and the prompt sent (the card then waits for the chat's first row, cloudStartOpened.ts), else
/// `cloud_start_failed` with the reason.
export function cloudV2Start(port: CloudV2Port): StartCloud {
  let waiting = false;
  return (request) => {
    if (!port.on()) return Promise.resolve({ ok: false, code: "cloud_start_failed" });
    if (waiting) return undefined;
    waiting = true;
    return runCloudV2(request, port).finally(() => {
      waiting = false;
    });
  };
}

async function runCloudV2(request: CloudStart, port: CloudV2Port): Promise<CloudStartAnswer> {
  const options: Record<string, string> = cloudV2StartOptions(request);
  // One of the person's own machines picked in the machine list (cloudV2Machines.ts): the chat starts there, in
  // the folder on it if one was picked, and nothing of this computer is brought.
  const machine = cloudV2MachinePick();
  if (machine) options[CLOUD_V2_OPTION.machine] = cloudV2MachineOption(machine);
  if (request.effort) options[CLOUD_V2_EFFORT_OPTION] = request.effort;
  if (request.size) options[CLOUD_V2_SIZE_OPTION] = request.size;
  const model = cloudV2Model(
    request.harness,
    request.harness ? port.family(request.harness) : undefined,
    request.model,
  );
  // The mode the composer's Mode chip showed: the person's pick, else Cloud's start mode for the agent, as the chip
  // names it (ComposerPickers `cloudStart`: Claude Code's Auto under full access, its asking mode when new chats
  // ask). The current Cloud's machine starts a chat with no pick in that same mode; the bridge has no such default,
  // and this computer's acpmux put a chat with none in its highest mode (Bypass permissions).
  const mode = request.mode ?? cloudV2StartMode(model, request.cwd);
  const folder = request.cwd && !isCloneFolder(request.cwd) && !machine?.folder && !machine?.home ? request.cwd : null;
  if (!options[CLOUD_V2_OPTION.environment] && port.resolveEnvironment) {
    const resolved = port.resolveEnvironment(folder ?? undefined, options[CLOUD_V2_OPTION.repo]);
    if (resolved) options[CLOUD_V2_OPTION.environment] = resolved;
  }
  // No folder picked (`null`): the port opens the chat in no project (the host's agent-home folder), which the
  // bridge never brings. No option says so: the app asks the person to confirm every option but model and effort.
  try {
    const opened = await port.open(
      CLOUD_V2_HARNESS,
      // The chat's folder on this Mac: the bridge brings it to the machine (its git state, uncommitted work and
      // files .gitignore lets through) as the thread's working folder. A repository picked with no folder here
      // (githubRepos.ts) has no way to the bridge (composer-integration.md, "needs from v2"): that chat starts in
      // the machine's own folder.
      folder,
      { ...(model ? { model } : {}), ...(mode ? { mode } : {}), options },
      { text: request.task, attachments: request.attachments ?? [] },
    );
    if (!("sessionId" in opened))
      return {
        ok: false,
        code: "cloud_start_failed",
        ...(opened.error ? { message: opened.error } : {}),
        retryable: true,
      };
    // The chat's chip names this model until the bridge reports one (`cloudV2PendingChip`).
    rememberCloudV2Model(model);
    // The pick was this start's: the next new chat starts on a fresh machine unless one is picked again.
    setCloudV2MachinePick(undefined);
    // The bridge asks Cloud's plan gates before anything else: a refusal is this start's answer, in the code the
    // current Cloud answers with, so the card draws the same sign-in, plans or size state and keeps the prompt.
    const refusal = await port.admitted?.(opened.sessionId).catch(() => undefined);
    if (refusal) return cloudV2RefusalAnswer(refusal);
    return { ok: true };
  } catch (error) {
    const message = error instanceof Error ? error.message : typeof error === "string" ? error : undefined;
    return {
      ok: false,
      code: "cloud_start_failed",
      ...(message ? { message } : {}),
      retryable: true,
    };
  }
}

/// A start Cloud v2 refused by a rule (cloud-ts/packages/protocol/src/ext/plan.ts `Refusal`), as the bridge says it
/// on the chat: `not_signed_in`, `cloud_plan_required`, `cloud_size_locked`, `cloud_machine_limit`,
/// `cloud_saved_limit`, `cloud_hours_exhausted`, `cloud_plan_unavailable`.
export type CloudV2Refusal = {
  code: string;
  message?: string;
  details?: Record<string, unknown>;
};

/// Refusals a later try can pass with nothing bought: a machine paused or deleted, or the plan read again.
const RETRYABLE_REFUSALS: ReadonlySet<string> = new Set([
  "cloud_machine_limit",
  "cloud_saved_limit",
  "cloud_plan_unavailable",
  "cloud_size_locked",
]);

/// A Cloud machine clones through its own loopback proxy (`http://127.0.0.1:<port>/<owner>/<name>`), and git's
/// failure names that remote. The person asked for the GitHub repository: the words name it.
export function cloudV2RepositoryWords(words: string): string {
  if (!words.includes("://")) return words;
  return words.replace(LOOPBACK_REPO_RE, "github.com/$1");
}

/// The refusal as `cloud.startChat` would answer it (cloudRun.ts CloudStartAnswer): the page's card reads the code
/// and details exactly as it does the current Cloud's (cloudStartProgress.ts `cloudStartEnded`).
export function cloudV2RefusalAnswer(refusal: CloudV2Refusal): CloudStartAnswer {
  return {
    ok: false,
    code: refusal.code,
    ...(refusal.message ? { message: cloudV2RepositoryWords(refusal.message) } : {}),
    // Cloud v2 refuses a size the person picked, never one a folder needs: the card says so (cloudPlans.ts).
    ...(refusal.code === "cloud_size_locked"
      ? { details: { ...refusal.details, picked: true } }
      : refusal.details
        ? { details: refusal.details }
        : {}),
    ...(RETRYABLE_REFUSALS.has(refusal.code) ? { retryable: true } : {}),
  };
}

/// The mode a v2 start that picked none goes in: Cloud's start mode for the agent `model` names (harnessModes.ts
/// `cloudStartMode`, read with this computer's start level for that agent, as the chip reads it). None for an agent
/// with no known menu: the machine decides.
export function cloudV2StartMode(model: string | undefined, cwd?: string): string | undefined {
  const agent = cloudV2Agent(model);
  return agent ? cloudStartMode(agent, agent, cachedStartMode(agent, cwd))?.id : undefined;
}

// ---- A Cloud v2 chat on the page ----
// acpmux runs a v2 chat as a session of the bridge harness on this computer, so its summary says `local` and its
// harness `cloud-v2`. The person picked Cloud and an agent: the page draws that (the Cloud machine chip, the
// agent's own name and models, the start card's steps, the machine's terminal), never a local chat on an agent
// called "Cloud v2". With Cloud v2 off no chat has that harness and every function here returns its input.

/// What the bridge says about a chat's thread: `_meta["cmux.cloud"]` on its `session_info_update`s
/// (cloud-ts/apps/cmux-bridge/src/bridge.ts `meta`).
export type CloudV2Meta = {
  threadId?: string;
  machineId?: string;
  /// The stage the thread's start is in (`machine`, `clone`, `folder`, `setup`, `harness`); unset once it runs.
  stage?: string;
  /// The thread's status as the control plane last said it (`starting`, `running`, `idle`, `paused`).
  status?: string;
  /// The machine's size (`sm`, `md`, ...) with its vCPUs, memory and disk, as the bridge knows them.
  size?: CloudV2Size;
  /// The command that opens the machine's shell in a terminal (`cmux-cloud-v2 term --session ID`).
  terminal?: string;
  /// The same terminal as a program and its arguments: an App that knows it runs it as the tab's own program, so
  /// nothing is typed into a shell (no launch line on the screen or as the tab's name).
  terminalArgv?: string[];
  /// The Cloud browser's route: the proxy on this computer that reaches the machine's localhost
  /// (cloud-ts/apps/cmux-bridge/src/browser.ts), once the thread has a machine.
  browser?: CloudV2Browser;
  /// A chat that has a face on this computer (it moved to Cloud or came back): where it runs now and its
  /// AutoCloud policy (cloudV2Place.ts draws Session Info's machine row from it).
  moved?: { place: "local" | "cloud"; policy: "here" | "auto" | "cloud" };
  /// Why Cloud refused the chat's last prompt (no sign-in, a plan gate), until its next one.
  refusal?: CloudV2Refusal;
  /// The start passed Cloud's plan gates: what follows is the machine's.
  admitted?: true;
};

/// A v2 machine's size as the bridge says it (`size` of its meta): its name (`sm`, `md`, ...) and what that is.
export type CloudV2Size = {
  id: string;
  vcpu?: number;
  memGiB?: number;
  diskGiB?: number;
};

function machineSize(value: unknown): CloudV2Size | undefined {
  const from = value as Record<string, unknown> | null | undefined;
  if (!from || typeof from !== "object" || typeof from.id !== "string" || !from.id) return undefined;
  const size: CloudV2Size = { id: from.id };
  const vcpu = from.vcpu;
  if (typeof vcpu === "number" && Number.isInteger(vcpu) && vcpu > 0) size.vcpu = vcpu;
  const memGiB = from.memGiB;
  if (typeof memGiB === "number" && Number.isInteger(memGiB) && memGiB > 0) size.memGiB = memGiB;
  const diskGiB = from.diskGiB;
  if (typeof diskGiB === "number" && Number.isInteger(diskGiB) && diskGiB > 0) size.diskGiB = diskGiB;
  return size;
}

/// The size names a person reads; a size the page does not know reads as the bridge spells it.
const CLOUD_V2_SIZE_KEYS = {
  sm: "cloudV2.machine.size.sm",
  md: "cloudV2.machine.size.md",
  lg: "cloudV2.machine.size.lg",
  xl: "cloudV2.machine.size.xl",
  "2xl": "cloudV2.machine.size.2xl",
} as const satisfies Record<string, StringKey>;

/// A v2 chat's machine as an account's machine record (cloudMachines.ts `CloudMachine`), so the machine card, the
/// machine row and Session Info say what the chat is on with the rows a v1 Cloud chat has: its own name, its size
/// (4 vCPU, 8 GB, 32 GB disk), and whether it is awake, asleep or on its way up. None for any other chat.
///
/// `listed` is the account's machine list (useCloudMachines: with Cloud v2 on, the bridge's rows, cloudV2Machines.ts):
/// the chat's machine there (by `machineId`) gives its real name ("machine-3") and its own state, which the thread's
/// status alone cannot say (a thread stays `idle` while its machine pauses). Without it the size's word ("Medium")
/// names the machine, and `fallback` (the chip's word) one whose size the bridge has not said (an older bridge).
export function cloudV2Machine(
  summary: { harness?: string; cloudV2?: CloudV2Meta } | undefined,
  t: (key: StringKey) => string,
  fallback: string,
  listed: readonly CloudMachine[] = [],
): CloudMachine | undefined {
  if (!isCloudV2Chat(summary)) return undefined;
  const meta = summary?.cloudV2;
  const size = meta?.size;
  let record: CloudMachine | undefined;
  const machineId = meta?.machineId;
  if (machineId) {
    for (let i = 0; i < listed.length; i += 1) {
      if (listed[i]!.id === machineId) {
        record = listed[i];
        break;
      }
    }
  }
  const key = size ? (CLOUD_V2_SIZE_KEYS as Record<string, StringKey | undefined>)[size.id] : undefined;
  let resolvedSize: CloudMachine["size"] | undefined;
  if (size && (size.vcpu || size.memGiB || size.diskGiB)) {
    const specs: NonNullable<CloudMachine["size"]> = {};
    if (size.vcpu) specs.cpu = size.vcpu;
    if (size.memGiB) specs.memoryMb = size.memGiB * 1024;
    if (size.diskGiB) specs.diskMb = size.diskGiB * 1024;
    resolvedSize = specs;
  } else if (record?.size && Object.keys(record.size).length > 0) {
    resolvedSize = record.size;
  }
  const out: CloudMachine = {
    id: machineId ?? meta?.threadId ?? "",
    name: record?.name || (key ? t(key) : (size?.id ?? fallback)),
    stage: cloudV2Stage(meta, record?.stage),
  };
  if (resolvedSize) out.size = resolvedSize;
  return out;
}

/// The start stages that come after the machine is up (bridge.ts `stage`, protocol StartStage): a thread in one of
/// them is on a machine that is awake, whatever else its start still does.
const STAGES_ON_A_MACHINE = new Set(["clone", "folder", "setup", "harness"]);

/// The machine's state as a machine record's stage (machineCardModel.ts), from the thread's status as the control
/// plane says it (protocol ThreadInfo `status`: `starting`, `ready`, `working`, `idle`, `error`) and the listed
/// machine's own stage (`listedStage`).
///
/// A thread that is ready, works or idles is on a machine that is up, unless the list says that machine has paused
/// since; a working one's machine is up whatever the list says. A starting thread's machine is on its way up only
/// while its start is getting the machine (`stage` `machine`, or no stage the list does not answer): past that stage
/// (clone, folder, setup, harness) the machine is awake. Issue https://github.com/manaflow-ai/cmux/issues/76198:
/// the panel read Waking for a running chat because `ready` and `working` were not known here and a start's `stage`
/// outlived it.
export function cloudV2Stage(meta: CloudV2Meta | undefined, listedStage?: string): string {
  switch (meta?.status) {
    case "working":
      return "ready";
    case "ready":
    case "idle":
    case "running":
      return listedStage === "paused" ? "paused" : "ready";
    case "paused":
      return "paused";
    case "error":
      return "failed";
    case "starting":
      if (meta.stage && STAGES_ON_A_MACHINE.has(meta.stage)) return "ready";
      if (meta.stage === "machine" || !listedStage) return "creating";
      return listedStage;
    default:
      // No status said yet: the list's word, else a start under way.
      return listedStage ?? (meta?.stage ? "creating" : "");
  }
}

/// A v2 machine's localhost as the app's Cloud browser tab reaches it (`tab.open`'s `machine`,
/// CmuxNextAgentPane AgentPaneOpenTabMachine.swift).
export type CloudV2Browser = {
  machine: string;
  host: "127.0.0.1";
  port: number;
  username: string;
  password: string;
  /** The proxy carries every host of the tab to the machine (the Cloud's browser), not only its localhost. */
  egress?: true;
};

function browserRoute(value: unknown): CloudV2Browser | undefined {
  const route = value as Partial<CloudV2Browser> | null | undefined;
  if (!route || typeof route !== "object" || route.host !== "127.0.0.1") return undefined;
  const { machine, port, username, password } = route;
  if (typeof machine !== "string" || !machine || typeof username !== "string" || !username) return undefined;
  if (typeof password !== "string" || password.length < 32) return undefined;
  if (typeof port !== "number" || !Number.isInteger(port) || port < 1 || port > 65535) return undefined;
  return {
    machine,
    host: "127.0.0.1",
    port,
    username,
    password,
    ...(route.egress === true ? { egress: true as const } : {}),
  };
}

function refusalOf(value: unknown): CloudV2Refusal | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const { code, message, details } = value as Record<string, unknown>;
  if (typeof code !== "string" || !code) return undefined;
  return {
    code,
    ...(typeof message === "string" && message ? { message } : {}),
    ...(details && typeof details === "object" && !Array.isArray(details)
      ? { details: details as Record<string, unknown> }
      : {}),
  };
}

/// What a v2 chat's start came to at Cloud's plan gates, from what the bridge said of it so far: its refusal, `true`
/// once it is let in (said so, or it has a thread or a start stage already), undefined while neither is known.
export function cloudV2Admission(meta: CloudV2Meta | undefined): CloudV2Refusal | true | undefined {
  if (!meta) return undefined;
  if (meta.refusal) return meta.refusal;
  return meta.admitted || meta.threadId || meta.stage ? true : undefined;
}

/// `_meta["cmux.cloud"]` of a v2 chat's update, or undefined for any other update.
export function cloudV2Meta(meta: unknown): CloudV2Meta | undefined {
  const cloud = (meta as Record<string, unknown> | null | undefined)?.["cmux.cloud"];
  if (!cloud || typeof cloud !== "object" || (cloud as { backend?: unknown }).backend !== "v2") return undefined;
  const from = cloud as Record<string, unknown>;
  const out: CloudV2Meta = {};
  for (const key of ["threadId", "machineId", "stage", "status", "terminal"] as const) {
    const value = from[key];
    if (typeof value === "string" && value) out[key] = value;
  }
  const argv = from.terminalArgv;
  if (Array.isArray(argv) && argv.length > 0 && argv.length <= 64 && argv.every((arg) => typeof arg === "string"))
    out.terminalArgv = argv as string[];
  const browser = browserRoute(from.browser);
  if (browser) out.browser = browser;
  const size = machineSize(from.size);
  if (size) out.size = size;
  const moved = from.moved as { place?: unknown; policy?: unknown } | null | undefined;
  if (moved && typeof moved === "object" && (moved.place === "local" || moved.place === "cloud"))
    out.moved = {
      place: moved.place,
      policy: moved.policy === "auto" || moved.policy === "cloud" ? moved.policy : "here",
    };
  const refusal = refusalOf(from.refusal);
  if (refusal) out.refusal = refusal;
  if (from.admitted === true) out.admitted = true;
  return out;
}

/// Whether a chat runs on Cloud v2: its acpmux harness is the bridge.
export function isCloudV2Chat(summary: { harness?: string } | undefined): boolean {
  return summary?.harness === CLOUD_V2_HARNESS;
}

/// A v2 chat's summary as a Cloud chat's: its machine is Cloud's, so the machine chip, the Where picker and every
/// "is this chat on this Mac" check read Cloud (chatMachine.ts). `label` is the machine chip's word. Any other
/// summary is returned as it is.
///
/// Its `family` is the agent it runs (`claude`, `codex`; cloudV2Agent), never the bridge's: the chat's mark, mode
/// menu and model rows are that agent's, as a v1 Cloud chat's are.
export function cloudV2Summary<
  S extends {
    harness?: string;
    hostKind?: "local" | "cloud";
    host?: string;
    model?: string;
    family?: string;
  },
>(summary: S | undefined, label: string): S | undefined {
  if (!summary || !isCloudV2Chat(summary)) return summary;
  const agent = cloudV2Agent(summary.model);
  const needsFamily = agent !== undefined && summary.family !== agent;
  const alreadyCloudHost = summary.hostKind === "cloud" && Boolean(summary.host);
  if (alreadyCloudHost && !needsFamily) return summary;
  const next: S = {
    ...summary,
    hostKind: "cloud",
    host: alreadyCloudHost ? summary.host : label,
  };
  if (needsFamily) next.family = agent;
  return next;
}

const shownEntries = new WeakMap<object, { label: string; shown: object }>();

/// The chat list's entries (`snapshot.sessions`) with each v2 chat's as a Cloud chat's (cloudV2Summary), so a chat
/// list, hover card or mention reads Cloud and the agent. The same array when no entry is a v2 chat; an entry's
/// shown copy is kept while the entry is the same object, so a list that did not change keeps its identity per row.
export function cloudV2Sessions<
  E extends {
    harness?: string;
    hostKind?: "local" | "cloud";
    host?: string;
    model?: string;
    family?: string;
  },
>(entries: readonly E[], label: string): readonly E[] {
  const len = entries.length;
  let out: E[] | undefined;
  for (let i = 0; i < len; i += 1) {
    const entry = entries[i]!;
    if (!isCloudV2Chat(entry)) {
      if (out) out.push(entry);
      continue;
    }
    if (!out) out = entries.slice(0, i);
    const kept = shownEntries.get(entry);
    if (kept && kept.label === label) {
      out.push(kept.shown as E);
    } else {
      const shown = cloudV2Summary(entry, label) ?? entry;
      shownEntries.set(entry, { label, shown });
      out.push(shown);
    }
  }
  return out ?? entries;
}

/// The brand icon a v2 chat should carry in this computer's acpmux (`_acpmux/rename` `newIcon`): its agent's mark,
/// so the tab, the sidebar row and the tab's hover card draw Claude or Codex, never the bridge profile's "Cloud v2"
/// monogram. None for any other chat, a v2 chat whose agent is unknown yet, or one that already has an icon (the
/// person's, or this one).
export function cloudV2Icon(
  summary: { harness?: string; model?: string; icon?: unknown } | undefined,
): string | undefined {
  if (!isCloudV2Chat(summary) || summary?.icon) return undefined;
  return cloudV2Agent(summary?.model);
}

/// The agent a v2 chat runs, from its model id (`claude/claude-opus-5-5` is `claude`); none for any other id.
export function cloudV2Agent(model: string | undefined): string | undefined {
  if (!model) return undefined;
  const slash = model.indexOf("/");
  if (slash <= 0) return undefined;
  const head = model.slice(0, slash);
  return isCloudV2Agent(head) ? head : undefined;
}

/// A v2 model's name as people say it, from the agent's own model rows (`rows`: the model catalog's rows for that
/// agent, `{ id, name }`), else `named` read off its bare id (defaultChoice.ts `modelIdName`). A name the bridge gave
/// that is only an id (`claude/claude-opus-5-5`, `claude-opus-5-5`) is no name.
export function cloudV2ModelName(
  id: string,
  given: string | undefined,
  row: { name: string } | undefined,
  named: (bare: string) => string,
): string {
  if (row?.name) return row.name;
  const bare = cloudV2ModelId(id);
  return given && given !== id && given !== bare && !given.includes("/") ? given : named(bare);
}

/// A v2 model id without its agent (`claude/claude-opus-5-5` is `claude-opus-5-5`); any other id as it is.
export function cloudV2ModelId(id: string): string {
  const agent = cloudV2Agent(id);
  return agent ? id.slice(agent.length + 1) : id;
}

/// Whether a v2 chat's model names no model: none reported, or its agent alone (`claude/default`, what the bridge
/// answers until a machine has said which models the agent has). The chip then draws as a pending start's does
/// (`cloudV2PendingChip`): the agent's model and mark, never the bridge profile ("CV Cloud V2") nor the bridge's
/// own words for the default ("Claude Code default").
export function cloudV2ModelUnnamed(model: string | undefined): boolean {
  return !model || (cloudV2Agent(model) !== undefined && cloudV2ModelId(model) === "default");
}

/// What the composer's model chip draws for a v2 chat whose model is not reported: its start is pending, the
/// bridge's session is not open, or the session is open and the bridge has not said a model yet (a chat that moved
/// to Cloud, one reopened after a relaunch, a refused start). The picked agent's model and mark, as the New Tab's
/// chip showed them, never the bridge profile's name and monogram ("CV Cloud V2"). `id` and `name` are the model's
/// when one is known, `name` the agent's own otherwise, and nothing when even the agent is unknown (the chip then
/// reads its plain "Model"). Undefined for any other chat, or a v2 chat that reports its model: the chip draws what
/// it always drew.
///
/// `entries` are the picker's agents (`{ id, name, family }`); `modelName` names a bare model id; `starting` is the
/// model a new chat on that agent starts on (the remembered pick or its default), if the page knows one. `kept`
/// are v2 models to read the agent from when the chat names none, first that counts: what this chat last showed,
/// then what the last Cloud v2 chat here ran (`cloudV2LastModel`).
export function cloudV2PendingChip(
  chat: { harness?: string; model?: string } | undefined,
  pending: boolean,
  entries: readonly { id: string; name: string; family?: string | undefined }[],
  modelName: (bare: string) => string | undefined,
  starting: (agentHarness: string) => { id?: string | undefined; name?: string | undefined } | undefined,
  kept: readonly (string | undefined)[] = [],
): { id?: string; name?: string; mark?: string } | undefined {
  if (!isCloudV2Chat(chat)) return undefined;
  const own = cloudV2Agent(chat?.model) ? chat?.model : undefined;
  if (!pending && own) return undefined;
  const model = own ?? kept.find((candidate) => cloudV2Agent(candidate));
  const agent = cloudV2Agent(model);
  if (!agent || !model) return {};
  const bare = cloudV2ModelId(model);
  if (bare && bare !== "default") {
    const name = modelName(bare);
    if (name) return { id: bare, name, mark: agent };
  }
  const entry = entries.find((item) => item.id === agent) ?? entries.find((item) => item.family === agent);
  const start = entry ? starting(entry.id) : undefined;
  if (start?.name)
    return {
      ...(start.id ? { id: start.id } : {}),
      name: start.name,
      mark: agent,
    };
  return { ...(entry?.name ? { name: entry.name } : {}), mark: agent };
}

const CLOUD_V2_LAST_MODEL_KEY = "cmux.cloudV2.lastModel";

/// The model the last Cloud v2 chat here started on or reported (`claude/claude-opus-5-5`): what a v2 chat that
/// names none yet is drawn as, rather than the bridge profile. Kept across launches.
export function cloudV2LastModel(): string | undefined {
  try {
    const kept = globalThis.localStorage?.getItem(CLOUD_V2_LAST_MODEL_KEY) ?? undefined;
    return cloudV2Agent(kept) ? kept : undefined;
  } catch {
    return undefined;
  }
}

export function rememberCloudV2Model(model: string | undefined): void {
  if (!cloudV2Agent(model) || !model) return;
  try {
    if (globalThis.localStorage?.getItem(CLOUD_V2_LAST_MODEL_KEY) !== model)
      globalThis.localStorage?.setItem(CLOUD_V2_LAST_MODEL_KEY, model);
  } catch {
    // No storage: the chip falls back to its plain word.
  }
}

/// The models a v2 chat on `agent` can run, of a list that names each model's agent (`claude/claude-opus-5-5`,
/// `codex/default`). The bridge profile lists every agent's models for a chat that has not started; a chat keeps
/// its agent once it has one (bridge.ts `sessionState`), so its picker offers no other agent's ("Codex default"
/// in a Claude chat's list, 2026-12-05). The same list while the agent is unknown.
export function cloudV2OwnModels<M extends { id: string }>(models: readonly M[], agent: string | undefined): M[] {
  if (!agent) return models as M[];
  const len = models.length;
  let own: M[] | undefined;
  for (let i = 0; i < len; i += 1) {
    const model = models[i]!;
    const id = model.id;
    const slash = id.indexOf("/");
    // A bare id, or one whose head names no agent, is the chat's own (a configured list).
    let keep = slash < 0;
    if (!keep) {
      const head = id.slice(0, slash);
      keep = head === agent || !CLOUD_V2_LISTED_AGENTS.has(head);
    }
    if (!keep) {
      if (!own) own = models.slice(0, i);
    } else if (own) {
      own.push(model);
    }
  }
  return own ?? (models as M[]);
}

/// The model picker's entries while Cloud v2 is on. The bridge is no agent to pick: a new chat's picker never
/// lists it (the person picks Claude or Codex with Cloud picked, and `cloudV2Start` runs that on the bridge). A
/// chat already on v2 lists only its own entry, named and marked for the agent it runs (never the bridge's "CV"),
/// with that agent's models only, so its models and levels are the machine's. `agentName` names an agent id for
/// the person ("Claude Code"), and no agent (`""`) as the chat's place ("Cloud"). `known` is the chat's agent when
/// its model does not say it yet (what the chat last showed, `cloudV2PendingChip`).
export function cloudV2PickerEntries<E extends { id: string; name: string; family?: string }>(
  entries: readonly E[],
  chat: { harness?: string; model?: string } | undefined,
  agentName: (agent: string) => string | undefined,
  known?: string,
): E[] {
  if (!isCloudV2Chat(chat)) {
    const out: E[] = [];
    for (let i = 0; i < entries.length; i += 1) {
      const entry = entries[i]!;
      if (entry.id !== CLOUD_V2_HARNESS) out.push(entry);
    }
    return out;
  }
  const agent = cloudV2Agent(chat?.model) ?? known;
  const name = agentName(agent ?? "");
  // Its family and mark are the agent's too, so the picker draws the agent's mark on its tab, beside its name and
  // on the account's corner.
  const out: E[] = [];
  for (let i = 0; i < entries.length; i += 1) {
    const entry = entries[i]!;
    if (entry.id !== CLOUD_V2_HARNESS) continue;
    // No agent known yet: the name the caller gives for none ("Cloud"), never the bridge profile's.
    if (!agent) {
      out.push(name ? { ...entry, name } : entry);
      continue;
    }
    const models = (entry as { models?: readonly { id: string }[] }).models;
    out.push({
      ...entry,
      ...(name ? { name } : {}),
      ...("family" in entry ? { family: agent } : {}),
      mark: agent,
      ...(models ? { models: cloudV2OwnModels(models, agent) } : {}),
    });
  }
  return out;
}

type CatalogModel = {
  id: string;
  name: string;
  shortName: string;
  efforts: unknown[];
  searchText: string;
} & Record<string, unknown>;
type CatalogHarness<M> = {
  id: string;
  family?: string;
  acpmuxHarness: string | null;
  models: M[];
};

/// The model picker's catalog with the bridge's models named as their agent's (the picker's and the chip's rows):
/// `claude/claude-opus-5-5` is "Opus 5.5" with Claude Code's levels, as on a local Claude chat. The ids stay the
/// bridge's (a pick sends `<agent>/<model>`). `agent`: the agent of the chat the picker is for, if it has one.
/// One row for one model: a machine lists Claude Code's short ids (`claude/opus`) and the bridge adds the chat's
/// own model when its id is not among them (`claude/claude-opus-5-5`), which is the same model under its release
/// id. Of two rows that are one of the agent's models, the chat's own (`current`) stays, else the first.
/// The same object while the catalog has no bridge harness.
export function cloudV2PickerCatalog<M extends CatalogModel, H extends CatalogHarness<M>, C extends { harnesses: H[] }>(
  catalog: C,
  named: (bare: string) => string,
  agent?: string,
  current?: string,
): C {
  const catalogHarnesses = catalog.harnesses;
  let at = -1;
  for (let i = 0; i < catalogHarnesses.length; i += 1) {
    const entry = catalogHarnesses[i]!;
    if ((entry.acpmuxHarness ?? entry.id) === CLOUD_V2_HARNESS) {
      at = i;
      break;
    }
  }
  if (at < 0) return catalog;
  const listed = catalogHarnesses[at]!;
  // A chat that runs an agent lists that agent's models only (`cloudV2OwnModels`).
  const bridgeModels = cloudV2OwnModels(listed.models, agent);
  const kinMaps = new Map<string, Map<string, M> | null>();
  const rowOf = (modelAgent: string | undefined, bare: string): M | undefined => {
    if (!modelAgent) return undefined;
    let byKey = kinMaps.get(modelAgent);
    if (byKey === undefined) {
      let kin: H | undefined;
      for (let i = 0; i < catalogHarnesses.length; i += 1) {
        const entry = catalogHarnesses[i]!;
        if (
          entry !== listed &&
          (entry.id === modelAgent || entry.family === modelAgent || entry.acpmuxHarness === modelAgent)
        ) {
          kin = entry;
          break;
        }
      }
      if (!kin) {
        kinMaps.set(modelAgent, null);
        return undefined;
      }
      byKey = new Map<string, M>();
      const kinModels = kin.models;
      for (let i = 0; i < kinModels.length; i += 1) {
        const m = kinModels[i]!;
        if (!byKey.has(m.id)) byKey.set(m.id, m);
        const rel = m.release;
        if (typeof rel === "string" && !byKey.has(rel)) byKey.set(rel, m);
      }
      kinMaps.set(modelAgent, byKey);
    }
    return byKey ? byKey.get(bare) : undefined;
  };
  // Which of the agent's own rows each listed model is, and the listed model that stands for that row.
  const same = new Map<string, string>();
  const count = bridgeModels.length;
  const bares: string[] = [];
  const rows: (M | undefined)[] = [];
  const keys: (string | undefined)[] = [];
  for (let i = 0; i < count; i += 1) {
    const model = bridgeModels[i]!;
    const id = model.id;
    const modelAgent = cloudV2Agent(id);
    const bare = modelAgent ? id.slice(modelAgent.length + 1) : id;
    const row = rowOf(modelAgent, bare);
    // By the release a short id stands for, so the short id's row and the release's own row are one model.
    const key = row
      ? `${modelAgent}/${typeof row.release === "string" && row.release ? row.release : row.id}`
      : undefined;
    bares.push(bare);
    rows.push(row);
    keys.push(key);
    if (key && (!same.has(key) || id === current)) same.set(key, id);
  }
  const models: M[] = [];
  for (let i = 0; i < count; i += 1) {
    const model = bridgeModels[i]!;
    const key = keys[i];
    if (key && same.get(key) !== model.id) continue;
    const row = rows[i];
    const bare = bares[i]!;
    const given = model.name;
    const name = row?.name
      ? row.name
      : given && given !== model.id && given !== bare && !given.includes("/")
        ? given
        : named(bare);
    if (name === given && !row) {
      models.push(model);
      continue;
    }
    const next: CatalogModel = {
      ...model,
      name,
      shortName: row?.shortName ?? (model.shortName && model.shortName !== given ? model.shortName : name),
      searchText: `${model.searchText} ${name}`.toLowerCase(),
    };
    if (row) {
      if (model.efforts.length === 0 && row.efforts.length > 0) next.efforts = row.efforts;
      if (model.defaultEffort === undefined && row.defaultEffort !== undefined) next.defaultEffort = row.defaultEffort;
      if (row.family) next.family = row.family;
    }
    models.push(next as M);
  }
  const harnesses = catalogHarnesses.slice();
  harnesses[at] = { ...listed, models };
  return { ...catalog, harnesses };
}

/// The command that opens a v2 chat's machine shell, once its thread has a machine; none for any other chat.
export function cloudV2Terminal(summary: { harness?: string; cloudV2?: CloudV2Meta } | undefined): string | undefined {
  return isCloudV2Chat(summary) ? summary?.cloudV2?.terminal : undefined;
}

/// A v2 chat's machine shell, as `tab.open`'s params: a terminal on the chat's right that runs the bridge's command
/// (`cloudV2Terminal`) and names its machine, so the tab wears the cloud as a Cloud machine's terminal does
/// (AgentPaneOpenTab `cloudTerminal`). With the bridge's `terminalArgv` the App starts the tab on that program: no
/// shell of this computer runs first, so no launch line shows, the tab is named after the machine, and it ends with
/// the machine's shell. `text` is the same for an App that knows no `argv` (it types it: the local shell clears its
/// login lines and becomes the command). Undefined for any other chat and for a v2 chat whose machine has no shell
/// to open yet.
///
/// `command`: what the person typed to run there (a New Tab page's Run in Terminal). The bridge types it into the
/// machine's shell once it answers (`term --run`), and the shell stays.
/// A Cloud terminal tab's name: the chat's folder's name (`~/manaflow/cmuxterm-hq` is `cmuxterm-hq`), as a local
/// terminal's; undefined for a chat with no folder of its own (home, or a chat's fresh folder under `chats`).
export function cloudV2TerminalName(cwd: string | undefined): string | undefined {
  if (!cwd) return undefined;
  const trimmed = cwd.trim();
  let end = trimmed.length;
  while (end > 0 && trimmed.charCodeAt(end - 1) === 47) end -= 1;
  if (end === 0) return undefined;
  const path = end === trimmed.length ? trimmed : trimmed.slice(0, end);
  if (TERMINAL_HOME_RE.test(path) || TERMINAL_CHATS_RE.test(path)) return undefined;
  return path.slice(path.lastIndexOf("/") + 1) || undefined;
}

export function cloudV2TerminalOpen(
  summary: { harness?: string; cwd?: string; cloudV2?: CloudV2Meta } | undefined,
  machineName: string,
  command?: string,
):
  | {
      kind: "terminal";
      text: string;
      run: true;
      machine: { id: string; name: string; argv?: string[] };
    }
  | undefined {
  const terminal = cloudV2Terminal(summary);
  if (!terminal) return undefined;
  const typed = command?.trim();
  const run = typed ? ["--run", typed] : [];
  const argv = summary?.cloudV2?.terminalArgv;
  return {
    kind: "terminal",
    text: `clear; exec ${terminal}${typed ? ` --run ${shellQuote(typed)}` : ""}`,
    run: true,
    machine: {
      id: summary?.cloudV2?.machineId || "cloud",
      // Named after the project, as a local terminal of the chat's folder is; the machine's name only for a chat with none.
      name: cloudV2TerminalName(summary?.cwd) ?? machineName,
      ...(argv?.length ? { argv: [...argv, ...run] } : {}),
    },
  };
}

/// One word for a POSIX shell, whatever it holds.
function shellQuote(word: string): string {
  return `'${word.replaceAll("'", `'\\''`)}'`;
}

/// A v2 chat's Cloud browser, as `tab.open`'s params: a browser tab beside the chat whose localhost is the chat's
/// machine (a dev server the agent started there opens at `localhost:PORT`), every other page loading from this
/// computer. `"starting"` for a v2 chat whose machine has no route yet (the header says so and opens nothing: a
/// plain browser's localhost would be this computer's); undefined for any other chat, whose Browser is the app's own.
export function cloudV2BrowserOpen(
  summary: { harness?: string; cloudV2?: CloudV2Meta } | undefined,
  machineName: string,
  url?: string,
):
  | {
      kind: "browser";
      text: string;
      beside: true;
      machine: Record<string, unknown>;
    }
  | "starting"
  | undefined {
  if (!isCloudV2Chat(summary)) return undefined;
  const route = summary?.cloudV2?.browser;
  if (!route) return "starting";
  return {
    kind: "browser",
    // The page a native open names (Cmd-Shift-L with an address, a New Tab page pick): web addresses only.
    text: url && HTTP_URL_RE.test(url) ? url : "",
    beside: true,
    machine: {
      id: route.machine,
      name: machineName,
      proxy: {
        host: route.host,
        port: route.port,
        username: route.username,
        password: route.password,
        ...(route.egress ? { egress: true } : {}),
      },
    },
  };
}

/// Whether a v2 chat's thread still starts: its first turn runs and the bridge has not said the agent does. The
/// start card stays for it (its prompt row draws at once, long before the machine is up). False for any other chat.
export function cloudV2StartHeld(
  summary: { harness?: string; cloudV2?: CloudV2Meta } | undefined,
  isWorking: boolean | undefined,
): boolean {
  if (!isCloudV2Chat(summary) || !isWorking) return false;
  const thread = summary?.cloudV2;
  return !thread || thread.stage !== undefined || thread.status === "starting" || thread.status === undefined;
}

/// The start card's push for where a v2 thread's start is (cloudStartProgress.ts `cloudStartPushed`): the machine,
/// then the folder (clone, the Mac's folder brought along, setup), then the agent starting; a thread that runs has its agent up. None for a
/// state the card has no step for.
export function cloudV2StartPush(
  key: string,
  meta: CloudV2Meta,
): { key: string; step: "machine" | "folder" | "opening"; initialized?: true } | undefined {
  switch (meta.stage) {
    case "machine":
      return { key, step: "machine" };
    case "clone":
    case "folder":
    case "setup":
      return { key, step: "folder" };
    case "harness":
      return { key, step: "opening" };
    default:
      return meta.status === "running" || meta.status === "idle"
        ? { key, step: "opening", initialized: true }
        : undefined;
  }
}

/// Whether a `cloudMachine.list` answered from the bridge may say the person is signed in. The bridge signs in as
/// the cmux account, so the app's own word stands either way: an app that says signed out is signed out whatever the
/// bridge listed, and an app that says signed in stays signed in when the bridge could not read its list (`error`: a
/// refused team, Cloud v2 down), which only empties the list (cmux#75337: the picker read Sign in for Cloud to a
/// signed-in person). Only for an app reply that names no state (an older app) does the bridge decide: a list it read
/// says signed in; a failed list says nothing about auth. A disconnected account reader plus a team or service
/// failure must stay unknown, never turn machine availability into a signed-out verdict.
export function cloudV2ListSignedIn(own: unknown, listError?: string): boolean | undefined {
  const said = (own as { signedIn?: unknown } | null | undefined)?.signedIn;
  if (typeof said === "boolean") return said;
  return listError ? undefined : true;
}

/// The names a v2 chat's page lists for the App (`pane.commandAvailability`) while its Terminal and Browser are its
/// machine's: with them the App sends every native terminal or browser open from the chat, or from a machine terminal
/// or machine browser the chat opened (Ctrl-`, Cmd-Shift-L, the palette, the menu bar, the pane toolbar, the New Tab
/// page), to the page as `cloudTool:` (AgentPaneView+CloudTools.swift), which opens it as the header's buttons do.
export const CLOUD_V2_TOOL_COMMANDS = {
  terminal: "cloudTerminal",
  browser: "cloudBrowser",
} as const;

/// The App's `cloudTool:terminal|<session>[|<command>]` or `cloudTool:browser|<session>[|<url>]`: the tool, the chat
/// it is for, and a browser's web address or the command a terminal runs first (a New Tab page's Run in Terminal;
/// it may hold `|`, and is the rest of the text). Undefined for any other command and for a malformed one.
export function cloudV2ToolCommand(
  name: string,
): { tool: "terminal" | "browser"; sessionId: string; url?: string; run?: string; requestID?: string } | undefined {
  const prefix = "cloudTool:";
  if (!name.startsWith(prefix)) return undefined;
  const firstPipe = name.indexOf("|", prefix.length);
  if (firstPipe < 0) return undefined;
  // Only native header requests tag the tool. The rest is still the unmodified command or URL.
  const [tool, requestID, ...extra] = name.slice(prefix.length, firstPipe).split(":");
  if (extra.length || (requestID !== undefined && !/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(requestID)))
    return undefined;
  if (tool !== "terminal" && tool !== "browser") return undefined;
  const secondPipe = name.indexOf("|", firstPipe + 1);
  const sessionId = secondPipe < 0 ? name.slice(firstPipe + 1) : name.slice(firstPipe + 1, secondPipe);
  if (!sessionId) return undefined;
  const request = requestID ? { requestID } : {};
  const url = secondPipe < 0 ? "" : name.slice(secondPipe + 1);
  if (tool === "terminal") {
    const run = url.trim();
    return run ? { tool, sessionId, run, ...request } : { tool, sessionId, ...request };
  }
  return HTTP_URL_RE.test(url) ? { tool, sessionId, url, ...request } : { tool, sessionId, ...request };
}
