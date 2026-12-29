import { cliOnlyCommand } from "./cliOnlyCommands";
import { commandPlace } from "./commandPlace";
import { cloudChatHome } from "./folderlessCloud";
import type { StringKey } from "./i18n";
import { goesAsText, type SlashCommand } from "./slashCommands";
import { releaseFlagOn } from "../../experiments/releaseFlags";

/** Commands owned by cmux and available in every harness chat. Their description is a pane string. */
export type CmuxCommand = SlashCommand & {
  source: "cmux";
  action:
    | "model"
    | "fast"
    | "context"
    | "plan"
    | "passThrough"
    | "import"
    | "continue"
    | "btw"
    | "side"
    | "status"
    | "rename"
    | "mcp"
    | "cd"
    | "resume"
    | "login"
    | "customize"
    | "appTry"
    | "help";
  descriptionKey?: SlashCommand["descriptionKey"];
};

/// A handler's answer that the prompt goes to the harness as typed, through the normal send path
/// (attachments and steer included), as if cmux did not own the command.
export const CMUX_PASS_THROUGH: unique symbol = Symbol("cmux.passThrough");

const HARNESS_TOO: ReadonlySet<CmuxCommand["action"]> = new Set([
  "model",
  "fast",
  "context",
  "plan",
  "passThrough",
  "mcp",
]);

/// A command the harness also takes as typed: with no host to run cmux's own version, it is sent.
export function harnessTakesToo(command: CmuxCommand): boolean {
  return HARNESS_TOO.has(command.action);
}

/// A command's own sentence for a refusal that comes after its async work (`/cd` to a path the
/// host says is no folder); the composer shows it in place of the generic one.
export class CmuxCommandRefused extends Error {}

/** A command handler may return a user-facing refusal while keeping the draft in the field. */
export type CmuxCommandResult = boolean | void | string | typeof CMUX_PASS_THROUGH | Promise<unknown>;

export const CMUX_COMMANDS: readonly CmuxCommand[] = [
  {
    name: "model",
    description: "",
    descriptionKey: "picker.model",
    source: "cmux",
    action: "model",
  },
  {
    name: "fast",
    description: "",
    descriptionKey: "picker.fastMode",
    source: "cmux",
    action: "fast",
  },
  {
    name: "context",
    description: "",
    descriptionKey: "composer.slashContext",
    source: "cmux",
    action: "context",
  },
  {
    name: "plan",
    description: "",
    descriptionKey: "picker.plan",
    source: "cmux",
    action: "plan",
  },
  {
    name: "import",
    description: "",
    descriptionKey: "composer.slashImport",
    source: "cmux",
    action: "import",
  },
  {
    name: "continue",
    description: "",
    descriptionKey: "composer.slashContinue",
    hint: "<harness>",
    source: "cmux",
    action: "continue",
  },
  // `/fork` is `/side` by another name (cmux#65863): the same action, so the `/` menu lists both
  // whenever it lists either and both fork the chat into a side chat beside it, in every harness
  // and place. Its own action once had its own menu gate (canFork and a finished turn), which hid
  // it ("No matching commands") in Cloud chats and idle chats where /side still showed.
  {
    name: "fork",
    description: "",
    descriptionKey: "composer.slashSide",
    source: "cmux",
    action: "side",
  },
  {
    name: "btw",
    description: "",
    descriptionKey: "composer.slashBtw",
    hint: "<question>",
    source: "cmux",
    action: "btw",
  },
  {
    name: "side",
    description: "",
    descriptionKey: "composer.slashSide",
    // No argument hint: the row reads as /fork's does (#43977). `--on=cloud` (or `--on cloud`)
    // still opens a new Cloud chat with the prompt (commandPlace.ts).
    source: "cmux",
    action: "side",
  },
  {
    name: "status",
    description: "",
    descriptionKey: "composer.slashStatus",
    source: "cmux",
    action: "status",
  },
  // The header's Rename (⌘R, a double-click on the title), typed: a harness's own /rename needs its
  // terminal UI, which a GUI chat does not have.
  {
    name: "rename",
    description: "",
    descriptionKey: "composer.slashRename",
    source: "cmux",
    action: "rename",
  },
  // A bare /mcp shows the chat's MCP servers where cmux lists them, Session Info's Connectors, at
  // once: like /status it sends nothing to the agent, so it never queues or steers behind a running
  // turn (Leo, 2026-11-10: "typing /mcp or /status on its own should NOT queue/steer and wait
  // behind ... they should just... go there. and run"). With arguments it is the agent's own.
  {
    name: "mcp",
    description: "",
    descriptionKey: "composer.slashMcp",
    source: "cmux",
    action: "mcp",
  },
  {
    name: "cd",
    description: "",
    descriptionKey: "composer.slashCd",
    // `--on=cloud` (or `--on cloud`) picks Cloud for the new chat, as `cmux chat --on cloud` does
    // (commandPlace.ts).
    hint: "[--on=cloud] <folder>",
    source: "cmux",
    action: "cd",
  },
  // Claude Code's own /resume and /login need its terminal UI; these are the GUI's (Lawrence:
  // "in gui, having /resume would be nice, maybe /login as well"). /resume opens the chats search;
  // `/resume <session-id>` resumes that chat (resumeCommand.ts).
  {
    name: "resume",
    description: "",
    descriptionKey: "composer.slashResume",
    hint: "[session-id]",
    source: "cmux",
    action: "resume",
  },
  {
    name: "login",
    description: "",
    descriptionKey: "composer.slashLogin",
    source: "cmux",
    action: "login",
  },
  // Customize cmux by asking (customizeCommand.ts): the chat's agent changes the real settings,
  // themes and views while the person watches, then they apply, refine or discard.
  {
    name: "customize",
    description: "",
    descriptionKey: "composer.slashCustomize",
    hint: "<change>",
    source: "cmux",
    action: "customize",
  },
  // Another build of cmux in this app, or in another copy on this Mac (`cmux app try`, run by the
  // chat's agent: appTryCommand.ts). Leo (2026-12-01): "what is the / command in the composer in the
  // app for stuff like that".
  {
    name: "try",
    description: "",
    descriptionKey: "composer.slashTry",
    hint: "<PR|branch|sha|.|undo|status> [--app PATH]",
    source: "cmux",
    action: "appTry",
  },
  // Every command, skill and key in one searchable sheet (composerHelp.ts, HelpSheet.tsx), for
  // every harness: Claude Code's own /help needs its terminal (Leo 2026-11-22: "is there a /help?
  // apparently not").
  {
    name: "help",
    description: "",
    descriptionKey: "composer.slashHelp",
    source: "cmux",
    action: "help",
  },
];

/// Harnesses commonly expose these, but not every adapter advertises them through ACP. Keep a
/// cmux-owned fallback in the menu; an advertised entry wins and keeps the harness's description
/// and hint. The action sends the exact slash prompt through ACP.
const PASS_THROUGH_FALLBACKS: readonly CmuxCommand[] = [
  {
    name: "compact",
    description: "",
    descriptionKey: "composer.slashCompact",
    source: "cmux",
    action: "passThrough",
  },
  {
    name: "clear",
    description: "",
    descriptionKey: "composer.slashClear",
    source: "cmux",
    action: "passThrough",
  },
];

const CLOUD_HINT_RE = /\[--on=cloud\]\s*/;
const ALL_CMUX_ACTIONS: ReadonlySet<CmuxCommand["action"]> = new Set(CMUX_COMMANDS.map((command) => command.action));

/// A command's argument hint without `--on=cloud` while cmux Cloud is off by release flag (cmuxCommandRefusal refuses it).
function withoutCloudHint(command: CmuxCommand): CmuxCommand {
  if (releaseFlagOn("cloudRelease") || !command.hint?.includes("--on=cloud")) return command;
  return { ...command, hint: command.hint.replace(CLOUD_HINT_RE, "") };
}

/** cmux commands come first, while a harness keeps the order it advertised. A command of the
 *  harness's own with a cmux name gives way to cmux's; a skill or prompt with one stays: mid-prompt
 *  it is the only meaning (slashCommands.ts goesAsText), and at the start cmux's still runs. */
export function mergedCommands(
  agent: readonly SlashCommand[] | undefined,
  enabledCmuxActions: ReadonlySet<CmuxCommand["action"]> = ALL_CMUX_ACTIONS,
): SlashCommand[] {
  const seen = new Set<string>();
  const merged: SlashCommand[] = [];
  const pushUnique = (command: SlashCommand) => {
    const name = command.name.trim().toLowerCase();
    if (!name) return;
    const key = `${goesAsText(command) ? "text" : "run"}:${name}`;
    if (seen.has(key)) return;
    seen.add(key);
    merged.push(command);
  };
  for (let i = 0; i < CMUX_COMMANDS.length; i += 1) {
    const command = CMUX_COMMANDS[i]!;
    if (enabledCmuxActions.has(command.action)) pushUnique(withoutCloudHint(command));
  }
  if (agent) {
    for (let i = 0; i < agent.length; i += 1) pushUnique(agent[i]!);
  }
  for (const fallback of PASS_THROUGH_FALLBACKS) {
    if (!seen.has(`run:${fallback.name}`)) {
      seen.add(`run:${fallback.name}`);
      merged.push(fallback);
    }
  }
  return merged;
}

const WHITESPACE_CHAR_RE = /\s/;

export function commandArgs(text: string, command: SlashCommand): string | undefined {
  const trimmed = text.trim();
  const name = command.name;
  const end = 1 + name.length;
  if (trimmed.length < end || trimmed.charCodeAt(0) !== 47) return undefined;
  for (let i = 0; i < name.length; i += 1) {
    const a = trimmed.charCodeAt(1 + i);
    const b = name.charCodeAt(i);
    if (a === b) continue;
    if (a >= 128 || b >= 128) {
      if (trimmed.slice(1, end).toLowerCase() !== name.toLowerCase()) return undefined;
      break;
    }
    const al = a >= 65 && a <= 90 ? a | 32 : a;
    const bl = b >= 65 && b <= 90 ? b | 32 : b;
    if (al !== bl) return undefined;
  }
  if (trimmed.length === end) return "";
  const sep = trimmed.charCodeAt(end);
  const isSpace =
    sep === 32 ||
    sep === 9 ||
    sep === 10 ||
    sep === 13 ||
    sep === 11 ||
    sep === 12 ||
    (sep >= 128 && WHITESPACE_CHAR_RE.test(trimmed[end]!));
  if (!isSpace) return undefined;
  return trimmed.slice(end + 1).trim();
}

export type HarnessTarget = { id: string; name: string };

/** Catalog entries that can receive a continuation from the currently shown harness. The daemon
 *  refuses a target of the source's own family (`same_harness`, hub/handoff/ops.rs), so another
 *  profile of that family (a router profile of Claude, say) is no target either. */
export function continueTargets<T extends HarnessTarget>(
  catalog: readonly (T & { pickable?: boolean; unavailable?: string; family?: string })[],
  currentHarness: string | undefined,
  sourceFamily?: string,
): T[] {
  if (!currentHarness) return [];
  const familyOf = (entry: { id: string; family?: string }) => entry.family ?? entry.id;
  // A running session keeps its family when its catalog profile is reloaded. Match the
  // daemon's persisted-family fallback, rather than inferring from the mutable catalog.
  const currentFamily = sourceFamily ?? currentHarness;
  return catalog.filter(
    (target) =>
      target.id !== currentHarness &&
      familyOf(target) !== currentFamily &&
      target.pickable !== false &&
      !target.unavailable,
  );
}

/// The harnesses a started chat's model menu can switch to (forkHold.ts, App.tsx `chat.switchModel`):
/// every one but the chat's own that can run here, another account or launch profile of its own
/// family too, since a switch forks the chat in place rather than handing it off (Leo 2026-11-11:
/// "across any and all conditions of workspaces/folders/models/provides/harnesses").
/// A harness whose last model probe went stale or failed but that still lists models is a target too: the
/// picker shows those models, so a pick of one starts the harness and acpmux reports a start that fails
/// (Leo 2026-12-11: "i cant switch to gemini right now": a Gemini 4 Neon pick under Antigravity drew
/// its check, and the chat stayed on GPT-6.2 Sol because the stale Antigravity entry was no target).
export function switchTargets<T extends HarnessTarget>(
  catalog: readonly (T & {
    pickable?: boolean;
    unavailable?: string;
    probeFailed?: boolean;
    models?: readonly unknown[];
  })[],
  currentHarness: string | undefined,
): T[] {
  if (!currentHarness) return [];
  return catalog.filter(
    (target) =>
      target.id !== currentHarness &&
      target.pickable !== false &&
      (!target.unavailable || target.probeFailed === true || (target.models?.length ?? 0) > 0),
  );
}

/** Resolves the target typed after `/continue` by id or its visible catalog name. */
export function resolveHarnessTarget(
  value: string | undefined,
  targets: readonly HarnessTarget[],
): HarnessTarget | undefined {
  const needle = value?.trim().toLocaleLowerCase();
  if (!needle) return undefined;
  return targets.find(
    (target) => target.id.toLocaleLowerCase() === needle || target.name.toLocaleLowerCase() === needle,
  );
}

/** Recognition is independent of menu availability: a disabled cmux command still belongs to cmux. */
export function composerCommand(
  text: string,
  harness?: string,
  attachmentCount = 0,
):
  | { kind: "cmux"; command: CmuxCommand; args: string }
  | { kind: "cliOnly"; key: StringKey; name: string }
  | undefined {
  const cliOnly = attachmentCount === 0 ? cliOnlyCommand(text, harness) : undefined;
  if (cliOnly) return { kind: "cliOnly", key: `composer.cliOnly.${cliOnly.use}`, name: cliOnly.name };
  for (const command of CMUX_COMMANDS) {
    const args = commandArgs(text, command);
    if (args !== undefined) return { kind: "cmux", command, args };
  }
}

/// The commands that take `--on here|cloud` before their arguments (commandPlace.ts): the ones that
/// start a chat. `/side` (and `/fork`, its other name) and `/cd` start theirs in Cloud; `/continue`
/// says why it can't.
export const PLACED_ACTIONS: ReadonlySet<CmuxCommand["action"]> = new Set(["side", "cd", "continue"]);

/** The same refusal policy is used before either composer dispatches a command. */
export function cmuxCommandRefusal(
  command: CmuxCommand,
  typedArgs: string | undefined,
  state: {
    summary: boolean;
    /// Why `/side` (or `/fork`) cannot fork the chat now (`sideChatRefusal`), undefined when it can:
    /// a working chat forks as it is now and its own turn goes on (#38042).
    sideFork?: "unavailable" | "nothingYet";
    sideAvailable: boolean;
    /// Where no side chat opens beside this one (Quick Chat's panel, a chat on a peer Mac), whether
    /// `/side` and `/fork` fork it into a new chat tab instead, as Fork Conversation does: acpmux
    /// serves the fork and the chat is working or has a finished turn.
    tabForkable?: boolean;
    canContinue: boolean;
    sideSessions: boolean;
    session: boolean;
    isSideSession: boolean;
    targets: readonly HarnessTarget[];
    /// The chat's folder, which `/cd` reads a relative path against (undefined: none reported).
    cwd?: string;
    /// New Tab, whose own project chip picks its folder.
    newTab?: boolean;
    /// The chat runs in Cloud: `--on cloud` is where its `/side` and `/cd` already start.
    inCloud?: boolean;
    /// This pane can open New Cloud Chat for a started chat's `--on cloud` (not Quick Chat).
    cloudStart?: boolean;
    /// No chat has started and Cloud or Sandboxed is picked for it (there is no chat to read a host
    /// from yet), or the chat runs on another machine of the person's: either way the prompt
    /// would not act on this machine's own files.
    startsElsewhere?: boolean;
  },
): StringKey | undefined {
  const placed = PLACED_ACTIONS.has(command.action) ? commandPlace(typedArgs) : undefined;
  if (placed && "refused" in placed) return "composer.cmuxOnPlace";
  // cmux Cloud off by release flag: `--on cloud` starts nothing; the place it names is unknown here.
  if (placed?.place === "cloud" && !state.inCloud && !releaseFlagOn("cloudRelease")) return "composer.cmuxOnPlace";
  if (placed?.place === "cloud" && !state.inCloud) {
    // `/cd --on cloud`: a chat with no turn yet picks the folder and Cloud in this composer; a
    // started one opens New Cloud Chat in the folder. `/side --on cloud` opens New Cloud Chat with the
    // prompt: a new chat, not a fork. /continue takes this chat with it.
    if (command.action === "cd") {
      if (state.newTab) return "composer.cmuxCdNewTab";
      if (state.session && !state.cloudStart) return "composer.cmuxUnavailable";
      return !placed.rest || cdFolder(placed.rest, state.cwd, state.inCloud) ? undefined : "composer.cmuxCdPath";
    }
    if (command.action === "side")
      return state.session && !state.newTab && state.cloudStart ? undefined : "composer.cmuxSideUnavailable";
    return "composer.cmuxOnCloudCarries";
  }
  const args = placed ? placed.rest : typedArgs;
  switch (command.action) {
    case "import":
    case "model":
    case "fast":
    case "context":
    case "plan":
    case "passThrough":
    case "resume":
    case "login":
    case "help":
      return undefined;
    case "customize":
      // The agent edits this machine's cmux: a chat on a Cloud machine would change that machine's,
      // and so would the chat a New Tab with Cloud or Sandboxed picked is about to start.
      return state.inCloud || state.startsElsewhere ? "composer.cmuxCustomizeHere" : undefined;
    case "appTry":
      // `cmux app try` changes a cmux app on this Mac: a chat elsewhere has none to change.
      return state.inCloud || state.startsElsewhere ? "composer.cmuxTryHere" : undefined;
    case "status":
      return state.summary ? undefined : "composer.cmuxStatusUnavailable";
    case "mcp":
      // `/mcp <args>` is the agent's own, sent as typed (New Tab too); a bare one needs the chat's servers.
      return state.summary || args?.trim() ? undefined : "composer.cmuxUnavailable";
    case "cd":
      if (state.newTab) return "composer.cmuxCdNewTab";
      return !args?.trim() || cdFolder(args, state.cwd, state.inCloud) ? undefined : "composer.cmuxCdPath";
    case "side":
      // `/side <prompt>` sends the prompt to the side chat; the chat itself gets nothing.
      // No side chat here: a bare one forks into a new tab where acpmux serves that; a prompt has no
      // side chat to go to.
      if (!state.sideAvailable) return state.tabForkable && !args?.trim() ? undefined : "composer.cmuxSideUnavailable";
      if (state.sideFork === "nothingYet") return "notice.forkNothingYet";
      return state.sideFork ? "composer.cmuxForkBusy" : undefined;
    case "continue":
      if (args?.trim() && !resolveHarnessTarget(args, state.targets)) return "composer.cmuxContinueUnknown";
      return state.canContinue ? undefined : "composer.cmuxContinueBusy";
    case "btw":
      if (!state.sideSessions) return "composer.cmuxBtwDisabled";
      if (!args?.trim()) return "composer.cmuxBtwQuestion";
      return state.session && !state.isSideSession ? undefined : "composer.cmuxUnavailable";
  }
}

/// The folder `/cd <folder>` names: an absolute path as typed, or one relative to the chat's folder
/// (`..`, `./src`, `src`), with `.` and `..` resolved and no trailing slash. Undefined when it
/// cannot be read here: `~` (the host's home is not the pane's to spell) or a relative path with
/// no chat folder to read it against. A folderless Cloud chat is the one exception: its fresh
/// folder (`<home>/chats/<chat>`, folderlessCloud.ts) names the machine's home, so `~` and `~/PATH`
/// go there, as `cmux chat cd SESSION ~/PATH` does. Only in a chat on a Cloud machine (`inCloud`):
/// elsewhere `~/chats/x` is a folder like any other.
export function cdFolder(args: string | undefined, cwd: string | undefined, inCloud = false): string | undefined {
  let typed = args?.trim() ?? "";
  // A path pasted in quotes, as a shell would take it.
  if (typed.length >= 2 && (typed[0] === '"' || typed[0] === "'") && typed.at(-1) === typed[0])
    typed = typed.slice(1, -1).trim();
  if (!typed) return undefined;
  if (typed === "~" || typed.startsWith("~/")) {
    const home = inCloud ? cloudChatHome(cwd) : undefined;
    if (!home) return undefined;
    typed = home + typed.slice(1);
  } else if (typed.startsWith("~")) return undefined;
  const base = typed.startsWith("/") ? "" : cwd;
  if (base === undefined || (base && !base.startsWith("/"))) return undefined;
  const parts: string[] = [];
  for (const part of `${base}/${typed}`.split("/")) {
    if (!part || part === ".") continue;
    if (part === "..") parts.pop();
    else parts.push(part);
  }
  return `/${parts.join("/")}`;
}
