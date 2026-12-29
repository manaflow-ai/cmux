// l10n-allow-file: shell commands and the prompt an agent reads, never interface text.
/// `/customize …` in a chat: customize cmux by asking (cmuxterm-hq
/// `plans/cmux-next/customize-by-asking/DESIGN.md`).
///
/// The chat's own agent does the work with `cmux customize`, the same verbs the CLI and the
/// `customize_*` MCP tools run, so this file only says what the agent is asked. A wish opens (or
/// goes on with) the draft and the agent edits live; a verb (`/customize apply`) runs that verb.
/// The text is short on purpose: it is what the person's own message shows in the transcript.

/// The verbs a person types after `/customize`, with what may follow each.
const VERBS: Readonly<Record<string, "none" | "number" | "name" | "note" | "try">> = {
  status: "none",
  diff: "none",
  apply: "note",
  discard: "none",
  rollback: "number",
  undo: "number",
  generations: "none",
  history: "none",
  profiles: "none",
  show: "number",
  save: "name",
  use: "name",
  try: "try",
  keep: "none",
  revert: "none",
};

/// One shell word: single quotes, with a quote inside closed and reopened.
export function shellWord(text: string): string {
  return `'${text.replaceAll("'", "'\\''")}'`;
}

const WS_SPLIT_RE = /\s+/;
const GEN_NUMBER_RE = /^#?\d+$/;
const PROFILE_NAME_RE = /^[a-z0-9][a-z0-9_-]*$/;
const MINUTES_RE = /^\d+(\.\d+)?$/;
const CUSTOMIZE_MSG_RE = /^\/customize(?:\s+([\s\S]*))?$/i;

/// The `cmux customize` command a typed verb names, or undefined when `args` is a wish.
export function customizeVerb(args: string): string | undefined {
  const trimmed = args.trim();
  if (!trimmed) return "cmux customize status";
  const words = trimmed.split(WS_SPLIT_RE);
  const lower = words[0]!.toLowerCase();
  const takes = VERBS[lower];
  if (!takes) return undefined;
  const restLen = words.length - 1;
  const name = lower === "undo" ? "rollback" : lower === "history" ? "generations" : lower;
  if (takes === "none") return restLen === 0 ? `cmux customize ${name}` : undefined;
  if (takes === "number") {
    if (restLen === 0 && name === "rollback") return "cmux customize rollback";
    const arg = words[1];
    return restLen === 1 && arg !== undefined && GEN_NUMBER_RE.test(arg)
      ? `cmux customize ${name} ${arg.startsWith("#") ? arg.slice(1) : arg}`
      : undefined;
  }
  if (takes === "try") {
    // `try`, `try NAME`, `try NAME MINUTES`: a try-on of the preview or a profile that reverts by
    // itself. "try a darker theme" is a wish.
    if (restLen === 0) return "cmux customize try";
    const profile = words[1]!;
    if (!PROFILE_NAME_RE.test(profile) || restLen > 2) return undefined;
    if (restLen === 1) return `cmux customize try ${profile}`;
    const minutes = words[2]!;
    return MINUTES_RE.test(minutes) ? `cmux customize try ${profile} --minutes ${minutes}` : undefined;
  }
  if (takes === "name") {
    // A profile name; anything else after `save` or `use` reads as a wish ("use a darker theme").
    if (restLen === 0 || !PROFILE_NAME_RE.test(words[1]!)) return undefined;
    if (name === "use") return restLen === 1 ? `cmux customize use ${words[1]}` : undefined;
    const note = restLen > 1 ? words.slice(2).join(" ") : "";
    return `cmux customize save ${words[1]}${note ? ` ${shellWord(note)}` : ""}`;
  }
  // `apply` alone or with a short label; "apply a night theme" is a wish, as it is in the CLI.
  return restLen === 0 ? "cmux customize apply" : undefined;
}

/// The prompt a typed `/customize ARGS` sends to the chat's agent.
export function customizePrompt(args: string): string {
  const verb = customizeVerb(args);
  if (verb) return `Run \`${verb}\` and tell me what it says, in a sentence or two.`;
  const wish = args.trim();
  return [
    `Customize cmux: ${wish}`,
    "",
    `Run \`cmux customize brief -- ${shellWord(wish)}\` and do what it prints. I am watching the window, and every file you save shows there at once as a preview. Do not apply or discard it; I will.`,
  ].join("\n");
}

/// A whole typed message that is `/customize …`, as the prompt it sends; undefined for any other.
export function customizeMessage(text: string): string | undefined {
  const match = CUSTOMIZE_MSG_RE.exec(text.trim());
  return match ? customizePrompt(match[1] ?? "") : undefined;
}

/// Whether the chat a prompt is about to start runs somewhere other than this machine's own
/// files: Cloud or Sandboxed picked for a chat with no turn yet, another machine, or a saved
/// environment that is not a place on this one. A started chat answers by its own host instead:
/// a Cloud one by `inCloud`, one on another machine of the person's by its `peer` here.
/// `/customize` is refused there: its agent would change that machine's cmux, or a sandbox's copy.
export function newChatRunsElsewhere(pick: {
  started?: boolean;
  /// A started chat on another machine of the person's (the chat's `summary.peer`).
  peer?: boolean;
  mode?: "persistent" | "sandboxed" | "cloud" | undefined;
  machine?: boolean;
  environmentKind?: string | undefined;
}): boolean {
  if (pick.started) return Boolean(pick.peer);
  if (pick.mode === "cloud" || pick.mode === "sandboxed") return true;
  return Boolean(pick.machine) || (pick.environmentKind !== undefined && pick.environmentKind !== "local");
}
