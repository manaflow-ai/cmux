import { agentKey } from "../shared/agentKey";

/// Claude Code slash commands that need its terminal UI. Sent through acpmux, Claude Code answers
/// them only with "isn't available in this environment" (2.1.299), and before acpmux ended such a
/// turn they left the chat running (cosmic-gray, 2026-10-14). The composer keeps them and names
/// the cmux control that does the job instead.

/// What to use instead: the access menu, the model picker, or nothing in cmux.
export type CliOnlyUse = "access" | "model" | "terminal";

/// Any form of these needs the terminal.
const ALWAYS = new Map<string, CliOnlyUse>([
  ["permissions", "access"],
  ["allowed-tools", "access"],
  ["logout", "terminal"],
  ["doctor", "terminal"],
  ["terminal-setup", "terminal"],
  ["vim", "terminal"],
  ["theme", "terminal"],
  ["ide", "terminal"],
  ["statusline", "terminal"],
  ["privacy-settings", "terminal"],
  ["color", "terminal"],
  ["focus", "terminal"],
  ["exit", "terminal"],
  ["quit", "terminal"],
]);

/// `/config key=value` still needs the terminal. `/model`, `/resume` and `/login` are cmux GUI
/// commands (cmuxCommands.ts); the composer handles them instead.
const BARE = new Map<string, CliOnlyUse>([["config", "terminal"]]);

const ESCAPED_MD_PUNCT = /\\([!-/:-@[-`{-~])/g;
const UNICODE_WS = /\s/;

function isAsciiSpace(c: number): boolean {
  return c === 32 || (c >= 9 && c <= 13);
}

function isSpaceAt(text: string, index: number): boolean {
  const c = text.charCodeAt(index);
  if (c < 128) return isAsciiSpace(c);
  return UNICODE_WS.test(text[index]!);
}

function isClaudeHarness(harness: string | undefined): boolean {
  if (!harness) return false;
  if (harness === "claude") return true;
  const len = harness.length;
  let i = 0;
  while (i < len) {
    const c = harness.charCodeAt(i);
    if (c === 45 || c === 95 || isAsciiSpace(c)) {
      i += 1;
      continue;
    }
    if (c >= 128) return agentKey(harness) === "claude";
    break;
  }
  if (len - i < 6) return false;
  const TARGET = "claude";
  for (let k = 0; k < 6; k++) {
    let c = harness.charCodeAt(i + k);
    if (c >= 65 && c <= 90) c |= 32;
    if (c !== TARGET.charCodeAt(k)) return false;
  }
  const end = i + 6;
  if (end === len) return true;
  const next = harness.charCodeAt(end);
  if (next === 45 || next === 95 || isAsciiSpace(next)) return true;
  if (next >= 128) return agentKey(harness) === "claude";
  return false;
}

function equalsAsciiLower(value: string, lowerTarget: string): boolean {
  const len = lowerTarget.length;
  if (value.length !== len) return false;
  for (let i = 0; i < len; i++) {
    let c = value.charCodeAt(i);
    if (c >= 128) return value.toLowerCase() === lowerTarget;
    if (c >= 65 && c <= 90) c |= 32;
    if (c !== lowerTarget.charCodeAt(i)) return false;
  }
  return true;
}

/// The terminal-only command `prompt` is, for a Claude chat; undefined otherwise.
export function cliOnlyCommand(
  prompt: string,
  harness: string | undefined,
): { name: string; use: CliOnlyUse } | undefined {
  // Variants ("claude-sr") run the same Claude Code.
  if (!isClaudeHarness(harness)) return undefined;
  const len = prompt.length;
  let start = 0;
  while (start < len && isSpaceAt(prompt, start)) start += 1;
  if (start >= len || prompt.charCodeAt(start) !== 47) return undefined;
  const nameStart = start + 1;
  if (nameStart >= len) return undefined;
  const first = prompt.charCodeAt(nameStart);
  if (!((first >= 65 && first <= 90) || (first >= 97 && first <= 122))) return undefined;
  let hasUpper = first >= 65 && first <= 90;
  let i = nameStart + 1;
  while (i < len) {
    const c = prompt.charCodeAt(i);
    if (c >= 97 && c <= 122) {
      i += 1;
    } else if (c >= 65 && c <= 90) {
      hasUpper = true;
      i += 1;
    } else if ((c >= 48 && c <= 57) || c === 95 || c === 45) {
      i += 1;
    } else {
      break;
    }
  }
  let hasArgs = false;
  if (i < len) {
    if (!isSpaceAt(prompt, i)) return undefined;
    let j = i + 1;
    while (j < len && isSpaceAt(prompt, j)) j += 1;
    hasArgs = j < len;
  }
  const raw = prompt.slice(nameStart, i);
  const name = hasUpper ? raw.toLowerCase() : raw;
  const use = ALWAYS.get(name) ?? (!hasArgs ? BARE.get(name) : undefined);
  return use ? { name, use } : undefined;
}

/// Whether `prompt` is one of the agent's own slash commands (`commands`, its
/// `available_commands_update`: built-ins, skills and plugin commands such as `/loop`), for a
/// Claude chat. Claude Code never reads a command into a running turn: it holds the line until the
/// command it is running ends (its `command_lifecycle` stays `queued`), so a `/loop` steered into
/// a busy turn sat under it as an unread steer with Send now until that work was done (Leo,
/// 2026-10-31: "the commands don't work!"). Such a prompt queues instead, and runs as its own turn
/// with its own reply when this one ends. Text that only starts with a slash (a path, a word the
/// agent does not list) is the agent's to read, and steers as before.
export function commandWaitsForTurn(
  prompt: string,
  harness: string | undefined,
  commands: readonly { name: string; source?: string; action?: string }[] | undefined,
): boolean {
  if (!commands?.length || !isClaudeHarness(harness)) return false;
  const len = prompt.length;
  let start = 0;
  while (start < len && isSpaceAt(prompt, start)) start += 1;
  if (start >= len || prompt.charCodeAt(start) !== 47) return false;
  // The composer's text is Markdown with typed characters escaped (`/mcp\_\_github\_\_list`).
  const tokenStart = start + 1;
  let i = tokenStart;
  let hasBackslash = false;
  let hasUpperOrNonAscii = false;
  while (i < len && !isSpaceAt(prompt, i)) {
    const c = prompt.charCodeAt(i);
    if (c === 92) hasBackslash = true;
    else if ((c >= 65 && c <= 90) || c >= 128) hasUpperOrNonAscii = true;
    i += 1;
  }
  if (i === tokenStart) return false;
  let hasArgs = false;
  if (i < len) {
    let j = i + 1;
    while (j < len && isSpaceAt(prompt, j)) j += 1;
    hasArgs = j < len;
  }
  let name = prompt.slice(tokenStart, i);
  if (hasBackslash) name = name.replace(ESCAPED_MD_PUNCT, "$1");
  if (hasUpperOrNonAscii) name = name.toLowerCase();
  // cmux's own commands (cmuxCommands.ts) share the menu's list; their passthrough forms
  // (`/model opus`, `/plan explain`) keep the send they had. `/mcp <args>` is Claude Code's own
  // /mcp, which cmux's bare /mcp took the menu's place of: it still waits for the turn.
  for (let k = 0; k < commands.length; k++) {
    const command = commands[k]!;
    if ((command.source !== "cmux" || (command.action === "mcp" && hasArgs)) && equalsAsciiLower(command.name, name)) {
      return true;
    }
  }
  return false;
}
