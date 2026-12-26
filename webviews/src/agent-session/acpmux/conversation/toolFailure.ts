// Why a tool call failed, in one line (Leo 2026-10-22: "we need to have prettier errors"). A failed
// call's result is the harness's raw text: Claude Code's "Exit code 1" over the shell's output, a
// hook's "PreToolUse:Bash hook error: Blocked: …", its long refusal when the person declined the
// call, a `<tool_use_error>` tag, Codex's `{"status":"declined"}`, or an MCP server's JSON error.
// The row says what happened in a word (blocked, denied, timed out, Exit 1, failed) and one quiet
// line says why, in the tool's own words without the envelope; the raw result stays in the opened
// call. Only a failed call is read: its text is cleaned whole (colour codes, a fence, a host's
// injected context; all linear, once per call), and only its first and last few thousand
// characters are searched for the cause.
import { stripAnsi } from "./toolOutputModel";
import { isFailed } from "./toolGroups";
import { cleanText } from "./mcpCalls";
import type { AcpmuxActivity } from "../model";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

/// What stopped the call: a hook refused it, the person declined it, it ran out of time, its
/// command exited nonzero, or it failed some other way.
export type ToolFailureKind = "hook" | "denied" | "timeout" | "exit" | "error";

export type ToolFailure = {
  kind: ToolFailureKind;
  /// The command's exit code: the call's own (Codex), else Claude Code's "Exit code N" line.
  exitCode?: number;
  /// The hook event that refused the call ("PreToolUse"). Never drawn: the row says "blocked by hook".
  hook?: string;
  /// Why, in one line of the tool's own words; undefined when the word says it all. A hook's cause
  /// is never drawn under its row: its words are the opened call's output.
  cause?: string;
  /// The output without Claude Code's leading "Exit code N" line, which the Shell block says itself;
  /// for a hook's block, the hook's words without the harness's envelope.
  output?: string;
  /// The whole result without colour codes, a fence or injected context, its "Exit code N" line
  /// included: what Copy error copies.
  detail: string;
};

/// The most of a result read from each end: a cause sits in its first or last lines.
const HEAD_CHARS = 4_000;
const TAIL_CHARS = 4_000;
/// A cause longer than this is cut; the row ellipsizes it to one line anyway.
const MAX_CAUSE = 300;
/// A JSON result longer than this is not parsed.
const MAX_JSON = 64_000;

/// Claude Code: `PreToolUse:Bash hook error: <reason>`; also `Hook PreToolUse:Bash denied …: <reason>`.
const HOOK = /^(?:(\w+)(?::[\w.-]+)? hook error|hook (\w+)(?::[\w.-]+)? (?:denied|blocked)[^:\n]*)\s*:\s*/i;
/// The person declined the call: Claude Code's refusal text or its permission denial, which is the
/// whole result of a call that never ran. Anchored, and read only from a result with no exit code,
/// so a command whose output quotes a denial ("Expected: user declined") still reads as its exit.
const DENIED =
  /^(?:the user doesn't want to proceed with this tool use|the tool use was rejected|permission to use \S+ (?:has been|was) denied|(?:the )?user (?:rejected|declined|denied|refused)\b)/i;
/// What the person told the agent when they declined (Claude Code: "… the user said:\n<words>").
const DENIED_SAID = /the user said:\s*([\s\S]+)$/i;

/// A line with words in any script (`\w` is ASCII only: "访问被拒绝" has none).
const WORDS = /[\p{L}\p{N}]/u;
const WS_CHAR_RE = /\s/;

const isRecord = (value: unknown): value is Record<string, unknown> =>
  Boolean(value) && typeof value === "object" && !Array.isArray(value);

function isWsAt(text: string, index: number): boolean {
  const c = text.charCodeAt(index);
  if (c <= 32) return c === 32 || c === 9 || c === 10 || c === 13 || c === 11 || c === 12;
  if (c < 160) return false;
  return WS_CHAR_RE.test(text[index]!);
}

function isWordChar(c: number): boolean {
  return (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57) || c === 95;
}

function matchLowerAt(text: string, pos: number, end: number, word: string): boolean {
  const wlen = word.length;
  if (pos + wlen > end) return false;
  for (let i = 0; i < wlen; i += 1) {
    const c = text.charCodeAt(pos + i);
    const lo = c >= 65 && c <= 90 ? c + 32 : c;
    if (lo !== word.charCodeAt(i)) return false;
  }
  return true;
}

function hasWordInSpan(text: string, start: number, end: number): boolean {
  for (let i = start; i < end; i += 1) {
    const c = text.charCodeAt(i);
    if ((c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57)) return true;
    if (c >= 128) return WORDS.test(text.slice(start, end));
  }
  return false;
}

/** Resolves carriage-return redraws on a single line (no `\n`) as a terminal draws it. */
export function drawnTerminalLine(part: string): string {
  if (!part.includes("\r")) return part.trim();
  let end = part.length;
  while (true) {
    const cr = end > 0 ? part.lastIndexOf("\r", end - 1) : -1;
    const start = cr + 1;
    if (hasWordInSpan(part, start, end)) return part.slice(start, end).trim();
    if (cr < 0) break;
    end = cr;
  }
  return part.trim();
}

function stripErrorLead(line: string): string {
  const len = line.length;
  if (len < 4) return line;
  const c0 = line.charCodeAt(0);
  const lo = c0 >= 65 && c0 <= 90 ? c0 + 32 : c0;
  let after = -1;
  if (lo === 101) {
    if (matchLowerAt(line, 0, len, "error")) after = 5;
    else if (matchLowerAt(line, 0, len, "err")) after = 3;
  } else if (lo === 102) {
    if (matchLowerAt(line, 0, len, "fatal")) after = 5;
  }
  if (after < 0) return line;
  let i = after;
  while (i < len && isWsAt(line, i)) i += 1;
  if (i >= len || line.charCodeAt(i) !== 58) return line;
  i += 1;
  while (i < len && isWsAt(line, i)) i += 1;
  return line.slice(i);
}

/// One line: the first line of `text` that has words, as a terminal draws it, trimmed, without an
/// "Error:" lead, cut to MAX_CAUSE.
function oneLine(text: string | undefined): string | undefined {
  if (!text) return undefined;
  let line: string | undefined;
  const len = text.length;
  let start = 0;
  while (true) {
    const nl = text.indexOf("\n", start);
    const end = nl < 0 ? len : nl;
    if (hasWordInSpan(text, start, end)) {
      const candidate = drawnTerminalLine(text.slice(start, end));
      if (hasWordInSpan(candidate, 0, candidate.length)) {
        line = candidate;
        break;
      }
    }
    if (nl < 0) break;
    start = nl + 1;
  }
  if (!line) return undefined;
  const bare = stripErrorLead(line).trim() || line;
  if (bare.length <= MAX_CAUSE) return bare;
  // A cut never splits a surrogate pair (an emoji).
  let end = MAX_CAUSE - 1;
  const code = bare.charCodeAt(end);
  if (code >= 0xdc00 && code <= 0xdfff) end--;
  return `${bare.slice(0, end)}…`;
}

function firstWordLine(text: string): string | undefined {
  const len = text.length;
  let start = 0;
  while (true) {
    const nl = text.indexOf("\n", start);
    const end = nl < 0 ? len : nl;
    if (hasWordInSpan(text, start, end)) return text.slice(start, end);
    if (nl < 0) break;
    start = nl + 1;
  }
  return undefined;
}

function lastWordLine(text: string): string | undefined {
  let end = text.length;
  while (true) {
    const nl = end > 0 ? text.lastIndexOf("\n", end - 1) : -1;
    const start = nl + 1;
    if (hasWordInSpan(text, start, end)) return text.slice(start, end);
    if (nl < 0) break;
    end = nl;
  }
  return undefined;
}

/// A line that names the failure, in a shell's output: the last one is the cause.
const ERROR_LINE =
  /\b(?:error|errors|fatal|failed|failure|exception|panic(?:ked)?|denied|not found|no such|cannot|can't|couldn't|could not|unable|refused|invalid|missing|timed out)\b/i;
/// An errno code that starts a line (`ENOENT: …`), in capitals only: "Expected: 3" is not one.
const ERRNO_LINE = /^E[A-Z]{3,}\b/;
/// A summary that reports none ("Found 0 errors", "0 failed") names no failure.
const NONE_LINE = /\b(?:0|no) (?:errors?|failed|failures?|warnings?)\b/i;
const namesError = (line: string) => (ERROR_LINE.test(line) || ERRNO_LINE.test(line.trim())) && !NONE_LINE.test(line);

/// A shell's cause: its last line that names an error, else (`fallback`) its last line with words.
function shellCauseFromText(text: string, lastLine: string | undefined, fallback: boolean): string | undefined {
  let end = text.length;
  while (true) {
    const nl = end > 0 ? text.lastIndexOf("\n", end - 1) : -1;
    const start = nl + 1;
    if (hasWordInSpan(text, start, end)) {
      const line = text.slice(start, end);
      if (namesError(line)) return oneLine(line);
    }
    if (nl < 0) break;
    end = nl;
  }
  return fallback ? oneLine(lastLine) : undefined;
}

/// An error a JSON result names: `{"error":"…"}`, `{"error":{"message":"…","code":"…"}}`, an MCP
/// result with `isError` and a text block, or `{"message":"…"}`.
function jsonCause(value: unknown, depth = 0): string | undefined {
  if (!isRecord(value) || depth > 3) return undefined;
  const { error, message, content } = value;
  if (typeof error === "string" && error.trim()) return error;
  if (isRecord(error)) return jsonCause(error, depth + 1);
  if (typeof message === "string" && message.trim()) {
    const code = typeof value.code === "string" && !message.includes(value.code) ? value.code : undefined;
    return code ? `${message} (${code})` : message;
  }
  if (Array.isArray(content))
    for (const block of content) if (isRecord(block) && typeof block.text === "string") return block.text;
  return undefined;
}

/// An error a JSON result names, through JSON inside its text (an MCP text block that is itself a
/// JSON error), without the context a host injects into it, as the opened call's response reads.
function nestedCause(value: unknown): string | undefined {
  let said = jsonCause(value);
  for (let depth = 0; depth < 3 && said !== undefined; depth++) {
    const inner = jsonCause(parseJson(cleanText(said).trim()));
    if (inner === undefined) break;
    said = inner;
  }
  return said === undefined ? undefined : cleanText(said);
}

function parseJson(text: string): unknown {
  if (text.length > MAX_JSON) return undefined;
  let i = 0;
  const len = text.length;
  while (i < len && isWsAt(text, i)) i += 1;
  if (i >= len || text.charCodeAt(i) !== 123) return undefined;
  try {
    return JSON.parse(text);
  } catch {
    return undefined;
  }
}

/// Matches /^\s*```[\w-]*\n([\s\S]*?)\n```\s*$/ without full-string regex backtracking.
function unwrapOuterFence(text: string): string {
  const len = text.length;
  let start = 0;
  while (start < len && isWsAt(text, start)) start += 1;
  if (start + 7 > len || !text.startsWith("```", start)) return text;
  let i = start + 3;
  while (i < len) {
    const c = text.charCodeAt(i);
    if (c === 10) break;
    if (!isWordChar(c) && c !== 45) return text;
    i += 1;
  }
  if (i >= len || text.charCodeAt(i) !== 10) return text;
  const bodyStart = i + 1;
  let end = len;
  while (end > bodyStart && isWsAt(text, end - 1)) end -= 1;
  if (end - 4 < bodyStart) return text;
  if (
    text.charCodeAt(end - 4) !== 10 ||
    text.charCodeAt(end - 3) !== 96 ||
    text.charCodeAt(end - 2) !== 96 ||
    text.charCodeAt(end - 1) !== 96
  ) {
    return text;
  }
  return text.slice(bodyStart, end - 4);
}

/// Strips leading blank lines matching /^(?:[ \t]*\n)+/.
function stripLeadingBlankLines(text: string): string {
  const len = text.length;
  let pos = 0;
  while (pos < len) {
    let i = pos;
    while (i < len) {
      const c = text.charCodeAt(i);
      if (c !== 32 && c !== 9) break;
      i += 1;
    }
    if (i < len && text.charCodeAt(i) === 10) {
      pos = i + 1;
    } else {
      break;
    }
  }
  return pos === 0 ? text : text.slice(pos);
}

/// A result's text as its opened call draws it: no fence around it and no colour codes. A call
/// that is not a shell also loses the context a host injects into it (`<system-reminder>`), as
/// ToolRow.tsx's output does.
function drawn(raw: string, shell: boolean): string {
  // A lone carriage return (a progress bar's redraw) stays, as in the Shell block of a call that worked.
  let text = stripAnsi(raw);
  if (text.includes("\r\n")) text = text.replace(/\r\n/g, "\n");
  // Claude Code's ACP results may put a tool's text in a fence.
  text = unwrapOuterFence(text);
  const cleaned = shell ? text : cleanText(text);
  return stripLeadingBlankLines(cleaned);
}

/// Matches /^Exit code (-?\d+)[ \t]*(?:\r?\n|$)/ without regex.
function matchExitLine(full: string): { code: number; end: number } | undefined {
  if (!full.startsWith("Exit code ")) return undefined;
  const len = full.length;
  let i = 10;
  if (i < len && full.charCodeAt(i) === 45) i += 1;
  const digitStart = i;
  while (i < len) {
    const c = full.charCodeAt(i);
    if (c < 48 || c > 57) break;
    i += 1;
  }
  if (i === digitStart) return undefined;
  const code = Number(full.slice(10, i));
  while (i < len) {
    const c = full.charCodeAt(i);
    if (c !== 32 && c !== 9) break;
    i += 1;
  }
  if (i === len) return { code, end: i };
  if (full.charCodeAt(i) === 10) return { code, end: i + 1 };
  if (full.charCodeAt(i) === 13 && i + 1 < len && full.charCodeAt(i + 1) === 10) return { code, end: i + 2 };
  return undefined;
}

/// Matches /^(?:command )?timed out after \S/i on a trimmed line.
function isTimedOutLine(line: string): boolean {
  const len = line.length;
  let i = 0;
  while (i < len && isWsAt(line, i)) i += 1;
  if (i >= len) return false;
  const c0 = line.charCodeAt(i);
  if (c0 === 99 || c0 === 67) {
    if (!matchLowerAt(line, i, len, "command ")) return false;
    i += 8;
  }
  if (!matchLowerAt(line, i, len, "timed out after ")) return false;
  i += 16;
  return i < len && !isWsAt(line, i);
}

function stripHookPrefix(text: string): string {
  let out = text;
  if (out.charCodeAt(0) === 91) {
    const rb = out.indexOf("]");
    if (rb > 0) {
      const nl = out.indexOf("\n");
      if (nl < 0 || rb < nl) {
        let j = rb + 1;
        while (j < out.length && isWsAt(out, j)) j += 1;
        if (j < out.length && out.charCodeAt(j) === 58) {
          j += 1;
          while (j < out.length && isWsAt(out, j)) j += 1;
          out = out.slice(j);
        }
      }
    }
  }
  if (matchLowerAt(out, 0, out.length, "blocked")) {
    let j = 7;
    while (j < out.length && isWsAt(out, j)) j += 1;
    if (j < out.length && out.charCodeAt(j) === 58) {
      j += 1;
      while (j < out.length && isWsAt(out, j)) j += 1;
      out = out.slice(j);
    }
  }
  return out;
}

function extractToolUseError(text: string): string | undefined {
  const open = text.indexOf("<tool_use_error>");
  if (open < 0) return undefined;
  const contentStart = open + 16;
  const close = text.indexOf("</tool_use_error>", contentStart);
  if (close < 0) return undefined;
  return text.slice(contentStart, close);
}

/// Whether a row draws `tool` as failed: by its status or a nonzero exit (toolGroups.ts isFailed),
/// as a command row reads it. A shell that went on in the background fails only by its status: its
/// exit code is how it ended there, which its background mark says.
export const rowFailed = (tool: Tool) => (tool.background ? tool.status === "failed" : isFailed(tool));

type KeptFailure = Pick<Tool, "background" | "status" | "exitCode" | "kind" | "command" | "output"> & {
  failure: ToolFailure | undefined;
};
const failureCache = new WeakMap<Tool, KeptFailure>();

/// Why `tool` failed, or undefined when it did not.
export function toolFailure(tool: Tool): ToolFailure | undefined {
  const kept = failureCache.get(tool);
  if (
    kept &&
    kept.background === tool.background &&
    kept.status === tool.status &&
    kept.exitCode === tool.exitCode &&
    kept.kind === tool.kind &&
    kept.command === tool.command &&
    kept.output === tool.output
  ) {
    return kept.failure;
  }
  const failure = computeToolFailure(tool);
  failureCache.set(tool, {
    background: tool.background,
    status: tool.status,
    exitCode: tool.exitCode,
    kind: tool.kind,
    command: tool.command,
    output: tool.output,
    failure,
  });
  return failure;
}

function computeToolFailure(tool: Tool): ToolFailure | undefined {
  if (!rowFailed(tool)) return undefined;
  const shell = tool.kind === "execute" && Boolean(tool.command);
  const full = drawn(tool.output ?? "", shell);
  let exitCode = tool.exitCode;
  // Claude Code's first line: the Shell block says the exit code itself, so it draws the output
  // without that line. A call with its own exit code (Codex) keeps a first line that differs.
  const header = matchExitLine(full);
  const exit = header && (exitCode === undefined || exitCode === header.code) ? header : undefined;
  if (exit) exitCode ??= exit.code;
  const body = exit ? full.slice(exit.end) : full;
  const output = exit ? body : undefined;
  // A JSON result is read whole while small; a long result is read at its ends only, where its
  // cause is.
  const json = body.length <= MAX_JSON ? parseJson(body) : undefined;
  // The tail starts on a whole line, never half a line (or half a character).
  let text: string;
  if (body.length > HEAD_CHARS + TAIL_CHARS) {
    const tailStart = body.length - TAIL_CHARS;
    const nl = body.indexOf("\n", tailStart);
    const tailStr = nl >= 0 ? body.slice(nl + 1) : body.slice(tailStart);
    text = `${body.slice(0, HEAD_CHARS)}\n${tailStr}`.trim();
  } else {
    text = body.trim();
  }

  // A refusal or a hook's block is the whole result of a call that never ran, so it carries no exit
  // code; a command that ran and printed the same words ("payment declined") is read as its exit.
  const ran = exitCode !== undefined;
  if (!ran && isRecord(json) && json.status === "declined") return { kind: "denied", exitCode, output, detail: full };
  const hook = !ran && text.length >= 10 && text.includes(":") ? HOOK.exec(text) : null;
  if (hook) {
    // Claude Code names the hook's command in brackets before its words: `[~/hooks/guard.sh]: Blocked: …`.
    const reason = stripHookPrefix(text.slice(hook[0].length));
    // The row says "blocked by hook" and nothing under it; opened, the call shows the hook's words
    // as its output, without the harness's "PreToolUse:Bash hook error:" envelope (Leo,
    // 2026-10-31: "WHY IS THERE PRETOOLUSE").
    // `text` starts as the trimmed body does, so the match's length cuts the whole body too.
    const said = stripHookPrefix(body.trimStart().slice(hook[0].length)).trim();
    return {
      kind: "hook",
      hook: hook[1] ?? hook[2],
      cause: oneLine(reason),
      exitCode,
      output: said || output,
      detail: full,
    };
  }
  if (!ran && text.length >= 10) {
    const c0 = text.charCodeAt(0);
    const lo = c0 >= 65 && c0 <= 90 ? c0 + 32 : c0;
    if ((lo === 116 || lo === 112 || lo === 117) && DENIED.test(text)) {
      return { kind: "denied", cause: oneLine(DENIED_SAID.exec(text)?.[1]), exitCode, output, detail: full };
    }
  }

  const firstLine = firstWordLine(text);
  const lastLine = firstLine === undefined ? undefined : lastWordLine(text);
  // "timed out" says it all; the row's time (on hover) says how long it ran.
  const timedOut =
    (firstLine !== undefined && isTimedOutLine(firstLine)) ||
    (lastLine !== undefined && lastLine !== firstLine && isTimedOutLine(lastLine));
  if (timedOut || exitCode === 124) return { kind: "timeout", exitCode, output, detail: full };

  const tagged = extractToolUseError(text);
  const said = json === undefined ? undefined : nestedCause(json);
  const cause = tagged
    ? oneLine(tagged)
    : json !== undefined
      ? oneLine(said)
      : exitCode !== undefined
        ? // A call that exited 0 yet failed has no last line to blame: only a line that names an error.
          shellCauseFromText(text, lastLine, exitCode !== 0)
        : oneLine(text);
  if (exitCode !== undefined && exitCode !== 0) return { kind: "exit", exitCode, cause, output, detail: full };
  return { kind: "error", cause, exitCode, output, detail: full };
}

/// A shell call's output as its Shell block draws it: without colour codes (toolOutput.tsx
/// useOutput), and without Claude Code's leading "Exit code N" line, which the block says once at
/// its end. Find in Chat counts this text (chatFind.ts).
export function shellOutput(tool: Tool): string | undefined {
  const output = toolFailure(tool)?.output ?? tool.output;
  return output === undefined ? undefined : stripAnsi(output);
}

/// A call's result as its opened row draws it: a hook's block without the harness's
/// "PreToolUse:… hook error:" envelope (Find in Chat counts the same text, chatFind.ts), any other
/// call's result as it came.
/// Only a failed call that never ran (no exit code) can be a hook's block, so no other call is read.
export function callOutput(tool: Tool, failure?: ToolFailure): string | undefined {
  if (tool.status !== "failed" || tool.exitCode !== undefined) return tool.output;
  const read = failure ?? toolFailure(tool);
  return read?.kind === "hook" ? (read.output ?? tool.output) : tool.output;
}
