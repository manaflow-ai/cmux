// The paths a file tool call edits, for an edited-files row that has no diff (EditedFilesCard).
// `inputSummary` is the call's `rawInput` as JSON, in each harness's own shape:
//   Claude Code  Write/Edit/MultiEdit {file_path}, NotebookEdit {notebook_path}
//   Codex        apply_patch {patch | input | command: ["apply_patch", patch]}, file changes
//                {changes: {<path>: …}} or {changes: [{path}]}
//   opencode     write/edit/multiedit {filePath}, patch {patchText}
//   pi           write/edit {path}
//   Gemini       write_file/replace: no input, the file in locations or the title (toolNames.ts)
// Then the call's locations, a path field in a cut-off input, and a path in the title. A row never
// shows the raw input: no path found is an empty list (the card says "Unknown file").
import { parseToolInputObject } from "./toolInputCache";
import { cmuxTitle } from "./conversation/cmuxExec";
import { computerUseTitle } from "./conversation/computerUseCalls";
import { mcpCall, mcpDescription, mcpPlainLine, mcpUsing } from "./conversation/mcpCalls";
import { harnessToolLabel } from "./harnessToolLabels";
import { currentLanguage, translatorFor } from "./i18n";
import { commandLine, commandLook, commandSaid } from "./conversation/commandActions";
import { CANONICAL_VERB, canonicalCall, toolForName, type CanonicalCall } from "./toolNames";
import type { AcpmuxActivity } from "./model";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

/// Field names that hold the edited file, in the order the harnesses use them.
const PATH_KEYS = ["file_path", "filePath", "notebook_path", "notebookPath", "absolute_path", "path", "target_file"];
/// Field names that hold an apply_patch body.
const PATCH_KEYS = ["patch", "patchText", "input"];
const PATCH_FILE = /^\*\*\* (?:Add|Update|Delete) File: (.+)$/gm;
const PATCH_MOVE = /^\*\*\* Move to: (.+)$/gm;
const CUT_PATH_KEY_RE = new RegExp(`"(?:${PATH_KEYS.join("|")})"\\s*:\\s*"((?:[^"\\\\]|\\\\.)*)"`, "g");
const JSON_START_RE = /^\s*[[{]/;
const BAD_PATH_CHAR_RE = /[\n{}"]/;
const FILE_EXT_RE = /^[\w.-]+\.[A-Za-z0-9]{1,12}$/;
const ESCAPED_NEWLINE_RE = /\\n/g;
function hasEscapeOrControl(raw: string): boolean {
  for (let i = 0; i < raw.length; i += 1) {
    const c = raw.charCodeAt(i);
    if (c === 92 || c < 0x20) return true;
  }
  return false;
}

/// The edited paths, in first-seen order without repeats.
export function editedPaths(tool: Tool): string[] {
  const found: string[] = [];
  let seen: Set<string> | undefined;
  const add = (value: unknown) => {
    if (typeof value !== "string") return;
    const path = value.trim();
    if (!path || path.length > 4096 || path.indexOf("\n") >= 0) return;
    if (seen) {
      if (seen.has(path)) return;
      seen.add(path);
    } else if (found.length >= 8) {
      seen = new Set(found);
      if (seen.has(path)) return;
      seen.add(path);
    } else if (found.includes(path)) {
      return;
    }
    found.push(path);
  };
  const input = parseInput(tool.inputSummary);
  if (input) fromInput(input, add);
  if (!found.length && tool.locations) {
    for (let i = 0; i < tool.locations.length; i += 1) add(tool.locations[i]!.path);
  }
  if (!found.length && tool.inputSummary && !input) {
    // A summary that is not JSON: a cut-off input, or the path itself (`notes.txt`).
    if (JSON_START_RE.test(tool.inputSummary)) fromCutInput(tool.inputSummary, add);
    else add(looksLikePath(tool.inputSummary.trim()));
  }
  if (!found.length) {
    // Gemini's write_file and replace send no input: their titles name the file ("Writing to a.py").
    const call = canonicalCall(tool);
    if (call?.tool === "edit" || call?.tool === "write") add(call.input.path);
  }
  if (!found.length) add(titlePath(tool.title));
  return found;
}

/// A short row label that describes a call without ever falling back to its raw JSON input.
/// Paths come from the same harness-aware reader as edited-file cards, so a Write whose content
/// precedes `file_path` still reads as `Write gen.py`. A file inside `cwd` reads by its path from there.
///
/// A `$name` or `${name}` a title shows as written.
const UNEXPANDED = /\$\{?[A-Za-z_]/;
const HAS_SPACE_RE = /\s/;
const EMPTY_MCP_NAMES: ReadonlyMap<string, string> = new Map();
const WHITESPACE_RUN_RE = /\s+/g;

export function toolLabel(
  tool: Tool,
  fallback: string,
  commandLabel: (command: string) => string,
  cwd?: string,
  unnamedCommand?: string,
  /// False only inside an explicit raw-command disclosure.
  saysWhatItDid = true,
): string {
  const description = tool.description?.trim();
  if (saysWhatItDid && description) return description;
  const title = readableName(tool.title);
  const fallbackName = readableName(fallback, tool.kind) || "Tool";
  const command = tool.command?.trim();
  // Without its setup, a leading `cd <folder> &&` included: the opened Shell block names the folder (#20456).
  // Never cut by length: the line it draws on ends in a CSS ellipsis at its right edge.
  // A harness's own title that kept a shell variable ("Read $f", Codex's parse of a loop) reads as
  // its command does: a label never shows a `$f` (Leo, 2026-11-21: "this is not a good enough tool
  // call heading that we have derived").
  if (command && (tool.kind === "execute" || UNEXPANDED.test(title))) {
    const look = commandLook();
    const said = saysWhatItDid ? commandSaid(translatorFor(currentLanguage()), tool) : undefined;
    // Cleaning is for a finished row's label; a running row and the live line keep the line as written.
    const finished = saysWhatItDid && tool.status !== "pending" && tool.status !== "in_progress";
    return said ?? commandLabel(commandLine(command, look, finished));
  }
  if (unnamedCommand && isBareShellName(tool, title || fallbackName)) return unnamedCommand;
  // An MCP call reads as Claude Code words it, "Using repo: repo grep" (mcpUsing), never as
  // `mcp__<server>__<tool>`.
  const call = mcpCall(tool);
  // The cmux server's own calls say what they do ("Listing workspaces", cmuxExec.ts).
  if (call) {
    const desc = mcpDescription(call);
    if (desc) return desc;
    const t = translatorFor(currentLanguage());
    const running = tool.status === "pending" || tool.status === "in_progress";
    const calls = [call];
    const tools = [tool];
    return (
      computerUseTitle(t, calls, tools, EMPTY_MCP_NAMES, running) ??
      cmuxTitle(t, calls, tools) ??
      mcpPlainLine(t, calls, EMPTY_MCP_NAMES, running) ??
      mcpUsing(t, call, running)
    );
  }
  // Defer editedPaths(tool) past command/bare-shell/MCP early returns so non-file calls skip JSON parsing.
  const paths = editedPaths(tool);
  // An edit of several files keeps a title that says more than its verb ("Edit 2 files"): naming
  // the first file alone would read as an edit of that one file.
  if (paths.length > 1 && HAS_SPACE_RE.test(title)) return title;
  // A harness's built-in tool reads as every harness's does (toolNames.ts): Gemini's read_file
  // "src/foo.ts" and opencode's read read "Read src/foo.ts", as Claude Code's Read does.
  const canonical = canonicalCall(title ? tool : { ...tool, title: fallbackName });
  // A write or edit waiting on its permission keeps its own title ("Writing to notes.md"), as
  // WriteLabel.tsx `writeCall` leaves it (cx-p5fgx).
  // Claude Code's own "Write x.ts" reads as it did (its path, below).
  if (
    title &&
    tool.status === "pending" &&
    (canonical?.tool === "write" || canonical?.tool === "edit") &&
    !OWN_VERBS.has(firstWord(title)) &&
    // A bare tool name ("write", "patch") says less than its file: it reads as the edit's verb and path.
    toolForName(title) === undefined
  )
    return title;
  const named = canonical && canonicalLabel(canonical, title, paths, cwd);
  if (named) return named;
  if (paths.length) {
    const action = firstWord(title || fallbackName);
    return title.includes(paths[0]!) ? title : `${action} ${fromFolder(paths[0]!, cwd)}`;
  }
  // A harness's own tool reads as what it does ("Scheduled a wakeup"), never as "ScheduleWakeup".
  return harnessToolLabel(translatorFor(currentLanguage()), tool, title || fallbackName) ?? (title || fallbackName);
}

/// The titles' own verbs a row keeps: acpmux's for Claude Code (`tool_title`) and Codex's. A raw tool
/// name ("NotebookRead", "WebFetch") takes the canonical verb.
const OWN_VERBS = new Set(["Read", "Grep", "Glob", "Search", "Fetch", "List", "Edit", "Write"]);

/// A canonical read, search, list or web call's label: its verb, then its file, pattern, page or
/// words. The verb is the title's own when it is one already ("Read", "Grep", "Search": Claude Code's
/// and Codex's titles read as they did), else the canonical one ("read_file" reads "Read"). Undefined
/// for any other tool, or a call that names no subject yet.
function canonicalLabel(
  call: CanonicalCall,
  title: string,
  paths: readonly string[],
  cwd?: string,
): string | undefined {
  const head = firstWord(title);
  const own = OWN_VERBS.has(head);
  const verb = own ? head : CANONICAL_VERB[call.tool];
  switch (call.tool) {
    case "read":
    case "list":
    case "edit":
    case "write": {
      const path = paths[0] ?? call.input.path;
      if (!path) return undefined;
      return own && title.includes(path) ? title : `${verb} ${fromFolder(path, cwd)}`;
    }
    case "search":
      // l10n-allow: English until translated: the harness's own search row verb
      return call.input.pattern ? `Search for ${call.input.pattern}` : undefined;
    case "glob":
      return call.input.pattern ? `${verb} ${call.input.pattern}` : undefined;
    case "fetch":
      return call.input.url ? `${verb} ${call.input.url}` : undefined;
    case "websearch":
      return call.input.query ? `${verb} ${call.input.query}` : undefined;
    default:
      return undefined;
  }
}

/// A shell tool's own name standing in for a label: "Bash", "Shell", "Terminal", `exec_command`.
const BARE_SHELL_NAMES = /^(bash|shell|terminal|exec|exec_command|run_shell_command|local_shell|command)$/i;

/// A call whose only name is its shell tool's (before its input arrives, or a harness that sends
/// none): it reads as a command, not as "Bash".
export function isBareShellName(tool: Tool, label: string): boolean {
  return !tool.command?.trim() && (BARE_SHELL_NAMES.test(label.trim()) || toolForName(label) === "shell");
}

function isSpaceCode(code: number): boolean {
  return code === 32 || code === 9 || code === 10 || code === 13 || code === 12 || code === 11 || code === 160;
}

function fromFolder(path: string, cwd: string | undefined): string {
  if (!cwd) return path;
  let end = cwd.length;
  while (end > 0 && cwd.charCodeAt(end - 1) === 47) end -= 1;
  if (end === 0 || path.length <= end + 1 || path.charCodeAt(end) !== 47) return path;
  for (let i = 0; i < end; i += 1) {
    if (path.charCodeAt(i) !== cwd.charCodeAt(i)) return path;
  }
  return path.slice(end + 1);
}

function firstWord(value: string): string {
  const len = value.length;
  let start = 0;
  while (start < len && isSpaceCode(value.charCodeAt(start))) start += 1;
  let end = start;
  while (end < len && !isSpaceCode(value.charCodeAt(end))) end += 1;
  return start === 0 && end === len ? value : value.slice(start, end);
}

function readableName(value: string | undefined, kind?: string): string {
  const name = value?.trim() ?? "";
  return name && !name.startsWith("{") && !name.startsWith("[") ? name : (kind?.trim() ?? "");
}

function fromInput(input: Record<string, unknown>, add: (value: unknown) => void) {
  for (const key of PATH_KEYS) add(input[key]);
  for (const key of PATCH_KEYS) if (typeof input[key] === "string") patchPaths(input[key] as string, add);
  const command = input.command;
  if (Array.isArray(command) && command[0] === "apply_patch") for (const part of command) patchPaths(part, add);
  else if (typeof command === "string" && command.includes("*** Begin Patch")) patchPaths(command, add);
  const changes = input.changes;
  if (Array.isArray(changes)) {
    for (const change of changes) if (change && typeof change === "object") add((change as { path?: unknown }).path);
  } else if (changes && typeof changes === "object") {
    for (const path in changes) {
      if (Object.hasOwn(changes, path)) add(path);
    }
  }
  const edits = input.edits;
  if (Array.isArray(edits))
    for (const edit of edits)
      if (edit && typeof edit === "object") for (const key of PATH_KEYS) add((edit as Record<string, unknown>)[key]);
}

function patchPaths(text: unknown, add: (value: unknown) => void) {
  if (typeof text !== "string" || text.indexOf("*** ") < 0) return;
  PATCH_FILE.lastIndex = 0;
  let match: RegExpExecArray | null;
  while ((match = PATCH_FILE.exec(text)) !== null) add(match[1]);
  PATCH_MOVE.lastIndex = 0;
  while ((match = PATCH_MOVE.exec(text)) !== null) add(match[1]);
}

/// A path field in an input that is not whole JSON (a long input cut off on the way).
function fromCutInput(text: string, add: (value: unknown) => void) {
  CUT_PATH_KEY_RE.lastIndex = 0;
  let match: RegExpExecArray | null;
  while ((match = CUT_PATH_KEY_RE.exec(text)) !== null) {
    const raw = match[1]!;
    if (!hasEscapeOrControl(raw)) {
      add(raw);
      continue;
    }
    try {
      add(JSON.parse(`"${raw}"`));
    } catch {
      // A field cut inside its escape is no path.
    }
  }
  if (text.indexOf("*** ") >= 0) patchPaths(text.replace(ESCAPED_NEWLINE_RE, "\n"), add);
}

/// `Write /tmp/a.py`, `Edit \`src/a.ts\``: the title's last word when it reads as a path.
function titlePath(title: string): string | undefined {
  const trimmed = title.trim();
  if (!trimmed) return undefined;
  let i = 0;
  while (i < trimmed.length && !isSpaceCode(trimmed.charCodeAt(i))) i += 1;
  if (i >= trimmed.length) return undefined;
  while (i < trimmed.length && isSpaceCode(trimmed.charCodeAt(i))) i += 1;
  if (i >= trimmed.length) return undefined;
  let rest = trimmed.slice(i);
  // Collapse non-single-space runs only when present (most titles have single spaces).
  let needsCollapse = false;
  for (let j = 0; j < rest.length; j += 1) {
    const code = rest.charCodeAt(j);
    if (isSpaceCode(code) && (code !== 32 || (j + 1 < rest.length && isSpaceCode(rest.charCodeAt(j + 1))))) {
      needsCollapse = true;
      break;
    }
  }
  if (needsCollapse) rest = rest.replace(WHITESPACE_RUN_RE, " ");
  if (rest.charCodeAt(0) === 96) rest = rest.slice(1);
  if (rest.length > 0 && rest.charCodeAt(rest.length - 1) === 96) rest = rest.slice(0, -1);
  return looksLikePath(rest);
}

/// `text` when it reads as one path: a folder in it, or a file name with an extension.
function looksLikePath(text: string): string | undefined {
  if (!text || BAD_PATH_CHAR_RE.test(text)) return undefined;
  return text.indexOf("/") >= 0 || FILE_EXT_RE.test(text) ? text : undefined;
}

const parseInput = parseToolInputObject;
