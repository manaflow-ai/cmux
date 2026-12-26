// A shell call to the agent forum's CLI (`agent-forum search|show|list|ask|post|reply|topic|close`),
// read into the same ForumCall the cmux-forum MCP server's calls give (forumCalls.ts), so ForumCallCard
// draws it in place of the raw shell row. Leo, 2026-11-22 07:44Z: "you guys are also using the
// forum? or not as much? i wonder if that's also grounds for a new type of tool call appearance in
// the gui".
//
// Agents mostly reach the forum through the CLI (leo-workspace tools/agent_forum.py, on PATH as
// `agent-forum`), so those calls arrive as shell commands and their text answer is stdout:
//   search: `#N [kind, state] title  (YYYY-MM-DD)` per hit, each followed by `    snippet`
//   list:   the same lines without snippets
//   show:   that line, `  URL  by USER, labels ...`, a blank line, the body, `--- user date` per comment
//   ask, post, topic: `posted #N: TITLE` then `  URL`; reply: `replied on #N: URL`
//   close:  `answered and closed #N`, or `answered #N; not closed: why`
// A `hosted` or `hq` mark may lead `#N`. `--json` prints the same as JSON, read the same way.
//
// Only a call that is one forum command claims a card: `cd DIR &&` before it and output filters
// after it (`| head`, `| tail`, `| cut`, `| sed -n`, `| grep`) are fine, since what the call printed
// is still the forum's answer. A forum command chained with others (`a; agent-forum show 1; b`)
// printed more than the forum's answer and keeps its shell row. Off by default: the
// `forum-call-card` experiment (forumCall.experiment.ts), Settings > Customize "Forum Commands as
// Cards". The MCP server's calls draw their card either way.
import type { AcpmuxActivity } from "../model";
import { safeHref } from "../replyHref";
import { experimentArm } from "../../../experiments/experiment";
import { forumCallLook, type ForumCallLook } from "./forumCall.experiment";
import type { ForumCall, ForumThreadRef, ForumTool } from "./forumCalls";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

const ACTIONS = new Set<ForumTool>(["search", "show", "list", "ask", "post", "reply", "close"]);
const VALUE_FLAGS = new Set(["body", "kind", "limit"]);
const BOOL_FLAGS = new Set(["open", "anyway", "no-memory"]);
const FILTERS = /^(?:head|tail|cut|grep|rg|sed|cat)$/;
const LINE = /^(hosted|hq)?#(\d+) \[([^,\]]+), ([^\]]+)\] (.*?) {2}\((\d{4}-\d{2}-\d{2})\)\s*$/;
const POSTED = /^posted (hosted|hq)?#(\d+)(?: \(topic [^)]*\))?: (.+)$/;
const REPLIED = /^replied on (hosted|hq)?#(\d+)(?: \(topic [^)]*\))?: ?(\S*)/;
const CLOSED = /^answered and closed (hosted|hq)?#(\d+)/;
const ANSWERED = /^answered (hosted|hq)?#(\d+); not closed: (.*)$/;
const REFUSED =
  /^agent-forum: nothing filed, open thread (hosted|hq)?#(\d+) asks this already: (.*?)(?: \((https:\/\/\S+)\))?$/;
const HEREDOC_RE = /<<-?\s*(['"]?)([A-Za-z_]\w*)\1[ \t]*\n/;
const ENV_ASSIGN_RE = /^[A-Za-z_]\w*=/;
const TIMEOUT_VAL_RE = /^\d+(?:\.\d+)?[smh]?$/;
const PROGRAM_PYTHON_RE = /^(?:\S*\/)?python3?$/;
const REDIRECT_WORD_RE = /^\d*>/;
const HEAD_TAIL_FLAG_RE = /^-(?:n)?\d+$|^-n$|^--lines(?:=\d+)?$/;
const DIGITS_END_RE = /(\d+)$/;
const THREAD_REF_RE = /^(hosted|hq)?#?(\d+)$/;
const AGENT_MEM_RE = /^(?:agent-memory \(|also: agent-memory)/;
const INDENT4_RE = /^ {4}\S/;
const SHOW_BY_RE = /^ {2}(\S+) {2}by /;
const COMMENT_SEP_RE = /^--- \S+ \S+/;
const INDENT2_HTTPS_RE = /^ {2}https:\/\//;
const WS_RE = /\s/;
const MAX_HITS = 20;
const BODY_LINES = 3;

type KeptForumShell = Pick<Tool, "command" | "status" | "exitCode" | "output"> & {
  call: ForumCall | undefined;
};
const forumShellCache = new WeakMap<Tool, KeptForumShell>();

/// The forum call a tool call makes, when the `forum-call-card` experiment draws one (its arm is
/// not `off`), else undefined: the call keeps its shell row.
export function forumShellCallShown(item: AcpmuxActivity, look: ForumCallLook = experimentArm(forumCallLook)) {
  if (look === "off") return undefined;
  return item.tool ? forumShellCall(item.tool) : undefined;
}

/// The forum call shell call `tool` makes, or undefined for any other call.
export function forumShellCall(tool: Tool): ForumCall | undefined {
  if (!tool.command) return undefined;
  const kept = forumShellCache.get(tool);
  if (
    kept &&
    kept.command === tool.command &&
    kept.status === tool.status &&
    kept.exitCode === tool.exitCode &&
    kept.output === tool.output
  ) {
    return kept.call;
  }
  const call = readForumShellCall(tool);
  forumShellCache.set(tool, {
    command: tool.command,
    status: tool.status,
    exitCode: tool.exitCode,
    output: tool.output,
    call,
  });
  return call;
}

function readForumShellCall(tool: Tool): ForumCall | undefined {
  const parsed = tool.command ? forumCommand(tool.command) : undefined;
  if (!parsed) return undefined;
  const running = tool.status === "pending" || tool.status === "in_progress";
  const output = running ? "" : (tool.output ?? "");
  const exitFailed = tool.status === "failed" || (typeof tool.exitCode === "number" && tool.exitCode !== 0);
  const call: ForumCall = {
    tool: parsed.action,
    status: running ? "running" : exitFailed ? "failed" : "done",
    query: parsed.query,
    body: parsed.body,
    hits: [],
    thread: parsed.thread,
  };
  if (running) return call;
  // Output that filled what a `head`/`tail` keeps, or went through any other filter, may be cut.
  if (parsed.keeps !== undefined) {
    if (parsed.keeps === Infinity || countOutputLines(output) >= parsed.keeps) call.partial = true;
  }
  const json = parsed.json ? parseJSON(output) : undefined;
  if (isRecord(json)) readJSON(call, json);
  else readText(call, output);
  // A finished call that printed nothing the card can read (a filter cut it all, or a thread that is not
  // there) still names what it did; a failed one says why in the CLI's own words.
  if (call.status === "failed" && !call.error) call.error = errorLine(output);
  // A cut answer's count is what the filter kept: the card names none.
  if (call.partial && call.thread) call.thread.comments = undefined;
  return call;
}

/// Exact line count matching `output.replace(/\n$/, "").split("\n").length` without allocations.
function countOutputLines(output: string): number {
  const limit = output.length > 0 && output.charCodeAt(output.length - 1) === 10 ? output.length - 1 : output.length;
  let count = 1;
  for (let p = output.indexOf("\n"); p >= 0 && p < limit; p = output.indexOf("\n", p + 1)) count += 1;
  return count;
}

type ParsedCommand = {
  action: ForumTool;
  json: boolean;
  /// The most lines the output filters after the command keep (`| head -5`: 5), or Infinity for
  /// a filter that may drop any line (`| grep x`); undefined when none.
  keeps?: number;
  query?: string;
  body?: string;
  thread?: ForumThreadRef;
};

function isForumExecutable(word: string): boolean {
  return (
    word === "agent-forum" ||
    word === "agent_forum.py" ||
    word.endsWith("/agent-forum") ||
    word.endsWith("/agent_forum.py")
  );
}

function isForumPyScript(word: string): boolean {
  return word === "agent_forum.py" || word.endsWith("/agent_forum.py");
}

function isPythonExecutable(word: string): boolean {
  if (word === "python" || word === "python3") return true;
  return word.includes("python") && PROGRAM_PYTHON_RE.test(word);
}

function isAsciiWs(c: number): boolean {
  return c === 32 || c === 9 || c === 10 || c === 13 || c === 11 || c === 12;
}

// Zero-alloc head token scanner cursor (reused synchronously only inside `firstCommandMayBeForum`).
let tokStart = 0;
let tokEnd = 0;
let tokWord: string | undefined;
let tokNext = 0;

/// Returns token kind: -1=syntax error, 0=eof, 1=word, 2=&& or ;, 3=other op.
function readHeadToken(src: string, start: number, end: number): number {
  let i = start;
  while (i < end) {
    const c = src.charCodeAt(i);
    if (c === 32 || c === 9) i += 1;
    else break;
  }
  if (i >= end) {
    tokNext = end;
    return 0;
  }
  const c0 = src.charCodeAt(i);
  if (c0 === 124 /* | */ || c0 === 59 /* ; */ || c0 === 38 /* & */) {
    const c1 = i + 1 < end ? src.charCodeAt(i + 1) : -1;
    if (c0 === 124 && c1 === 124) {
      tokNext = i + 2;
      return 3;
    }
    if (c0 === 38 && c1 === 38) {
      tokNext = i + 2;
      return 2;
    }
    if (c0 === 38) return -1;
    tokNext = i + 1;
    return c0 === 59 ? 2 : 3;
  }
  if (c0 === 96 || c0 === 40 || c0 === 41 || (c0 === 36 && i + 1 < end && src.charCodeAt(i + 1) === 40)) {
    return -1;
  }
  const wordStart = i;
  let built: string | undefined;
  let segStart = i;
  while (i < end) {
    const c = src.charCodeAt(i);
    if (c === 32 || c === 9) break;
    if (c === 10 || c === 96 || c === 40 || c === 41 || (c === 36 && i + 1 < end && src.charCodeAt(i + 1) === 40)) {
      return -1;
    }
    if (c === 124 || c === 59 || c === 38) {
      if (c === 38 && i > wordStart && src.charCodeAt(i - 1) === 62 /* > */) {
        i += 1;
        continue;
      }
      break;
    }
    if (c === 60 && i + 1 < end && src.charCodeAt(i + 1) === 60) break;
    if (c === 39 /* ' */) {
      built = built === undefined ? src.slice(segStart, i) : i > segStart ? built + src.slice(segStart, i) : built;
      const close = src.indexOf("'", i + 1);
      if (close < 0 || close >= end) return -1;
      if (close > i + 1) built += src.slice(i + 1, close);
      i = close + 1;
      segStart = i;
    } else if (c === 34 /* " */) {
      built = built === undefined ? src.slice(segStart, i) : i > segStart ? built + src.slice(segStart, i) : built;
      let j = i + 1;
      let dqSeg = j;
      for (; j < end && src.charCodeAt(j) !== 34; j += 1) {
        const dc = src.charCodeAt(j);
        if (dc === 92 /* \ */ && j + 1 < end) {
          if (j > dqSeg) built += src.slice(dqSeg, j);
          j += 1;
          built += src[j]!;
          dqSeg = j + 1;
        } else if (dc === 96 || (dc === 36 && j + 1 < end && src.charCodeAt(j + 1) === 40)) {
          return -1;
        }
      }
      if (j >= end) return -1;
      if (j > dqSeg) built += src.slice(dqSeg, j);
      i = j + 1;
      segStart = i;
    } else if (c === 92 /* \ */ && i + 1 < end) {
      built = built === undefined ? src.slice(segStart, i) : i > segStart ? built + src.slice(segStart, i) : built;
      i += 1;
      built += src[i]!;
      i += 1;
      segStart = i;
    } else {
      i += 1;
    }
  }
  tokNext = i;
  if (built !== undefined) {
    tokWord = i > segStart ? built + src.slice(segStart, i) : built;
  } else {
    tokWord = undefined;
    tokStart = wordStart;
    tokEnd = i;
  }
  return 1;
}

function tokEquals(src: string, literal: string): boolean {
  if (tokWord !== undefined) return tokWord === literal;
  if (tokEnd - tokStart !== literal.length) return false;
  return src.startsWith(literal, tokStart);
}

function tokIsEnvAssign(src: string): boolean {
  const s = tokWord !== undefined ? tokWord : src;
  const a = tokWord !== undefined ? 0 : tokStart;
  const b = tokWord !== undefined ? tokWord.length : tokEnd;
  if (a >= b) return false;
  const c0 = s.charCodeAt(a);
  if (!((c0 >= 65 && c0 <= 90) || (c0 >= 97 && c0 <= 122) || c0 === 95)) return false;
  for (let i = a + 1; i < b; i += 1) {
    const c = s.charCodeAt(i);
    if (c === 61 /* = */) return true;
    if (!((c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c === 95)) return false;
  }
  return false;
}

function tokIsTimeoutVal(src: string): boolean {
  const s = tokWord !== undefined ? tokWord : src;
  const a = tokWord !== undefined ? 0 : tokStart;
  const b = tokWord !== undefined ? tokWord.length : tokEnd;
  if (a >= b) return false;
  let i = a;
  let digits = 0;
  while (i < b && s.charCodeAt(i) >= 48 && s.charCodeAt(i) <= 57) {
    i += 1;
    digits += 1;
  }
  if (digits === 0) return false;
  if (i < b && s.charCodeAt(i) === 46 /* . */) {
    i += 1;
    let frac = 0;
    while (i < b && s.charCodeAt(i) >= 48 && s.charCodeAt(i) <= 57) {
      i += 1;
      frac += 1;
    }
    if (frac === 0) return false;
  }
  if (i === b) return true;
  if (i + 1 === b) {
    const unit = s.charCodeAt(i);
    return unit === 115 /* s */ || unit === 109 /* m */ || unit === 104; /* h */
  }
  return false;
}

function tokEndsWithPathSegment(src: string, suffix: string): boolean {
  const s = tokWord !== undefined ? tokWord : src;
  const a = tokWord !== undefined ? 0 : tokStart;
  const b = tokWord !== undefined ? tokWord.length : tokEnd;
  const len = b - a;
  const slen = suffix.length;
  if (len < slen) return false;
  const offset = b - slen;
  if (offset > a && s.charCodeAt(offset - 1) !== 47 /* / */) return false;
  return s.startsWith(suffix, offset);
}

function tokIsForumExecutable(src: string): boolean {
  return tokEndsWithPathSegment(src, "agent-forum") || tokEndsWithPathSegment(src, "agent_forum.py");
}

function tokIsPythonExecutable(src: string): boolean {
  const s = tokWord !== undefined ? tokWord : src;
  const a = tokWord !== undefined ? 0 : tokStart;
  const b = tokWord !== undefined ? tokWord.length : tokEnd;
  const len = b - a;
  if (len < 6) return false;
  let end = b;
  if (s.charCodeAt(end - 1) === 51 /* 3 */) end -= 1;
  const pStart = end - 6;
  if (pStart < a) return false;
  if (pStart > a && s.charCodeAt(pStart - 1) !== 47 /* / */) return false;
  if (!s.startsWith("python", pStart)) return false;
  for (let i = a; i < pStart; i += 1) {
    const c = s.charCodeAt(i);
    if (isAsciiWs(c) || (c >= 160 && WS_RE.test(s[i]!))) return false;
  }
  return true;
}

/// Sound O(1)-prefix check: inspects only the leading `cd ... &&` chain and first non-`cd`
/// executable token on the first command line, allocating zero strings or objects on rejection
/// so non-forum commands (including 16 KB heredocs and quoted scripts) reject immediately.
function firstCommandMayBeForum(command: string): boolean {
  const len = command.length;
  let start = 0;
  while (start < len) {
    const c = command.charCodeAt(start);
    if (isAsciiWs(c)) start += 1;
    else if (c >= 160 && WS_RE.test(command[start]!)) start += 1;
    else break;
  }
  if (start >= len) return false;
  const nl = command.indexOf("\n", start);
  let end = nl < 0 ? len : nl;
  while (end > start) {
    const c = command.charCodeAt(end - 1);
    if (c === 32 || c === 9 || c === 13) end -= 1;
    else break;
  }
  let pos = start;
  while (pos < end) {
    if (readHeadToken(command, pos, end) !== 1) return false;
    pos = tokNext;
    // Skip `cd ... &&` / `cd ... ;` prefix segments.
    if (tokEquals(command, "cd")) {
      let sepKind = 0;
      while (pos < end) {
        const k = readHeadToken(command, pos, end);
        if (k < 0) return false;
        pos = tokNext;
        if (k === 2 || k === 3) {
          sepKind = k;
          break;
        }
        if (k === 0) break;
      }
      if (sepKind !== 2) return false;
      continue;
    }
    // First non-`cd` segment: skip leading `VAR=VAL` env assignments and optional `timeout N`.
    while (tokIsEnvAssign(command)) {
      if (readHeadToken(command, pos, end) !== 1) return false;
      pos = tokNext;
    }
    if (tokEquals(command, "timeout")) {
      if (readHeadToken(command, pos, end) !== 1) return false;
      if (tokIsTimeoutVal(command)) {
        pos = tokNext;
        if (readHeadToken(command, pos, end) !== 1) return false;
        pos = tokNext;
      } else {
        // Not a valid `timeout N`: `timeout` itself is the executable, which is not agent-forum.
        return false;
      }
    }
    if (tokIsForumExecutable(command)) return true;
    if (tokIsPythonExecutable(command)) {
      if (readHeadToken(command, pos, end) !== 1) return false;
      return tokEndsWithPathSegment(command, "agent_forum.py");
    }
    return false;
  }
  return false;
}

/// The forum command a shell command line is, or undefined when it is anything else (or more).
export function forumCommand(command: string): ParsedCommand | undefined {
  if (!command || !firstCommandMayBeForum(command)) return undefined;
  // A heredoc gives the words posted on stdin (`--body - <<'EOF'`): its text is the body.
  let line = command.trim();
  let stdin: string | undefined;
  if (line.includes("<<")) {
    const heredoc = HEREDOC_RE.exec(line);
    if (heredoc) {
      if (heredoc.index > 0 && line.lastIndexOf("\n", heredoc.index - 1) >= 0) return undefined;
      const delim = heredoc[2]!;
      const bodyStart = heredoc.index + heredoc[0].length;
      const len = line.length;
      let pos = bodyStart;
      let delimStart = -1;
      let afterDelim = len;
      while (pos <= len) {
        const nl = line.indexOf("\n", pos);
        const lineEnd = nl < 0 ? len : nl;
        if (line.slice(pos, lineEnd).trim() === delim) {
          delimStart = pos;
          afterDelim = nl < 0 ? len : nl + 1;
          break;
        }
        if (nl < 0) break;
        pos = nl + 1;
      }
      if (delimStart < 0) return undefined;
      for (let tail = afterDelim; tail < len; tail += 1) {
        const c = line.charCodeAt(tail);
        if (!isAsciiWs(c) && (c < 160 || !WS_RE.test(line[tail]!))) return undefined;
      }
      stdin = delimStart > bodyStart ? line.slice(bodyStart, delimStart - 1) : "";
      line = line.slice(0, heredoc.index);
    }
  }
  const segments = shellSegments(line);
  if (!segments) return undefined;
  // `cd DIR &&` (or `cd DIR;`) before the call changes nothing it prints.
  let at = 0;
  while (
    at < segments.length - 1 &&
    segments[at]!.words[0] === "cd" &&
    (segments[at]!.op === "&&" || segments[at]!.op === ";")
  )
    at++;
  const chainLen = segments.length - at;
  if (chainLen <= 0 || segments[segments.length - 1]!.op) return undefined;
  // One forum command, then only output filters, each piped.
  for (let i = at; i < segments.length - 1; i += 1) {
    if (segments[i]!.op !== "|") return undefined;
  }
  for (let i = at + 1; i < segments.length; i += 1) {
    if (!FILTERS.test(segments[i]!.words[0] ?? "")) return undefined;
  }
  const parsed = forumArgs(segments[at]!.words, stdin);
  if (parsed && chainLen > 1) {
    let minKeeps = Infinity;
    for (let i = at + 1; i < segments.length; i += 1) {
      const kept = linesKept(segments[i]!.words);
      if (kept < minKeeps) minKeeps = kept;
    }
    parsed.keeps = minKeeps;
  }
  return parsed;
}

function forumArgs(words: string[], stdin: string | undefined): ParsedCommand | undefined {
  let at = 0;
  while (at < words.length && ENV_ASSIGN_RE.test(words[at]!)) at++;
  // `timeout 60 agent-forum ...`: a deadline on the call, as agents give one.
  if (words[at] === "timeout" && TIMEOUT_VAL_RE.test(words[at + 1] ?? "")) at += 2;
  const program = words[at] ?? "";
  if (isForumExecutable(program)) at += 1;
  else if (isPythonExecutable(program) && isForumPyScript(words[at + 1] ?? "")) at += 2;
  else return undefined;
  let json = false;
  const positional: string[] = [];
  const flags: Record<string, string> = {};
  let action: ForumTool | undefined;
  for (let i = at; i < words.length; i++) {
    const word = words[i]!;
    if (word === "--json") json = true;
    else if (word.startsWith("--")) {
      const eq = word.indexOf("=");
      const name = eq > 0 ? word.slice(2, eq) : word.slice(2);
      if (VALUE_FLAGS.has(name)) flags[name] = eq > 0 ? word.slice(eq + 1) : (words[++i] ?? "");
      else if (!BOOL_FLAGS.has(name)) return undefined;
    } else if (word.includes(">") && REDIRECT_WORD_RE.test(word)) continue;
    else if (!action) {
      if (!ACTIONS.has(word as ForumTool) && word !== "topic") return undefined;
      action = word === "topic" ? "post" : (word as ForumTool);
      if (word === "topic") flags.topic = "1";
    } else positional.push(word);
  }
  if (!action) return undefined;
  const text = (value: string | undefined) => (value === "-" ? stdin : value)?.trim() || undefined;
  switch (action) {
    case "search":
      return { action, json, query: positional.join(" ") || undefined };
    case "list":
      return { action, json, query: flags.kind };
    case "show":
      return { action, json, thread: threadRef(positional[0]) };
    case "reply":
    case "close":
      return { action, json, thread: threadRef(positional[0]), body: text(positional[1]) };
    case "ask":
      return { action, json, thread: { title: positional[0], kind: "question" }, body: text(flags.body) };
    case "post": {
      // topic KEY TITLE: posts the thread, or replies on the key's open one (the answer says which).
      const title = flags.topic ? positional[1] : positional[0];
      return { action, json, thread: { title, kind: flags.kind }, body: text(flags.body) };
    }
  }
}

/// The lines `head -N`/`tail -N` keep (10 by default), or Infinity for any other filter: what
/// `grep`, `sed`, `cut` drop is not a count of lines.
function linesKept(words: string[]): number {
  if (words[0] !== "head" && words[0] !== "tail") return Infinity;
  let at = -1;
  for (let i = 1; i < words.length; i += 1) {
    if (HEAD_TAIL_FLAG_RE.test(words[i]!)) {
      at = i;
      break;
    }
  }
  if (at < 0) return words.length > 1 ? Infinity : 10;
  const word = words[at]!;
  const inline = DIGITS_END_RE.exec(word);
  const n = Number(inline ? inline[1] : words[at + 1]);
  return Number.isFinite(n) && n > 0 ? n : Infinity;
}

function threadRef(word: string | undefined): ForumThreadRef | undefined {
  const match = word ? THREAD_REF_RE.exec(word) : undefined;
  return match ? { number: Number(match[2]), mark: match[1] } : undefined;
}

type Segment = { words: string[]; op?: "|" | "&&" | "||" | ";" };

/// A command line's simple commands and the operator after each, or undefined for what this does not
/// read: command substitution, subshells, a background `&`, more than one line.
function shellSegments(line: string): Segment[] | undefined {
  const segments: Segment[] = [];
  let words: string[] = [];
  let word = "";
  let inWord = false;
  let hasBuilt = false;
  let segStart = 0;
  const len = line.length;
  const flushPlain = (end: number) => {
    if (!hasBuilt) {
      word = line.slice(segStart, end);
      hasBuilt = true;
    } else if (end > segStart) {
      word += line.slice(segStart, end);
    }
  };
  const endWord = (end: number) => {
    if (inWord) {
      words.push(hasBuilt ? (end > segStart ? word + line.slice(segStart, end) : word) : line.slice(segStart, end));
    }
    word = "";
    inWord = false;
    hasBuilt = false;
  };
  const endSegment = (end: number, op?: Segment["op"]) => {
    endWord(end);
    if (!words.length) return false;
    segments.push({ words, op });
    words = [];
    return true;
  };
  for (let i = 0; i < len; i += 1) {
    const c = line.charCodeAt(i);
    if (c === 39 /* ' */) {
      if (inWord) flushPlain(i);
      else {
        inWord = true;
        hasBuilt = true;
      }
      const close = line.indexOf("'", i + 1);
      if (close < 0) return undefined;
      if (close > i + 1) word += line.slice(i + 1, close);
      i = close;
      segStart = i + 1;
    } else if (c === 34 /* " */) {
      if (inWord) flushPlain(i);
      else {
        inWord = true;
        hasBuilt = true;
      }
      let j = i + 1;
      let dqSeg = j;
      for (; j < len && line.charCodeAt(j) !== 34; j += 1) {
        const dc = line.charCodeAt(j);
        if (dc === 92 /* \ */ && j + 1 < len) {
          if (j > dqSeg) word += line.slice(dqSeg, j);
          j += 1;
          word += line[j]!;
          dqSeg = j + 1;
        } else if (dc === 96 || (dc === 36 && j + 1 < len && line.charCodeAt(j + 1) === 40)) {
          return undefined;
        }
      }
      if (j >= len) return undefined;
      if (j > dqSeg) word += line.slice(dqSeg, j);
      i = j;
      segStart = i + 1;
    } else if (c === 92 /* \ */ && i + 1 < len) {
      if (inWord) flushPlain(i);
      else {
        inWord = true;
        hasBuilt = true;
      }
      i += 1;
      word += line[i]!;
      segStart = i + 1;
    } else if (c === 32 || c === 9) {
      endWord(i);
    } else if (
      c === 10 ||
      c === 96 ||
      c === 40 ||
      c === 41 ||
      (c === 36 && i + 1 < len && line.charCodeAt(i + 1) === 40)
    ) {
      return undefined;
    } else if (c === 124 || c === 59 || c === 38) {
      // `2>&1` is a redirect, not an operator.
      if (c === 38 && i > 0 && line.charCodeAt(i - 1) === 62 /* > */) {
        if (!inWord) {
          inWord = true;
          segStart = i;
        }
        continue;
      }
      const next = i + 1 < len ? line.charCodeAt(i + 1) : -1;
      let op: Segment["op"] | undefined;
      let opLen = 1;
      if (c === 124 && next === 124) {
        op = "||";
        opLen = 2;
      } else if (c === 38 && next === 38) {
        op = "&&";
        opLen = 2;
      } else if (c === 124) {
        op = "|";
      } else if (c === 59) {
        op = ";";
      }
      if (!op || !endSegment(i, op)) return undefined;
      if (opLen === 2) i += 1;
    } else if (!inWord) {
      inWord = true;
      segStart = i;
    }
  }
  endWord(len);
  if (words.length) segments.push({ words });
  else if (segments.length > 0 && segments[segments.length - 1]!.op && segments[segments.length - 1]!.op !== ";")
    return undefined;
  else if (segments.length > 0 && segments[segments.length - 1]!.op === ";")
    segments[segments.length - 1]!.op = undefined;
  return segments.length ? segments : undefined;
}

/// First line matching `re` (tested on trimmed line) without splitting the whole output.
function firstMatchingLine(output: string, re: RegExp): RegExpExecArray | undefined {
  const len = output.length;
  let pos = 0;
  while (pos <= len) {
    const nl = output.indexOf("\n", pos);
    const end = nl < 0 ? len : nl;
    const m = re.exec(output.slice(pos, end).trim());
    if (m) return m;
    if (nl < 0) break;
    pos = nl + 1;
  }
  return undefined;
}

/// The CLI's text answer, read into `call`.
function readText(call: ForumCall, output: string) {
  if (output.includes("agent-forum: nothing filed, open thread ")) {
    const refused = firstMatchingLine(output, REFUSED);
    if (refused) {
      call.refused = true;
      call.status = "failed";
      call.thread = { mark: refused[1], number: Number(refused[2]), title: refused[3], url: https(refused[4]) };
      return;
    }
  }
  const len = output.length;
  switch (call.tool) {
    case "search":
    case "list": {
      let pos = 0;
      while (pos <= len && call.hits.length < MAX_HITS) {
        const nl = output.indexOf("\n", pos);
        const end = nl < 0 ? len : nl;
        const line = output.slice(pos, end);
        // The agent-memory hits after the forum's are not threads.
        if ((line.startsWith("agent-memory (") || line.startsWith("also: agent-memory")) && AGENT_MEM_RE.test(line))
          break;
        const hit = line.includes("#") ? lineThread(line) : undefined;
        if (hit) {
          if (call.tool === "search" && nl >= 0) {
            const nextStart = nl + 1;
            const nextNl = output.indexOf("\n", nextStart);
            const nextEnd = nextNl < 0 ? len : nextNl;
            const next = output.slice(nextStart, nextEnd);
            if (next.startsWith("    ") && INDENT4_RE.test(next)) hit.snippet = next.trim();
          }
          call.hits.push(hit);
        }
        if (nl < 0) break;
        pos = nl + 1;
      }
      return;
    }
    case "show": {
      let at = -1;
      let comments = 0;
      let bodyOpen = false;
      const body: string[] = [];
      let lineIdx = 0;
      let pos = 0;
      while (pos <= len) {
        const nl = output.indexOf("\n", pos);
        const end = nl < 0 ? len : nl;
        const line = output.slice(pos, end);
        const isComment = line.startsWith("--- ") && COMMENT_SEP_RE.test(line);
        if (isComment) {
          comments += 1;
          if (at >= 0 && lineIdx >= at + 3) bodyOpen = false;
        }
        if (at < 0 && line.includes("#")) {
          const parsed = lineThread(line);
          if (parsed) {
            at = lineIdx;
            call.thread = { ...call.thread, ...parsed };
            bodyOpen = true;
          }
        } else if (at >= 0 && lineIdx === at + 1) {
          const by = line.startsWith("  ") ? SHOW_BY_RE.exec(line) : null;
          if (by && call.thread) call.thread.url = https(by[1]);
        } else if (bodyOpen && !isComment && lineIdx >= at + 3 && body.length < BODY_LINES) {
          const trimmed = line.trim();
          if (trimmed) body.push(trimmed);
        }
        if (nl < 0) break;
        pos = nl + 1;
        lineIdx += 1;
      }
      if (call.thread && (at >= 0 || comments)) call.thread.comments = comments;
      if (body.length) call.body = body.join("\n");
      return;
    }
    case "ask":
    case "post": {
      const posted = output.includes("posted ") ? firstMatchingLine(output, POSTED) : undefined;
      const replied = posted
        ? undefined
        : output.includes("replied on ")
          ? firstMatchingLine(output, REPLIED)
          : undefined;
      if (posted) {
        let url: string | undefined;
        let pos = 0;
        while (pos <= len) {
          const nl = output.indexOf("\n", pos);
          const end = nl < 0 ? len : nl;
          const line = output.slice(pos, end);
          if (line.startsWith("  https://") && INDENT2_HTTPS_RE.test(line)) {
            url = line.trim();
            break;
          }
          if (nl < 0) break;
          pos = nl + 1;
        }
        call.thread = {
          ...call.thread,
          mark: posted[1],
          number: Number(posted[2]),
          title: posted[3],
          url: https(url),
        };
      } else if (replied) {
        // topic: the key had an open thread, so the post went there as a reply.
        call.tool = "reply";
        call.thread = { mark: replied[1], number: Number(replied[2]), url: https(replied[3]) };
      }
      return;
    }
    case "reply": {
      const replied = output.includes("replied on ") ? firstMatchingLine(output, REPLIED) : undefined;
      if (replied)
        call.thread = { ...call.thread, mark: replied[1], number: Number(replied[2]), url: https(replied[3]) };
      return;
    }
    case "close": {
      const answered = output.includes("answered ") ? firstMatchingLine(output, ANSWERED) : undefined;
      if (answered) {
        call.stillOpen = true;
        call.thread = { ...call.thread, mark: answered[1], number: Number(answered[2]) };
      }
      const closed = output.includes("answered and closed ") ? firstMatchingLine(output, CLOSED) : undefined;
      if (closed) call.thread = { ...call.thread, mark: closed[1], number: Number(closed[2]), state: "closed" };
      return;
    }
  }
}

/// The CLI's `--json` answer, read into `call`.
function readJSON(call: ForumCall, data: Record<string, unknown>) {
  if (typeof data.error === "string" && data.error) {
    call.status = "failed";
    call.error = data.error.slice(0, 200);
  }
  if (data.refused === true && isRecord(data.duplicate)) {
    call.refused = true;
    call.status = "failed";
    call.thread = threadOf(data.duplicate);
    return;
  }
  const list = (value: unknown) => {
    if (!Array.isArray(value)) return [];
    const out: ForumThreadRef[] = [];
    for (let i = 0; i < value.length && out.length < MAX_HITS; i += 1) {
      const entry = value[i];
      if (isRecord(entry)) out.push(threadOf(entry));
    }
    return out;
  };
  if (call.tool === "search") call.hits = list(data.hits);
  else if (call.tool === "list") call.hits = list(data.threads);
  else if (call.tool === "show" && isRecord(data.issue)) {
    call.thread = threadOf(data.issue);
    if (Array.isArray(data.comments)) call.thread.comments = data.comments.length;
    const body = str(data.issue.body);
    if (body) {
      const out: string[] = [];
      let pos = 0;
      const bLen = body.length;
      while (pos <= bLen && out.length < BODY_LINES) {
        const nl = body.indexOf("\n", pos);
        const end = nl < 0 ? bLen : nl;
        const trimmed = body.slice(pos, end).trim();
        if (trimmed) out.push(trimmed);
        if (nl < 0) break;
        pos = nl + 1;
      }
      call.body = out.join("\n");
    }
  } else if (isRecord(data.created)) {
    call.thread = { ...call.thread, ...threadOf(data.created) };
  } else if (isRecord(data.comment)) {
    if (call.tool !== "close") call.tool = "reply";
    const url = https(str(data.comment.html_url));
    if (url) call.thread = { ...call.thread, url };
    if (call.tool === "close") {
      call.stillOpen = data.closed === false;
      if (data.closed === true && call.thread) call.thread.state = "closed";
    }
  }
}

function lineThread(line: string): ForumThreadRef | undefined {
  const m = LINE.exec(line);
  if (!m) return undefined;
  return { mark: m[1], number: Number(m[2]), kind: m[3], state: m[4], title: m[5], updated: m[6] };
}

function threadOf(raw: Record<string, unknown>): ForumThreadRef {
  const number =
    typeof raw.number === "number" && Number.isInteger(raw.number) && raw.number > 0 ? raw.number : undefined;
  return {
    number,
    mark: raw.source === "hosted" ? "hosted" : undefined,
    title: str(raw.title),
    kind: str(raw.kind),
    state: str(raw.state),
    comments: typeof raw.comments === "number" && Number.isFinite(raw.comments) ? raw.comments : undefined,
    url: https(str(raw.url) ?? str(raw.html_url)),
    snippet: str(raw.snippet),
    updated: str(raw.updated_at)?.slice(0, 10),
  };
}

/// Tool output is untrusted: only an https link is drawn (`safeHref`), never `javascript:`.
function https(url: string | undefined): string | undefined {
  const href = url ? safeHref(url) : undefined;
  return href?.startsWith("https://") ? href : undefined;
}

/// The CLI's own line of why (`agent-forum: ...`), else the output's first line.
function errorLine(output: string): string | undefined {
  let firstNonEmpty: string | undefined;
  const len = output.length;
  let pos = 0;
  while (pos <= len) {
    const nl = output.indexOf("\n", pos);
    const end = nl < 0 ? len : nl;
    const trimmed = output.slice(pos, end).trim();
    if (trimmed) {
      if (trimmed.startsWith("agent-forum: ")) {
        const own = trimmed.slice("agent-forum: ".length).trim();
        return own ? own.slice(0, 200) : undefined;
      }
      if (firstNonEmpty === undefined) firstNonEmpty = trimmed;
    }
    if (nl < 0) break;
    pos = nl + 1;
  }
  return firstNonEmpty ? firstNonEmpty.slice(0, 200) : undefined;
}

function str(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  const trimmed = value.trim();
  return trimmed || undefined;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function parseJSON(text: string): unknown {
  let i = 0;
  const len = text.length;
  while (i < len && isAsciiWs(text.charCodeAt(i))) i += 1;
  if (i >= len || text.charCodeAt(i) !== 123 /* { */) return undefined;
  try {
    return JSON.parse(text);
  } catch {
    return undefined;
  }
}
