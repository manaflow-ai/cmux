// Tool calls that send a message to another agent: `tell-coordinator`, `cmux send`, a write
// into a coordinator mailbox (`coordinator-inbox/<name>.jsonl`), Claude Code's SendMessage,
// cmux-sessions' send_to_session and the acpmux MCP server's send (`acpmux_send` behind the cmux
// server, acpmux_mcp.rs), team_send and inbox_reply. The transcript draws them as message cards (MessageCard.tsx) instead of
// raw shell or JSON. A shell `acpmux send` is acpmuxSends.ts's.
import type { AcpmuxActivity } from "../model";
import { registerHiddenCacheTrimmer } from "./hiddenStringCache";
import { createStringLru } from "./jsonParseCache";
import { mcpCall } from "./mcpCalls";
import { unwrapTruncatedJsonString } from "../subagents/subagent";

/// How the message went out, for the card's quiet label.
export type AgentMessageChannel = "coordinator" | "terminal" | "mailbox" | "agent";

export type AgentMessage = {
  channel: AgentMessageChannel;
  /// Who the sender says it is (`--from`), when the call names it.
  from?: string;
  /// The recipient: a session, a terminal surface or workspace, or a mailbox.
  to?: string;
  /// The name the daemon gave `to` (a SendMessage's subagent, `tool.recipient`): the row reads it
  /// when the page holds no row of the Agent call that named the subagent.
  toName?: string;
  /// The message, or its summary when the tool carries one; empty when it came from stdin.
  text: string;
};

type Tool = NonNullable<AcpmuxActivity["tool"]>;

/// The message a tool call sends, or nil for every other call.
const OPTCHAT_TELL_RE = /^(?:optchat\.)?tell$/;
const SEND_MESSAGE_RE = /^(?:run\s+)?send[ _]?message$/i;
const SEND_TO_SESSION_RE = /^(?:(?:mcp__)?cmux-sessions(?:__|\.))?send_to_session$/;
const ACPMUX_SEND_RE = /^(?:cmux\.)?acpmux_send$/;

export function agentMessage(tool: Tool): AgentMessage | undefined {
  if (tool.command) return commandMessage(tool.command);
  const title = tool.title.trim();
  const chief = mcpCall(tool);
  let parsedInput: Record<string, unknown> | undefined;
  let parsedReady = false;
  const getInput = () => {
    if (!parsedReady) {
      parsedReady = true;
      parsedInput = parseInput(tool.inputSummary);
    }
    return parsedInput;
  };
  const tell = chief
    ? chief.server === "optchat" && chief.tool === "tell"
      ? chief.args
      : undefined
    : OPTCHAT_TELL_RE.test(title)
      ? getInput()
      : undefined;
  if (tell && typeof tell === "object" && !Array.isArray(tell)) {
    const args = tell as Record<string, unknown>;
    if (typeof args.id === "string" && args.id.trim() && typeof args.message === "string")
      return { channel: "agent", to: args.id, text: args.message };
  }
  // Claude Code's `SendMessage` and Antigravity's `send_message` (whose live ACP title is
  // `Run send_message`), by exact name: an MCP tool such as `mcp__gmail__send_message` is not a
  // message to an agent.
  if (SEND_MESSAGE_RE.test(title)) {
    const input = getInput();
    if (input) {
      const to =
        typeof input.to === "string"
          ? input.to
          : typeof input.Recipient === "string"
            ? input.Recipient
            : typeof input.recipient === "string"
              ? input.recipient
              : undefined;
      if (to !== undefined) {
        const body = input.message ?? input.Message ?? input.summary ?? input.content;
        const text = typeof body === "string" ? body : body === undefined ? "" : JSON.stringify(body, null, 2);
        return {
          channel: "agent",
          to,
          ...(tool.recipient ? { toName: tool.recipient } : {}),
          text: oneMessage(text),
        };
      }
    }
  }
  // The cmux-sessions MCP server's message to a chat (session_mcp.rs, #21858), as a harness names
  // an MCP tool: `mcp__cmux-sessions__send_to_session`, `cmux-sessions.send_to_session` or bare.
  if (SEND_TO_SESSION_RE.test(title)) {
    const input = getInput();
    if (input && typeof input.session === "string") {
      return {
        channel: "agent",
        to: input.session,
        text: oneMessage(typeof input.text === "string" ? input.text : ""),
      };
    }
  }
  // The acpmux MCP server's send (acpmux_mcp.rs): `acpmux_send` behind the cmux server
  // (`mcp__cmux__acpmux_send`, Codex's `{server: "cmux", tool: "acpmux_send"}`), `send` on the
  // acpmux server itself, or the tool's bare or dotted name.
  const acpmux = acpmuxSendArgs(chief, title, getInput);
  if (acpmux && typeof acpmux.to === "string" && acpmux.to.trim())
    return {
      channel: "agent",
      to: acpmux.to.trim(),
      text: oneMessage(typeof acpmux.text === "string" ? acpmux.text : ""),
    };
  if (chief) {
    const team = acpmuxTeamMessage(tool, chief);
    if (team) return team;
  }
  // A file tool that creates or appends to a message in a mailbox. A rewrite of an existing
  // file is an edit, whatever folder it is in.
  const diffs = tool.diffs;
  if (diffs && diffs.length === 1) {
    const diff = diffs[0]!;
    const to = mailboxRecipient(diff.path);
    const before = diff.oldText ?? "";
    if (to && diff.newText.startsWith(before))
      return { channel: "mailbox", to, text: oneMessage(diff.newText.slice(before.length)) };
  }
  return undefined;
}

function acpmuxSendArgs(
  call: ReturnType<typeof mcpCall>,
  title: string,
  getInput: () => Record<string, unknown> | undefined,
): Record<string, unknown> | undefined {
  if (call) {
    const named =
      (call.server === "cmux" && call.tool === "acpmux_send") || (call.server === "acpmux" && call.tool === "send");
    return named && call.args && typeof call.args === "object" && !Array.isArray(call.args)
      ? (call.args as Record<string, unknown>)
      : undefined;
  }
  return ACPMUX_SEND_RE.test(title) ? getInput() : undefined;
}

/// The acpmux MCP server's other two messages (acpmux_mcp.rs): `team_send` `{to, body}` to a team
/// address, and `inbox_reply` `{thread, text}`, which goes to the thread's newest sender. The reply
/// names its recipient only in its JSON result (`sessionId`); most harnesses keep the text ("Sent
/// into thread …"), so the recipient falls back to the sender a `from:<sender>[/pr:N]` thread
/// names, else the thread (`pr:N`, `topic:T`) (hub/inbox.rs `thread_key`).
function acpmuxTeamMessage(tool: Tool, call: ReturnType<typeof mcpCall>): AgentMessage | undefined {
  if (call?.server !== "acpmux" || !call.args || typeof call.args !== "object" || Array.isArray(call.args))
    return undefined;
  const args = call.args as Record<string, unknown>;
  if (call.tool === "team_send" && typeof args.to === "string" && args.to.trim())
    return { channel: "agent", to: args.to.trim(), text: oneMessage(typeof args.body === "string" ? args.body : "") };
  if (call.tool !== "inbox_reply" || typeof args.thread !== "string" || !args.thread.trim()) return undefined;
  const thread = args.thread.trim();
  const result = parseInput(tool.output?.trim());
  const structured = result?.structuredContent;
  const directSession = result?.sessionId;
  const structuredSession =
    structured && typeof structured === "object" ? (structured as Record<string, unknown>).sessionId : undefined;
  const session =
    typeof directSession === "string" && directSession.trim() !== ""
      ? directSession
      : typeof structuredSession === "string" && structuredSession.trim() !== ""
        ? structuredSession
        : undefined;
  const sender = FROM_SENDER_RE.exec(thread)?.[1];
  return {
    channel: "agent",
    to: session?.trim() ?? sender ?? thread,
    text: oneMessage(typeof args.text === "string" ? args.text : ""),
  };
}

const parsedMessageInputCache = createStringLru<Record<string, unknown> | undefined>(256);

function parseInput(summary: string | undefined): Record<string, unknown> | undefined {
  if (!summary) return undefined;
  let i = 0;
  const len = summary.length;
  while (i < len) {
    const c = summary.charCodeAt(i);
    if (c !== 32 && c !== 9 && c !== 10 && c !== 13) break;
    i += 1;
  }
  if (i >= len || summary.charCodeAt(i) !== 123) return undefined;
  return parsedMessageInputCache.getOrCompute(summary, (raw) => {
    try {
      const value = JSON.parse(raw);
      return value && typeof value === "object" && !Array.isArray(value) ? value : undefined;
    } catch {
      return undefined;
    }
  });
}

const MAILBOX_RE = /(?:^|\/)coordinator-inbox\/([\w-]+)\.jsonl$/;
const FROM_SENDER_RE = /^from:([^/]+)/;
const ENV_ASSIGN_RE = /^\w+=/;
const NO_AGENT_RE =
  /\bno (?:such |agent |session )?(?:agent|session|teammate|recipient)\b|\bno_session\b|\b(?:agent|session|recipient|teammate)\b[^.\n]{0,40}\bnot found\b|\bunknown (?:agent|session|recipient|teammate)\b|\b(?:cloud )?vm\b[^.\n]{0,40}\bdeleted\b/i;
const STOPPED_RE =
  /\b(?:stopped|cancelled|canceled|won['’]t be resumed|not running|no longer running|has exited|exited|was killed|has ended|terminated)\b/i;
const FLAG_WORD_RE = /^-[a-zA-Z]+$/;
const ESCAPED_NEWLINE_RE = /\\n/g;
const EMPTY_WORDS: string[] = [];

/// The recipient of a coordinator mailbox, `coordinator-inbox/<name>.jsonl`, the one mailbox
/// convention agents write. Any other folder named inbox (`first-party-apps/inbox/strings/`,
/// `src/inbox/reducer.ts`) holds source files.
export function mailboxRecipient(path: string): string | undefined {
  if (!path.includes("coordinator-inbox/")) return undefined;
  return MAILBOX_RE.exec(path)?.[1];
}

/// Steps that only set up the shell (`cd x && tell-coordinator …`). Any other step does work of
/// its own, whose command line and output the transcript keeps.
const SETUP = new Set(["cd", "pushd", "export", "set", "true", ":", "wait"]);
/// Steps that feed the message when piped into it (`echo hi | tell-coordinator -`).
const FEEDS = new Set(["echo", "printf", "cat"]);

/// A shell command line's message: a command that does nothing but send one. A command that
/// also builds, pushes or tests (`git push && tell-coordinator "pushed"`) stays a command row,
/// so its output stays reachable.
const COMMAND_MESSAGES_KEPT = 2000;
const COMMAND_MESSAGES_MAX_KEY_CHARS = 16_384;
const COMMAND_MESSAGES_MAX_TOTAL_CHARS = 512_000;

export function commandMessage(command: string): AgentMessage | undefined {
  if (command.length > COMMAND_MESSAGES_MAX_KEY_CHARS) {
    const direct = readCommandMessage(command);
    return direct ? { ...direct } : undefined;
  }
  let kept = commandMessages.get(command);
  if (kept !== undefined) {
    commandMessages.delete(command);
    commandMessages.set(command, kept);
    return kept ? { ...kept } : undefined;
  }
  kept = readCommandMessage(command) ?? null;
  commandMessages.set(command, kept);
  commandMessagesChars += command.length;
  while (
    commandMessages.size > COMMAND_MESSAGES_KEPT ||
    (commandMessages.size > 1 && commandMessagesChars > COMMAND_MESSAGES_MAX_TOTAL_CHARS)
  ) {
    const oldest = commandMessages.keys().next().value;
    if (oldest === undefined) break;
    commandMessages.delete(oldest);
    commandMessagesChars = Math.max(0, commandMessagesChars - oldest.length);
  }
  return kept ? { ...kept } : undefined;
}

const commandMessages = new Map<string, AgentMessage | null>();
let commandMessagesChars = 0;

registerHiddenCacheTrimmer(() => {
  const dropped = commandMessages.size;
  if (dropped === 0) return 0;
  commandMessages.clear();
  commandMessagesChars = 0;
  return dropped;
});

/// Finds `needle` in `haystack` at or after `from`, allowing only quote/backslash chars (`'`, `"`, `\`)
/// between consecutive characters of `needle`. Returns the index past the match, or -1 if absent.
/// Sound because `parseStep` only strips quotes and backslashes: any other character between two
/// letters of `needle` remains in the parsed word or splits it.
function findQuotedToken(haystack: string, needle: string, from: number): number {
  const direct = haystack.indexOf(needle, from);
  if (direct >= 0) return direct + needle.length;
  const hLen = haystack.length;
  const nLen = needle.length;
  const firstChar = needle[0]!;
  let pos = from;
  while (pos < hLen) {
    pos = haystack.indexOf(firstChar, pos);
    if (pos < 0) return -1;
    let hi = pos + 1;
    let ni = 1;
    while (ni < nLen && hi < hLen) {
      const c = haystack.charCodeAt(hi);
      if (c === needle.charCodeAt(ni)) {
        ni += 1;
        hi += 1;
      } else if (c === 39 || c === 34 || c === 92) {
        hi += 1;
      } else {
        break;
      }
    }
    if (ni === nLen) return hi;
    pos += 1;
  }
  return -1;
}

/// Sound pre-filter for `readCommandMessage`: `stepMessage` matches only `tell-coordinator`,
/// `cmux`/`cmux-debug-cli.sh` followed by `send`, or a `coordinator-inbox/<name>.jsonl` target.
function mayNameAgentMessageCommand(command: string): boolean {
  const hasQuoteOrEsc = command.indexOf("'") >= 0 || command.indexOf('"') >= 0 || command.indexOf("\\") >= 0;
  if (!hasQuoteOrEsc) {
    if (command.indexOf("tell-coordinator") >= 0) return true;
    const cmuxAt = command.indexOf("cmux");
    if (cmuxAt >= 0 && command.indexOf("send", cmuxAt + 4) >= 0) return true;
    const inboxAt = command.indexOf("coordinator-inbox/");
    if (inboxAt >= 0 && command.indexOf(".jsonl", inboxAt + 18) >= 0) return true;
    return false;
  }
  const cmuxEnd = findQuotedToken(command, "cmux", 0);
  if (cmuxEnd >= 0 && findQuotedToken(command, "send", cmuxEnd) >= 0) return true;
  if (findQuotedToken(command, "tell-coordinator", 0) >= 0) return true;
  const inboxEnd = findQuotedToken(command, "coordinator-inbox/", 0);
  if (inboxEnd >= 0 && findQuotedToken(command, ".jsonl", inboxEnd) >= 0) return true;
  return false;
}

function readCommandMessage(command: string): AgentMessage | undefined {
  if (!mayNameAgentMessageCommand(command)) {
    return undefined;
  }
  const { body: heredoc, stripped } = splitHeredoc(command);
  const rawSteps = shellStepParts(stripped);
  const steps: { words: string[]; redirects: string[]; pipesNext: boolean }[] = [];
  for (let i = 0; i < rawSteps.length; i += 1) {
    const raw = rawSteps[i]!;
    const { words, redirects } = parseStep(raw.text);
    // `CMUX_TAG=x scripts/cmux-debug-cli.sh send …`: assignments before the program are not it.
    let program = -1;
    for (let j = 0; j < words.length; j += 1) {
      if (!ENV_ASSIGN_RE.test(words[j]!)) {
        program = j;
        break;
      }
    }
    steps.push({
      words: program < 0 ? EMPTY_WORDS : program === 0 ? words : words.slice(program),
      redirects,
      pipesNext: raw.pipesNext,
    });
  }
  for (let index = 0; index < steps.length; index += 1) {
    const step = steps[index]!;
    const fed = steps[index - 1]?.pipesNext ? echoedText(steps[index - 1]!.words) : undefined;
    const message = stepMessage(step.words, step.redirects, heredoc ?? fed);
    if (!message) continue;
    // Text read from a file (`tell-coordinator - < note.md`, `cat note.md | …`) is not in the
    // command line; a card would have nothing to show, so the command row keeps its output.
    if (!message.text) return undefined;
    const alone = steps.every((other, at) => {
      if (at === index) return true;
      const program = other.words[0]?.split("/").pop() ?? "";
      return SETUP.has(program) || (FEEDS.has(program) && at === index - 1 && other.pipesNext);
    });
    return alone ? message : undefined;
  }
  return undefined;
}

/// One step's message, with `input` the text a here-document or piped echo gives it.
function stepMessage(words: string[], redirects: string[], input: string | undefined): AgentMessage | undefined {
  const rawProgram = words[0];
  const slash = rawProgram ? rawProgram.lastIndexOf("/") : -1;
  const program = rawProgram ? (slash >= 0 ? rawProgram.slice(slash + 1) : rawProgram) : undefined;
  if (program === "tell-coordinator") return coordinatorMessage(words.slice(1), input);
  if ((program === "cmux" || program === "cmux-debug-cli.sh") && words[1] === "send")
    return sendMessage(words.slice(2));
  // `echo … >> coordinator-inbox/leo.jsonl` or `… | tee -a coordinator-inbox/leo.jsonl`. A write
  // with no text (`: > …`, which empties the mailbox) sends nothing.
  let to: string | undefined;
  if (program === "tee") {
    for (let i = 1; i < words.length; i += 1) {
      const word = words[i]!;
      if (word.charCodeAt(0) === 45) continue;
      to = mailboxRecipient(word);
      if (to) break;
    }
  } else {
    for (let i = 0; i < redirects.length; i += 1) {
      to = mailboxRecipient(redirects[i]!);
      if (to) break;
    }
  }
  if (!to) return undefined;
  const text = oneMessage(input ?? echoedText(words) ?? "");
  return text ? { channel: "mailbox", to, text } : undefined;
}

/// `--name value` or `--name=value`: the value and how many words it took, or nil for another word.
function option(args: readonly string[], index: number, name: string): [string | undefined, number] | undefined {
  const word = args[index]!;
  if (word === name) return [args[index + 1], 2];
  if (word.startsWith(`${name}=`)) return [word.slice(name.length + 1), 1];
  return undefined;
}

/// `tell-coordinator [--to NAME] [--re ID] [--from CLAIM] TEXT|-`, read as the script reads it:
/// options until the first other word, which starts the text. Without `--to` it goes to the
/// coordinator; `-h` or `--help` among the options sends nothing.
function coordinatorMessage(args: string[], input: string | undefined): AgentMessage | undefined {
  const message: AgentMessage = { channel: "coordinator", to: "coordinator", text: "" };
  let index = 0;
  for (; index < args.length; index += 2) {
    const word = args[index];
    if (word === "-h" || word === "--help") return undefined;
    if (word === "--to") message.to = args[index + 1] ?? message.to;
    else if (word === "--from") message.from = args[index + 1];
    else if (word !== "--re") break;
  }
  const text = args.slice(index).join(" ");
  message.text = oneMessage(text === "-" || !text ? (input ?? "") : text);
  return message;
}

/// `cmux send [--workspace W] [--surface S] TEXT`: typed into another terminal, usually another agent's.
function sendMessage(args: string[]): AgentMessage | undefined {
  if (args.includes("--help") || args.includes("-h")) return undefined;
  let workspace: string | undefined;
  let surface: string | undefined;
  const rest: string[] = [];
  for (let index = 0; index < args.length;) {
    const inWorkspace = option(args, index, "--workspace");
    const inSurface = option(args, index, "--surface");
    if (inWorkspace) workspace = inWorkspace[0];
    else if (inSurface) surface = inSurface[0];
    else if (!args[index]!.startsWith("--")) rest.push(args[index]!);
    index += (inWorkspace ?? inSurface)?.[1] ?? 1;
  }
  return { channel: "terminal", to: surface ?? workspace, text: oneMessage(rest.join(" ")) };
}

/// How far a send got, as one word on its line (Leo 2026-10-21: the raw result is "immediately
/// TMI"): from the call's state and what it printed. Claude Code's SendMessage answers with JSON
/// (`{"success":true,"message":"Message queued for delivery to …"}`), `acpmux send --no-wait`
/// prints `sent STATE id=ID to=TARGET` first (older builds `queued` or `steered`; `--json`'s
/// `{"queued":…,"steered":…}`), tell-coordinator its
/// receipt (`delivered to leoli-24 (id …)`). Anything else that finished reads as sent; a result
/// that says it failed reads as failed.
export type Delivery = "sending" | "sent" | "queued" | "delivered" | "failed";

export function messageDelivery(
  tool: Pick<Tool, "status" | "exitCode" | "output">,
  message?: Pick<AgentMessage, "channel" | "text" | "to">,
): Delivery {
  if (tool.status === "pending" || tool.status === "in_progress") return "sending";
  if (tool.status === "failed" || (tool.exitCode !== undefined && tool.exitCode !== 0)) return "failed";
  // A mailbox write prints what it wrote (`tee -a`), never a receipt: its words are the message's.
  if (message?.channel === "mailbox") return "sent";
  const words = (text: string) => receiptWords(text, message);
  const output = (tool.output ?? "").trim();
  if (!output) return "sent";
  const value = parseJson(output);
  if (value && typeof value === "object" && !Array.isArray(value)) {
    const result = value as Record<string, unknown>;
    const error = typeof result.error === "string" ? result.error.trim() : result.error;
    if (
      result.success === false ||
      result.ok === false ||
      result.isError === true ||
      (error !== undefined && error !== null && error !== "" && error !== false)
    )
      return "failed";
    if (result.steered === true || result.delivered === true) return "delivered";
    if (result.queued === true) return "queued";
    const said =
      typeof result.message === "string"
        ? result.message
        : typeof result.status === "string"
          ? result.status
          : typeof result.result === "string"
            ? result.result
            : undefined;
    return said !== undefined ? deliveryWords(words(said)) : "sent";
  }
  const text = words(output);
  return text ? deliveryWords(text) : "sent";
}

/// A receipt's own words: without the message echoed back whole on its first lines ("the earlier
/// message was not delivered" is the message, not its receipt) and without the recipient's name
/// after "to" (a session named `undelivered` is not a failure). Only whole lines and the name are
/// cut, so a short message ("not") never erases the receipt's words.
const ESCAPE_RE = /[.*+?^${}()|[\]\\]/g;
const TO_STRIP_CACHE = new Map<string, RegExp>();
const SENT_LINE_RE = /^\s*sent (queued|held|delivered|steered) id=\S* to=/;
const OUTCOME_LINE_RE = /^\s*outcome\s*:\s*(queued|done|noop|refused)\b/i;
const ERROR_LINE_RE = /^\s*(?:error|failed|failure)\b/im;
const UNDELIVERED_RE =
  /(?:\bnot|\bnever|n['’]t)\s+(?:be\s+|been\s+)?(?:delivered|sent|queued)\b|\bfailed to (?:deliver|send|queue)\b|(?<![\w-])undeliver(?:able|ed)?(?![\w-])/i;
const QUEUED_WORD_RE = /\bqueued\b/i;
const STEERED_LINE_RE = /^\s*steered\s*$/im;
const DELIVERED_WORD_RE = /\bdelivered\b/i;

function hasNonAscii(value: string): boolean {
  for (let i = 0; i < value.length; i += 1) {
    if (value.charCodeAt(i) > 0x7f) return true;
  }
  return false;
}

function toStripRegex(target: string): RegExp {
  let re = TO_STRIP_CACHE.get(target);
  if (re) TO_STRIP_CACHE.delete(target);
  else {
    re = new RegExp(`\\bto\\s+${target.replace(ESCAPE_RE, "\\$&")}(?![\\w-])`, "gi");
    if (TO_STRIP_CACHE.size >= 64) TO_STRIP_CACHE.delete(TO_STRIP_CACHE.keys().next().value!);
  }
  TO_STRIP_CACHE.set(target, re);
  return re;
}

function receiptWords(text: string, message?: Pick<AgentMessage, "text" | "to">): string {
  let rest = text.trim();
  const echoed = message?.text.trim();
  if (echoed && (rest === echoed || rest.startsWith(`${echoed}\n`))) rest = rest.slice(echoed.length).trim();
  const to = message?.to?.trim();
  if (to && rest.length >= to.length + 3) {
    const lowerRest = rest.toLowerCase();
    if (lowerRest.includes("to") && (hasNonAscii(to) || lowerRest.includes(to.toLowerCase()))) {
      rest = rest.replace(toStripRegex(to), "to");
    }
  }
  return rest;
}

/// A send's printed words, read for how far it got.
function deliveryWords(text: string): Delivery {
  // `acpmux send`'s stable first line, `sent STATE id=ID to=TARGET`: its state alone, so a
  // recipient named like a failure word is never read as one.
  const sent = SENT_LINE_RE.exec(text)?.[1];
  if (sent) return sent === "queued" || sent === "held" ? "queued" : "delivered";
  // Chief's tell tool returns a plain-text outcome rather than JSON. Refusals are
  // successful tool calls at the transport layer, so the generic empty-output
  // fallback would otherwise label a cancelled or deleted agent as Sent.
  const outcome = OUTCOME_LINE_RE.exec(text)?.[1]?.toLowerCase();
  if (outcome === "refused") return "failed";
  if (outcome === "queued") return "queued";
  if (outcome === "done" || outcome === "noop") return "sent";
  if (ERROR_LINE_RE.test(text)) return "failed";
  // "could not be delivered", "wasn't delivered", "failed to deliver", "undeliverable".
  if (UNDELIVERED_RE.test(text)) return "failed";
  if (QUEUED_WORD_RE.test(text)) return "queued";
  if (STEERED_LINE_RE.test(text) || DELIVERED_WORD_RE.test(text)) return "delivered";
  return "sent";
}

/// Why a send was not delivered, when its result says (Leo 2026-10-21: a card read "Sent" over a
/// `success:false` result, "was stopped by the user and won't be resumed"): the agent it went to
/// was stopped, no agent goes by that name, or (`other`) the result does not say.
export type NotDelivered = "stopped" | "noAgent" | "other";

export function notDeliveredReason(tool: Pick<Tool, "output">): NotDelivered {
  const output = (tool.output ?? "").trim();
  const value = parseJson(output);
  const result =
    value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : undefined;
  const text =
    result !== undefined
      ? typeof result.error === "string"
        ? result.error
        : typeof result.message === "string"
          ? result.message
          : typeof result.reason === "string"
            ? result.reason
            : typeof result.result === "string"
              ? result.result
              : output
      : output;
  if (NO_AGENT_RE.test(text)) return "noAgent";
  if (STOPPED_RE.test(text)) return "stopped";
  return "other";
}

const parsedMessageOutputCache = createStringLru<unknown>(256);

function parseJson(text: string): unknown {
  if (!text.startsWith("{")) return undefined;
  return parsedMessageOutputCache.getOrCompute(text, (raw) => {
    try {
      return JSON.parse(raw);
    } catch {
      return undefined;
    }
  });
}

const HEREDOC = /<<-?\s*(['"]?)(\w+)\1[^\n]*\n/;

function findHeredocEnd(command: string, from: number, delimiter: string): { start: number; end: number } | undefined {
  const len = command.length;
  const dLen = delimiter.length;
  let lineStart = from;
  while (lineStart <= len) {
    const nl = command.indexOf("\n", lineStart);
    const lineEnd = nl === -1 ? len : nl;
    if (lineEnd - lineStart >= dLen) {
      let s = lineStart;
      while (s < lineEnd) {
        const c = command.charCodeAt(s);
        if (c !== 32 && c !== 9 && c !== 13 && c !== 11 && c !== 12) break;
        s += 1;
      }
      let e = lineEnd;
      while (e > s) {
        const c = command.charCodeAt(e - 1);
        if (c !== 32 && c !== 9 && c !== 13 && c !== 11 && c !== 12) break;
        e -= 1;
      }
      if (e - s === dLen && command.startsWith(delimiter, s)) {
        return { start: lineStart, end: lineEnd };
      }
    }
    if (nl === -1) break;
    lineStart = nl + 1;
  }
  return undefined;
}

/// Splits the command's first here-document (`<<'EOF' … EOF`) into its body and the command with
/// that body cut out in one pass so the body's lines are not read as shell steps.
function splitHeredoc(command: string): { body: string | undefined; stripped: string } {
  if (!command.includes("<<")) return { body: undefined, stripped: command };
  const start = HEREDOC.exec(command);
  if (!start) return { body: undefined, stripped: command };
  const bodyStart = start.index + start[0].length;
  const end = findHeredocEnd(command, bodyStart, start[2]!);
  if (!end) {
    return { body: command.slice(bodyStart), stripped: command.slice(0, bodyStart) };
  }
  return {
    body: command.slice(bodyStart, end.start),
    stripped: command.slice(0, bodyStart) + command.slice(end.end),
  };
}

/// A command line's steps, split at `&&`, `||`, `|`, `&`, `;` and line breaks outside quotes.
/// An `&` in a redirect (`2>&1`, `&>`) is part of its step.
export function shellSteps(command: string): string[] {
  return shellStepParts(command).map((step) => step.text);
}

/// The steps, each with whether it pipes into the next (`|`, not `||`).
function shellStepParts(command: string): { text: string; pipesNext: boolean }[] {
  const steps: { text: string; pipesNext: boolean }[] = [];
  const len = command.length;
  let stepStart = 0;
  let quote = 0;
  for (let index = 0; index < len; index += 1) {
    const code = command.charCodeAt(index);
    if (quote !== 0) {
      if (code === quote) quote = 0;
      else if (code === 92 && quote === 34 && index + 1 < len) index += 1;
      continue;
    }
    if (code === 92) {
      if (index + 1 < len) index += 1;
      continue;
    }
    if (code === 39 || code === 34) {
      quote = code;
      continue;
    }
    const redirect =
      code === 38 &&
      ((index > 0 && command.charCodeAt(index - 1) === 62) ||
        (index + 1 < len && command.charCodeAt(index + 1) === 62));
    if (code === 59 || code === 10 || code === 124 || (code === 38 && !redirect)) {
      const doubled = index + 1 < len && command.charCodeAt(index + 1) === code;
      const text = command.slice(stepStart, index).trim();
      if (text) steps.push({ text, pipesNext: code === 124 && !doubled });
      if (doubled) index += 1;
      stepStart = index + 1;
    }
  }
  const tail = command.slice(stepStart).trim();
  if (tail) steps.push({ text: tail, pipesNext: false });
  return steps;
}

/// What `echo` or `printf` prints, when the step is one.
function echoedText(words: readonly string[] | undefined): string | undefined {
  if (words?.[0] !== "echo" && words?.[0] !== "printf") return undefined;
  let out = "";
  let hasArg = false;
  for (let i = 1; i < words.length; i += 1) {
    const word = words[i]!;
    if (FLAG_WORD_RE.test(word)) continue;
    out = hasArg ? `${out} ${word}` : word;
    hasArg = true;
  }
  return out;
}

/// A message's text with line breaks kept and the surrounding blank space trimmed.
function oneMessage(text: string): string {
  return unwrapTruncatedJsonString(text).replace(ESCAPED_NEWLINE_RE, "\n").trim();
}

function isAllAsciiDigits(text: string): boolean {
  const len = text.length;
  if (len === 0) return false;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c < 48 || c > 57) return false;
  }
  return true;
}

const NON_ASCII_SPACE_RE = /\s/;

function isSpaceCode(line: string, index: number, code: number): boolean {
  if (code < 128) return code === 32 || code === 9 || code === 10 || code === 13 || code === 11 || code === 12;
  return NON_ASCII_SPACE_RE.test(line[index]!);
}

/// A command step's words as a POSIX shell reads quotes and backslashes, and the files its
/// output redirects (`>`, `>>`, `&>`) write. An input redirect or here-document takes its word
/// from neither; a file descriptor before a redirect (`2>&1`) is not a word.
export function parseStep(line: string): { words: string[]; redirects: string[] } {
  const len = line.length;
  const words: string[] = [];
  const redirects: string[] = [];
  let word = "";
  let quote = 0;
  let started = false;
  /// Where the next word goes: an argument, a redirect's file, or nowhere (`<`, `>&1`).
  let into: "word" | "redirect" | "skip" = "word";
  const end = () => {
    if (!started) return;
    if (into === "word") words.push(word);
    else if (into === "redirect") redirects.push(word);
    into = "word";
    word = "";
    started = false;
  };
  for (let index = 0; index < len; index += 1) {
    const code = line.charCodeAt(index);
    if (quote !== 0) {
      if (code === quote) {
        quote = 0;
      } else if (quote === 39) {
        const close = line.indexOf("'", index);
        if (close < 0) {
          word += line.slice(index);
          break;
        }
        word += line.slice(index, close);
        index = close;
        quote = 0;
      } else {
        let segStart = index;
        while (index < len) {
          const dc = line.charCodeAt(index);
          if (dc === 34) {
            if (index > segStart) word += line.slice(segStart, index);
            quote = 0;
            break;
          }
          // In double quotes a backslash escapes only $ ` " \ and a line break; elsewhere it stays.
          if (dc === 92 && index + 1 < len) {
            const next = line.charCodeAt(index + 1);
            if (next === 36 || next === 96 || next === 34 || next === 92 || next === 10) {
              if (index > segStart) word += line.slice(segStart, index);
              index += 1;
              segStart = index;
            }
          }
          index += 1;
        }
        if (quote !== 0 && index > segStart) word += line.slice(segStart, index);
      }
    } else if (code === 39 || code === 34) {
      quote = code;
      started = true;
    } else if (code === 92 && index + 1 < len) {
      word += line[++index]!;
      started = true;
    } else if (isSpaceCode(line, index, code)) {
      end();
    } else if (code === 62 || code === 60) {
      // `2>`: the digits before a redirect name a descriptor, not a word.
      if (started && isAllAsciiDigits(word)) {
        word = "";
        started = false;
      }
      end();
      if (index + 1 < len && line.charCodeAt(index + 1) === code) index += 1;
      if (index + 1 < len && line.charCodeAt(index + 1) === 38) {
        index += 1;
        into = "skip";
      } else into = code === 62 ? "redirect" : "skip";
    } else if (code === 38 && index + 1 < len && line.charCodeAt(index + 1) === 62) {
      end();
    } else {
      const segStart = index;
      started = true;
      index += 1;
      while (index < len) {
        const uc = line.charCodeAt(index);
        if (
          uc === 39 ||
          uc === 34 ||
          uc === 92 ||
          uc === 62 ||
          uc === 60 ||
          (uc === 38 && index + 1 < len && line.charCodeAt(index + 1) === 62) ||
          isSpaceCode(line, index, uc)
        ) {
          break;
        }
        index += 1;
      }
      word += line.slice(segStart, index);
      index -= 1;
    }
  }
  end();
  return { words, redirects };
}

/// A step's words, without its redirects.
export function shellWords(line: string): string[] {
  return parseStep(line).words;
}
