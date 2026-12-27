// The cmux MCP server's own calls as the transcript says them (Leo, 2026-10-30: "these should be
// rendered better than just cmux called cmux exec we know what these are supposed to be"): a
// `cmux_exec` script reads as what it did, from its result's `call_log` once it has finished
// ("Opened 12 agent sessions in Leads") and from the `cmux.call("<name>")` / `cmux.<tool>(` calls in
// its script while it runs ("Listing workspaces"); a `cmux_docs` search and the server's own tools
// called directly (`mcp__cmux__workspace_list`) read the same way. Every other MCP tool keeps
// mcpCalls.ts's line.
//
// What a call holds is read once per tool-call snapshot (`execView`, a WeakMap on the immutable
// tool object), never per render or per streamed token; a title is that summary put into words.
import type { StringKey, Translate } from "../i18n";
import { createStringLru } from "./jsonParseCache";
import type { AcpmuxActivity } from "../model";
import type { McpCall, McpNames } from "./mcpCalls";
import { losesNumbers } from "./toolResult";
import { treeText, valueTree, type TreeLine } from "./valueTree";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

/// The code-mode tools the cmux server lists (cmux-tui `cli/mcp/code_mode.rs` EXEC and DOCS).
const EXEC = "cmux_exec";
const DOCS = "cmux_docs";

const WS_CHAR_RE = /\s/;

function isWsAt(text: string, index: number): boolean {
  const c = text.charCodeAt(index);
  if (c <= 32) return c === 32 || c === 9 || c === 10 || c === 13 || c === 11 || c === 12;
  if (c < 160) return false;
  return WS_CHAR_RE.test(text[index]!);
}

function isWordChar(c: number): boolean {
  return (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57) || c === 95;
}

function isLineTerminator(c: number): boolean {
  return c === 10 || c === 13 || c === 0x2028 || c === 0x2029;
}

function matchLowerAt(text: string, pos: number, word: string): boolean {
  const wlen = word.length;
  if (pos + wlen > text.length) return false;
  for (let i = 0; i < wlen; i += 1) {
    const c = text.charCodeAt(pos + i);
    const lo = c >= 65 && c <= 90 ? c + 32 : c;
    if (lo !== word.charCodeAt(i)) return false;
  }
  return true;
}

/// The cmux server's MCP name: Claude Code's `mcp__cmux__…`, Codex's `cmux.…`, and any harness
/// that names it `cmux-next` or `cmux_app`. Matches /^cmux(?:[-_](?:next|app|dev))?$/i.
function isCmuxServer(server: string): boolean {
  const len = server.length;
  if (len !== 4 && len !== 8 && len !== 9) return false;
  if (!matchLowerAt(server, 0, "cmux")) return false;
  if (len === 4) return true;
  const sep = server.charCodeAt(4);
  if (sep !== 45 && sep !== 95) return false;
  if (len === 9) return matchLowerAt(server, 5, "next");
  return matchLowerAt(server, 5, "app") || matchLowerAt(server, 5, "dev");
}

/// Tool families that are the cmux server's own (its daemon and app tools). Other families the
/// server folds in (`cua_*`, `subsessions_*`, `secrets_*`, `forum_*`, `acpmux_*`) belong to other
/// servers and keep their own rows.
const OWN_FAMILIES = new Set(["workspace", "pane", "tab", "terminal", "screen", "window", "notification", "app"]);

/// One entry of the verb table: the line once the calls finished (a plural string over `{n}` when
/// it counts) and while they run, whether it changes something (a change outranks a lookup in a
/// script's title) and whether it names the workspace it acted in.
type Verb = { done: StringKey; doing: StringKey; change: boolean; counts?: boolean; where?: boolean };

const verb = (done: StringKey, doing: StringKey, change: boolean, extra: Partial<Verb> = {}): Verb => ({
  done,
  doing,
  change,
  ...extra,
});

/// cmux tool names to what they did. Calls that read the same way share one entry, so a script
/// that opens sessions with both `app_agent_open` and `app_agent_open_tab` counts them together.
const OPENED_AGENTS = verb("tools.cmux.openedAgentSessions", "tools.cmux.openingAgentSession", true, {
  counts: true,
  where: true,
});
const OPENED_BROWSER = verb("tools.cmux.openedBrowserTabs", "tools.cmux.openingBrowserTab", true, {
  counts: true,
  where: true,
});
const RENAMED_WORKSPACES = verb("tools.cmux.renamedWorkspaces", "tools.cmux.renamingWorkspace", true, { counts: true });
const READ_TERMINAL = verb("tools.cmux.readTerminal", "tools.cmux.readingTerminal", false);
const VERBS: Record<string, Verb> = {
  workspace_list: verb("tools.cmux.listedWorkspaces", "tools.cmux.listingWorkspaces", false),
  pane_list: verb("tools.cmux.listedPanes", "tools.cmux.listingPanes", false),
  tab_list: verb("tools.cmux.listedTabs", "tools.cmux.listingTabs", false),
  terminal_list: verb("tools.cmux.listedTerminals", "tools.cmux.listingTerminals", false),
  workspace_create: verb("tools.cmux.createdWorkspaces", "tools.cmux.creatingWorkspace", true, { counts: true }),
  workspace_rename: RENAMED_WORKSPACES,
  app_workspace_rename: RENAMED_WORKSPACES,
  tab_rename: verb("tools.cmux.renamedTabs", "tools.cmux.renamingTab", true, { counts: true }),
  tab_create_terminal: verb("tools.cmux.openedTerminals", "tools.cmux.openingTerminal", true, {
    counts: true,
    where: true,
  }),
  tab_create_browser: OPENED_BROWSER,
  workspace_open_url: OPENED_BROWSER,
  app_agent_open: OPENED_AGENTS,
  app_agent_open_tab: OPENED_AGENTS,
  terminal_input_write: verb("tools.cmux.typedInTerminal", "tools.cmux.typingInTerminal", true, { counts: true }),
  terminal_wait: verb("tools.cmux.waitedForTerminal", "tools.cmux.waitingForTerminal", false),
  terminal_screen_read: READ_TERMINAL,
  terminal_history_read: READ_TERMINAL,
  pane_split: verb("tools.cmux.splitPanes", "tools.cmux.splittingPane", true, { counts: true, where: true }),
  tab_close: verb("tools.cmux.closedTabs", "tools.cmux.closingTab", true, { counts: true }),
  tab_focus: verb("tools.cmux.focusedTab", "tools.cmux.focusingTab", true),
  workspace_status_set: verb("tools.cmux.setStatus", "tools.cmux.settingStatus", true),
  notification_create: verb("tools.cmux.sentNotifications", "tools.cmux.sendingNotification", true, { counts: true }),
};

/// Generic cmux names (`<noun>_<verb>`, as `workspace_get` or `tab_update`) the table leaves out,
/// in the MCP rows' words (mcpCalls.ts `tools.mcp.*`). Only verbs whose meaning is plain; any other
/// name reads in the script's fallback line, by its name.
const GENERIC: Record<string, "read" | "list" | "search" | "create" | "update" | "delete"> = {
  get: "read",
  read: "read",
  show: "read",
  view: "read",
  list: "list",
  search: "search",
  find: "search",
  create: "create",
  add: "create",
  update: "update",
  set: "update",
  rename: "update",
  edit: "update",
  delete: "delete",
  remove: "delete",
};

function isNameSepAt(name: string, index: number): boolean {
  const c = name.charCodeAt(index);
  return c === 95 || c === 46 || c === 45 || isWsAt(name, index);
}

function firstWordOf(name: string): string {
  const len = name.length;
  let start = 0;
  while (start < len && isNameSepAt(name, start)) start += 1;
  if (start >= len) return "";
  let end = start + 1;
  while (end < len && !isNameSepAt(name, end)) end += 1;
  return start === 0 && end === len ? name : name.slice(start, end);
}

function nameWords(name: string): string[] {
  const words: string[] = [];
  const len = name.length;
  let i = 0;
  while (i < len) {
    while (i < len && isNameSepAt(name, i)) i += 1;
    if (i >= len) break;
    const start = i;
    i += 1;
    while (i < len && !isNameSepAt(name, i)) i += 1;
    words.push(name.slice(start, i));
  }
  return words;
}

type GenericInfo = { action: (typeof GENERIC)[string]; noun: string } | null;
const NAME_CACHE_GEN_LIMIT = 256;
let genericCacheCurrent = new Map<string, GenericInfo>();
let genericCachePrevious = new Map<string, GenericInfo>();
let spokenCacheCurrent = new Map<string, string>();
let spokenCachePrevious = new Map<string, string>();

/// A tool name's words: `tab_create_terminal` is "tab create terminal".
function spoken(name: string): string {
  const cur = spokenCacheCurrent.get(name);
  if (cur !== undefined) return cur;
  const prev = spokenCachePrevious.get(name);
  if (prev !== undefined) {
    setSpokenCache(name, prev);
    return prev;
  }
  const result = nameWords(name).join(" ") || name;
  setSpokenCache(name, result);
  return result;
}

function setSpokenCache(name: string, value: string): void {
  if (spokenCacheCurrent.size >= NAME_CACHE_GEN_LIMIT) {
    spokenCachePrevious = spokenCacheCurrent;
    spokenCacheCurrent = new Map<string, string>();
  }
  spokenCacheCurrent.set(name, value);
}

function setGenericCache(name: string, value: GenericInfo): void {
  if (genericCacheCurrent.size >= NAME_CACHE_GEN_LIMIT) {
    genericCachePrevious = genericCacheCurrent;
    genericCacheCurrent = new Map<string, GenericInfo>();
  }
  genericCacheCurrent.set(name, value);
}

/// Whether `call` is the cmux server's own: `cmux_exec`, `cmux_docs`, or one of its tools the
/// transcript knows how to say.
export function isCmuxCall(call: McpCall): boolean {
  if (!isCmuxServer(call.server)) return false;
  if (call.tool === EXEC || call.tool === DOCS) return true;
  return OWN_FAMILIES.has(firstWordOf(call.tool)) && (call.tool in VERBS || genericOf(call.tool) !== undefined);
}

/// Whether `call` runs a cmux script, which draws its own row even beside another script.
export function isCmuxExec(call: McpCall): boolean {
  return isCmuxServer(call.server) && call.tool === EXEC;
}

function genericOf(name: string): { action: (typeof GENERIC)[string]; noun: string } | undefined {
  const cur = genericCacheCurrent.get(name);
  if (cur !== undefined) return cur ?? undefined;
  const prev = genericCachePrevious.get(name);
  if (prev !== undefined) {
    setGenericCache(name, prev);
    return prev ?? undefined;
  }
  const words = nameWords(name);
  let found: GenericInfo = null;
  for (let at = words.length - 1; at > 0; at--) {
    const action = GENERIC[words[at]!];
    if (action) {
      let noun = "";
      for (let i = 0; i < words.length; i += 1) {
        if (i === at) continue;
        noun = noun ? `${noun} ${words[i]!}` : words[i]!;
      }
      found = { action, noun };
      break;
    }
  }
  setGenericCache(name, found);
  return found ?? undefined;
}

/// One record of a script's `call_log` (code_mode.rs `exec`): the tool it called and how it went.
/// `shown` is what acpmux's `wrap_up` showed (code_mode.rs keeps it for that call only, wrapUp.ts).
export type ExecCall = { name: string; ok: boolean; state?: string; shown?: Record<string, unknown> };

/// What a `cmux_exec` call holds, read once per snapshot of the call.
export type ExecView = {
  /// The script, with its real line breaks.
  script?: string;
  /// The tools its source calls, in order, each once (`cmux.call("x")`, `cmux.x(`).
  scriptCalls: string[];
  /// Whether its source searches the tools (`cmux.docs(`), and the one query it searches for.
  docs: boolean;
  docsQuery?: string;
  /// The finished script's answer (`{calls, call_log, logs, result}` or `{error, state, …}`), when
  /// its response is one.
  answer?: {
    calls: number;
    callLog: ExecCall[];
    truncated: boolean;
    result?: unknown;
    error?: unknown;
    logs: string[];
    hasResult: boolean;
    /// False when the response holds a number a double would change (a 64-bit id): the opened row
    /// then shows the response as it came, never parsed and rounded (toolResult.ts).
    exact: boolean;
  };
  /// The workspace the script acted in, by name, when it names exactly one.
  workspace?: string;
};

const viewCache = new WeakMap<Tool, ExecView>();
/// Responses larger than this are not searched for their answer (the server caps a result well
/// below it, code_mode.rs `fit`).
const MAX_ANSWER_CHARS = 1_000_000;

/// Zero-regex scan for `\bcmux\.docs\s*\(` and `/cmux\.docs\(\s*(["'`])((?:(?!\1)[^\\\n]|\\.){1,80})\1/g`.
function scanDocs(source: string): { docs: boolean; docsQuery?: string } {
  const len = source.length;
  let pos = source.indexOf("cmux.docs");
  if (pos < 0) return { docs: false };
  let docs = false;
  let only: string | undefined;
  let multiple = false;
  while (pos >= 0) {
    const after = pos + 9;
    // Check DOCS_CALL_RE: /\bcmux\.docs\s*\(/
    if (!docs && (pos === 0 || !isWordChar(source.charCodeAt(pos - 1)))) {
      let k = after;
      while (k < len && isWsAt(source, k)) k += 1;
      if (k < len && source.charCodeAt(k) === 40) docs = true;
    }
    // Check DOCS_QUERY_RE: /cmux\.docs\(\s*(["'`])((?:(?!\1)[^\\\n]|\\.){1,80})\1/g
    if (!multiple && after < len && source.charCodeAt(after) === 40) {
      let k = after + 1;
      while (k < len && isWsAt(source, k)) k += 1;
      if (k < len) {
        const quote = source.charCodeAt(k);
        if (quote === 34 || quote === 39 || quote === 96) {
          const qStart = k + 1;
          let j = qStart;
          let items = 0;
          let matched = false;
          while (j < len && items < 80) {
            const c = source.charCodeAt(j);
            if (c === quote) {
              matched = items >= 1;
              break;
            }
            if (c === 92) {
              if (j + 1 >= len || isLineTerminator(source.charCodeAt(j + 1))) break;
              j += 2;
              items += 1;
            } else if (c === 10) {
              break;
            } else {
              j += 1;
              items += 1;
            }
          }
          if (!matched && items === 80 && j < len && source.charCodeAt(j) === quote) matched = true;
          if (matched) {
            const q = source.slice(qStart, j);
            if (only === undefined) only = q;
            else if (only !== q) multiple = true;
            pos = source.indexOf("cmux.docs", j + 1);
            continue;
          }
        }
      }
    }
    pos = source.indexOf("cmux.docs", after);
  }
  return only !== undefined && !multiple ? { docs, docsQuery: only } : { docs };
}

export function execView(tool: Tool, args: unknown): ExecView {
  const cached = viewCache.get(tool);
  if (cached) return cached;
  const script = isRecord(args) && typeof args.script === "string" ? args.script : undefined;
  const source = script ?? "";
  const answer = !isRunningTool(tool) && tool.output ? readAnswer(tool.output) : undefined;
  const { docs, docsQuery } = scanDocs(source);
  const view: ExecView = {
    ...(script !== undefined && { script }),
    scriptCalls: scriptCalls(source),
    docs,
    ...(docsQuery !== undefined && { docsQuery }),
    ...(answer && { answer }),
  };
  const workspace = workspaceName(source, answer?.result);
  if (workspace) view.workspace = workspace;
  viewCache.set(tool, view);
  return view;
}

const isRunningTool = (tool: Tool) => tool.status === "pending" || tool.status === "in_progress";

const SCRIPT_CALLS_RE =
  /\/\/[^\n]*|\/\*[\s\S]*?\*\/|\bcmux\s*\.\s*call\s*\(\s*(["'`])([A-Za-z][\w.]{0,127})\1|\bcmux\s*\.\s*([A-Za-z_]\w{0,127})\s*\(|\bcu\s*\.\s*([A-Za-z_]\w{0,127})\s*\(|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|`(?:\\.|[^`\\])*`/g;

/// The tools a script's source calls, in order, each once: `cmux.call("name", …)`,
/// `cmux.<name>(…)`, and `cu.<name>(…)` (the Computer Use prelude namespace, normalized to
/// `cu_<name>`), `cmux.docs` aside (it is a search, not a call). Comments and string literals are
/// skipped so documentation like `// cu.click()` is never treated as a call.
export function scriptCalls(source: string): string[] {
  if (!source.includes("cmux") && !source.includes("cu")) return [];
  const names: string[] = [];
  const seen = new Set<string>();
  const slice = source.length > 256 << 10 ? source.slice(0, 256 << 10) : source;
  SCRIPT_CALLS_RE.lastIndex = 0;
  for (let match = SCRIPT_CALLS_RE.exec(slice); match !== null; match = SCRIPT_CALLS_RE.exec(slice)) {
    const name = match[4] ? `cu_${match[4]}` : (match[2] ?? match[3]);
    if (!name || name === "call" || name === "docs" || seen.has(name)) continue;
    seen.add(name);
    names.push(name);
    if (names.length >= 64) break;
  }
  return names;
}

/// The script's answer in its response: the object with its `call_log`, wherever the harness put
/// it (the MCP result's structured content, its text block, or the text itself), or nil for a
/// response that holds none (an error the harness wrote as text, a cut response).
export function readAnswer(output: string): ExecView["answer"] {
  if (output.length > MAX_ANSWER_CHARS) return undefined;
  // Every JSON layer is checked before it is parsed (the response, then any text block in it):
  // one with an integer a double would round keeps the answer from drawing as a tree.
  const layers = { exact: true };
  const found = findAnswer(parse(output), 0, layers);
  if (!found) return undefined;
  if (layers.exact && losesNumbers(output)) layers.exact = false;
  const records = Array.isArray(found.call_log) ? found.call_log : [];
  const callLog: ExecCall[] = [];
  for (let i = 0; i < records.length; i += 1) {
    const record = records[i];
    if (!isRecord(record) || typeof record.name !== "string") continue;
    callLog.push({
      name: record.name,
      ok: record.ok === true,
      ...(typeof record.state === "string" && { state: record.state }),
      ...(isRecord(record.shown) && { shown: record.shown }),
    });
  }
  const logs: string[] = [];
  if (Array.isArray(found.logs)) {
    for (let i = 0; i < found.logs.length; i += 1) {
      const line = found.logs[i];
      if (typeof line === "string") logs.push(line);
    }
  }
  return {
    calls: typeof found.calls === "number" && Number.isFinite(found.calls) ? found.calls : callLog.length,
    callLog,
    truncated: found.call_log_truncated === true,
    ...("result" in found && { result: found.result }),
    ...("error" in found && { error: found.error }),
    logs,
    hasResult: "result" in found,
    exact: layers.exact,
  };
}

function startsWithBrace(value: string): boolean {
  const len = value.length;
  let i = 0;
  while (i < len && isWsAt(value, i)) i += 1;
  return i < len && value.charCodeAt(i) === 123;
}

const ANSWER_KEYS = ["structuredContent", "content", "text", "output", "result"] as const;

function findAnswer(value: unknown, depth: number, layers: { exact: boolean }): Record<string, unknown> | undefined {
  if (depth > 5) return undefined;
  if (typeof value === "string") {
    if (!startsWithBrace(value)) return undefined;
    const parsed = parse(value);
    const found = findAnswer(parsed, depth + 1, layers);
    if (found && losesNumbers(value)) layers.exact = false;
    return found;
  }
  if (Array.isArray(value)) {
    const limit = Math.min(value.length, 8);
    for (let i = 0; i < limit; i += 1) {
      const found = findAnswer(value[i], depth + 1, layers);
      if (found) return found;
    }
    return undefined;
  }
  if (!isRecord(value)) return undefined;
  if (Array.isArray(value.call_log) || (typeof value.calls === "number" && ("result" in value || "error" in value)))
    return value;
  // The MCP result: its structured content first (the answer itself), then its blocks' text.
  for (let i = 0; i < ANSWER_KEYS.length; i += 1) {
    const key = ANSWER_KEYS[i]!;
    if (!(key in value)) continue;
    const found = findAnswer(value[key], depth + 1, layers);
    if (found) return found;
  }
  return undefined;
}

function isHexChar(c: number): boolean {
  return (c >= 48 && c <= 57) || (c >= 97 && c <= 102) || (c >= 65 && c <= 70);
}

function isCrockfordChar(c: number): boolean {
  if (c >= 48 && c <= 57) return true;
  const up = c >= 97 && c <= 122 ? c - 32 : c;
  return up >= 65 && up <= 90 && up !== 73 && up !== 76 && up !== 79 && up !== 85;
}

/// A selector the server resolves (`current`, `focused`) or a public id, never a name to show.
/// Matches /^(?:current|focused|ws_[\w-]+|[0-9a-f]{8}-[0-9a-f-]{27,}|[0-9A-HJKMNP-TV-Z]{26})$/i.
function isNotAName(value: string): boolean {
  const len = value.length;
  if (len === 7 && (matchLowerAt(value, 0, "current") || matchLowerAt(value, 0, "focused"))) return true;
  if (len >= 4 && matchLowerAt(value, 0, "ws_")) {
    for (let i = 3; i < len; i += 1) {
      const c = value.charCodeAt(i);
      if (!isWordChar(c) && c !== 45) return false;
    }
    return true;
  }
  if (len >= 36 && value.charCodeAt(8) === 45) {
    let ok = true;
    for (let i = 0; i < 8; i += 1) {
      if (!isHexChar(value.charCodeAt(i))) {
        ok = false;
        break;
      }
    }
    if (ok) {
      for (let i = 9; i < len; i += 1) {
        const c = value.charCodeAt(i);
        if (!isHexChar(c) && c !== 45) {
          ok = false;
          break;
        }
      }
      if (ok) return true;
    }
  }
  if (len === 26) {
    for (let i = 0; i < 26; i += 1) {
      if (!isCrockfordChar(value.charCodeAt(i))) return false;
    }
    return true;
  }
  return false;
}

/// Reads `(["'`])([^"'`\n\\]{1,80})\1` starting at `pos`. Returns `{ value, end }` or undefined.
function readSimpleQuoted(source: string, pos: number, len: number): { value: string; end: number } | undefined {
  if (pos >= len) return undefined;
  const quote = source.charCodeAt(pos);
  if (quote !== 34 && quote !== 39 && quote !== 96) return undefined;
  const start = pos + 1;
  const maxEnd = Math.min(len, start + 80);
  let j = start;
  while (j < maxEnd) {
    const c = source.charCodeAt(j);
    if (c === quote) {
      return j > start ? { value: source.slice(start, j), end: j + 1 } : undefined;
    }
    if (c === 34 || c === 39 || c === 96 || c === 10 || c === 92) return undefined;
    j += 1;
  }
  if (j < len && source.charCodeAt(j) === quote) {
    return { value: source.slice(start, j), end: j + 1 };
  }
  return undefined;
}

function scanEqQuoted(source: string, needle: string, add: (value: unknown) => void): void {
  const len = source.length;
  const nlen = needle.length;
  let pos = source.indexOf(needle);
  while (pos >= 0) {
    let k = pos + nlen;
    while (k < len && isWsAt(source, k)) k += 1;
    if (k + 1 < len && source.charCodeAt(k) === 61 && source.charCodeAt(k + 1) === 61) {
      k += 2;
      if (k < len && source.charCodeAt(k) === 61) k += 1;
      while (k < len && isWsAt(source, k)) k += 1;
      const q = readSimpleQuoted(source, k, len);
      if (q) {
        add(q.value);
        pos = source.indexOf(needle, q.end);
        continue;
      }
    }
    pos = source.indexOf(needle, pos + nlen);
  }
}

/// The one workspace a script names: a `workspace: "Leads"` argument, the title it looks a
/// workspace up by (`w.title === "Leads"`), or a workspace its result names. Nil when it names
/// none or more than one.
function workspaceName(source: string, result: unknown): string | undefined {
  const names = new Set<string>();
  const add = (value: unknown) => {
    if (typeof value !== "string") return;
    const name = value.trim();
    if (name && name.length <= 80 && !isNotAName(name) && !name.includes("${")) names.add(name);
  };
  let pos = source.indexOf("workspace");
  if (pos >= 0) {
    const len = source.length;
    let hasWorkspaceList = false;
    while (pos >= 0) {
      const beforeOk = pos === 0 || !isWordChar(source.charCodeAt(pos - 1));
      if (beforeOk) {
        // Check `\bworkspace_list\b`
        if (
          !hasWorkspaceList &&
          pos + 14 <= len &&
          source.startsWith("workspace_list", pos) &&
          (pos + 14 >= len || !isWordChar(source.charCodeAt(pos + 14)))
        ) {
          hasWorkspaceList = true;
        }
        // Check `\bworkspace\s*:\s*(["'`])([^"'`\n\\]{1,80})\1`
        let k = pos + 9;
        if (k >= len || !isWordChar(source.charCodeAt(k))) {
          while (k < len && isWsAt(source, k)) k += 1;
          if (k < len && source.charCodeAt(k) === 58) {
            k += 1;
            while (k < len && isWsAt(source, k)) k += 1;
            const q = readSimpleQuoted(source, k, len);
            if (q) {
              add(q.value);
              pos = source.indexOf("workspace", q.end);
              continue;
            }
          }
        }
      }
      pos = source.indexOf("workspace", pos + 9);
    }
    if (hasWorkspaceList) {
      scanEqQuoted(source, ".title", add);
      scanEqQuoted(source, ".name", add);
    }
  }
  if (isRecord(result)) {
    for (const key of ["workspace", "workspace_title", "workspaceTitle", "workspace_name", "workspaceName"]) {
      const value = result[key];
      add(isRecord(value) ? (value.title ?? value.name) : value);
    }
  }
  return names.size === 1 ? [...names][0] : undefined;
}

/// The plain words of an id the run's other calls name (mcpCalls.ts `mcpNames`).
function argWorkspace(args: unknown, names: McpNames): string | undefined {
  if (!isRecord(args)) return undefined;
  const value = args.workspace ?? args.workspace_id;
  if (typeof value !== "string") return undefined;
  if (names.has(value)) return names.get(value);
  const trimmed = value.trim();
  return isNotAName(trimmed) ? undefined : trimmed;
}

/// One step of a title: the verb entry (or a generic name), how many times it ran.
type Step = { name: string; count: number; verb?: Verb };

/// The calls of a finished script, by verb entry, in the order they first ran; a call that failed
/// counts only when none of its kind went through.
function finishedSteps(callLog: readonly ExecCall[]): Step[] {
  const steps = new Map<Verb | string, Step & { ok: number }>();
  for (let i = 0; i < callLog.length; i += 1) {
    const call = callLog[i]!;
    const entry = VERBS[call.name];
    const key = entry ?? call.name;
    let step = steps.get(key);
    if (!step) {
      step = { name: call.name, count: 0, ok: 0, ...(entry && { verb: entry }) };
      steps.set(key, step);
    }
    step.count += 1;
    if (call.ok) step.ok += 1;
  }
  const out: Step[] = [];
  for (const s of steps.values()) {
    out.push({ name: s.name, count: s.ok || s.count, ...(s.verb && { verb: s.verb }) });
  }
  return out;
}

/// A change outranks a lookup; among changes the one done most times; then the first.
function mainStep(steps: readonly Step[]): { main: Step; others: number } | undefined {
  let bestChange: Step | undefined;
  let changeCount = 0;
  let bestAny: Step | undefined;
  let knownCount = 0;
  for (let i = 0; i < steps.length; i += 1) {
    const step = steps[i]!;
    const known = step.verb !== undefined || genericOf(step.name) !== undefined;
    if (!known) continue;
    knownCount += 1;
    if (!bestAny || step.count > bestAny.count) bestAny = step;
    const isChange = step.verb ? step.verb.change : isGenericChange(step.name);
    if (isChange) {
      changeCount += 1;
      if (!bestChange || step.count > bestChange.count) bestChange = step;
    }
  }
  if (knownCount === 0) return undefined;
  if (bestChange) return { main: bestChange, others: changeCount - 1 };
  return { main: bestAny!, others: knownCount - 1 };
}

const isGenericChange = (name: string) => {
  const action = genericOf(name)?.action;
  return action === "create" || action === "update" || action === "delete";
};

/// One step in words: the table's line (with its count, and the workspace when it names one), or
/// a generic name in the MCP rows' words ("Read workspace", "Updated tab ×2").
function stepLine(t: Translate, step: Step, running: boolean, workspace: string | undefined): string {
  const entry = step.verb;
  if (entry) {
    const line = running ? t(entry.doing) : t(entry.done, { n: step.count });
    return entry.where && workspace ? t("tools.cmux.inWorkspace", { action: line, workspace }) : line;
  }
  const generic = genericOf(step.name)!;
  const line = t(`tools.mcp.${generic.action}`, { target: generic.noun });
  return !running && step.count > 1 ? `${line} ×${step.count}` : line;
}

function withOthers(t: Translate, line: string, others: number): string {
  return others > 0 ? t("tools.cmux.andMore", { action: line, n: others }) : line;
}

const execTitleCache = new WeakMap<ExecView, Map<Translate, { running?: string; done?: string }>>();

/// A `cmux_exec` call's title.
export function execTitle(t: Translate, view: ExecView, running: boolean): string {
  let byLang = execTitleCache.get(view);
  let entry = byLang?.get(t);
  const cached = running ? entry?.running : entry?.done;
  if (cached !== undefined) return cached;
  const computed = computeExecTitle(t, view, running);
  if (!byLang) execTitleCache.set(view, (byLang = new Map()));
  if (!entry) byLang.set(t, (entry = {}));
  if (running) entry.running = computed;
  else entry.done = computed;
  return computed;
}

function computeExecTitle(t: Translate, view: ExecView, running: boolean): string {
  const answer = view.answer;
  if (!running && answer) {
    // The server keeps only the first calls of a long script (`call_log_truncated`): a count from a
    // cut log would be wrong ("Closed 200 tabs" for 250), so such a script says its total instead.
    const complete = !answer.truncated && answer.callLog.length >= answer.calls;
    const picked = complete ? mainStep(finishedSteps(answer.callLog)) : undefined;
    if (picked) return withOthers(t, stepLine(t, picked.main, false, view.workspace), picked.others);
    const first = answer.callLog[0]?.name ?? view.scriptCalls[0];
    if (first) return t("tools.cmux.script", { n: Math.max(answer.calls, 1), first: spoken(first) });
    if (view.docs) return docsLine(t, view.docsQuery, false);
    return t("tools.cmux.scriptBare");
  }
  // Running, or finished without an answer to read (an error the harness wrote as text): the
  // script's own calls, in the tense the call is in.
  const steps = view.scriptCalls.map((name) => ({ name, count: 1, ...(VERBS[name] && { verb: VERBS[name] }) }));
  const picked = mainStep(dedupeSteps(steps));
  if (picked && running) return withOthers(t, stepLine(t, picked.main, true, view.workspace), picked.others);
  const first = view.scriptCalls[0];
  if (!first && view.docs) return docsLine(t, view.docsQuery, running);
  if (running) return first ? t("tools.cmux.runningNamed", { first: spoken(first) }) : t("tools.cmux.running");
  return first ? t("tools.cmux.scriptNamed", { first: spoken(first) }) : t("tools.cmux.scriptBare");
}

/// Script names that share a verb entry, as one step.
function dedupeSteps(steps: Step[]): Step[] {
  const seen = new Set<Verb | string>();
  const out: Step[] = [];
  for (let i = 0; i < steps.length; i += 1) {
    const step = steps[i]!;
    const key = step.verb ?? step.name;
    if (seen.has(key)) continue;
    seen.add(key);
    out.push(step);
  }
  return out;
}

function docsLine(t: Translate, query: string | undefined, running: boolean): string {
  const shown = query?.trim();
  if (shown) return t(running ? "tools.cmux.searchingFor" : "tools.cmux.searchedFor", { query: shown });
  return t(running ? "tools.cmux.searching" : "tools.cmux.searched");
}

/// A cached title and the workspace name it was made with: a direct call's title names the
/// workspace the run's names resolve, which can arrive after the row first draws.
const titleCache = new WeakMap<Tool, Map<Translate, { workspace: string | undefined; title: string }>>();

/// The title of one or more consecutive calls to one cmux tool (`calls` and their `tools`, in
/// order), or nil for calls the transcript says as any other MCP call. Kept per call snapshot and
/// language, so a row that draws again reads its title from the cache.
export function cmuxTitle(
  t: Translate,
  calls: readonly McpCall[],
  tools: readonly Tool[],
  names: McpNames = new Map(),
): string | undefined {
  const first = calls[0];
  const tool = tools[0];
  if (!first || !tool || !isCmuxCall(first)) return undefined;
  const one = calls.length === 1;
  const named = first.tool === EXEC || first.tool === DOCS ? undefined : argWorkspace(first.args, names);
  if (one) {
    const cached = titleCache.get(tool)?.get(t);
    if (cached && cached.workspace === named) return cached.title;
  }
  const running = tools.some(isRunningTool);
  let title: string;
  if (first.tool === EXEC) title = execTitle(t, execView(tool, first.args), running);
  else if (first.tool === DOCS) {
    const queries = new Set(calls.map((call) => (isRecord(call.args) ? call.args.query : undefined)));
    const query = queries.size === 1 ? [...queries][0] : undefined;
    title = docsLine(t, typeof query === "string" ? query : undefined, running);
  } else {
    const workspaces = new Set(calls.map((call) => argWorkspace(call.args, names)));
    const workspace = workspaces.size === 1 ? [...workspaces][0] : undefined;
    const entry = VERBS[first.tool];
    title = stepLine(t, { name: first.tool, count: calls.length, ...(entry && { verb: entry }) }, running, workspace);
  }
  if (one) {
    let byLanguage = titleCache.get(tool);
    if (!byLanguage) titleCache.set(tool, (byLanguage = new Map()));
    byLanguage.set(t, { workspace: named, title });
  }
  return title;
}

const parsedExecJsonCache = createStringLru<unknown>(256);

function parse(text: string): unknown {
  let i = 0;
  const len = text.length;
  while (i < len) {
    const c = text.charCodeAt(i);
    if (c !== 32 && c !== 9 && c !== 10 && c !== 13) break;
    i += 1;
  }
  if (i >= len) return undefined;
  const first = text.charCodeAt(i);
  if (
    first !== 123 &&
    first !== 91 &&
    first !== 34 &&
    first !== 45 &&
    (first < 48 || first > 57) &&
    first !== 116 &&
    first !== 102 &&
    first !== 110
  ) {
    return undefined;
  }
  return parsedExecJsonCache.getOrCompute(text, (raw) => {
    try {
      return JSON.parse(raw);
    } catch {
      return undefined;
    }
  });
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

/// What an opened `cmux_exec` row draws, in order (McpCallRows.tsx `CmuxExecDetails`); Find in
/// Chat reads the same pieces (`execText`).
export type ExecParts = {
  script?: string;
  calls: { name: string; count: number; failed: number }[];
  result?: TreeLine[];
  error?: TreeLine[];
  logs?: string;
  /// True when the response could not be read as an exact answer (an error text, a cut response,
  /// or one with a 64-bit id a double would round): the opened row shows the raw response instead.
  rawResponse: boolean;
};

const partsCache = new WeakMap<ExecView, ExecParts>();

/// The pieces of an opened `cmux_exec` row, read once per `ExecView`. `clean` drops what a host
/// injected into text (`mcpCalls.ts` `cleanText`).
export function execParts(view: ExecView, clean: (text: string) => string): ExecParts {
  const cached = partsCache.get(view);
  if (cached) return cached;
  const answer = view.answer?.exact ? view.answer : undefined;
  const calls = new Map<string, { name: string; count: number; failed: number }>();
  for (const call of answer?.callLog ?? []) {
    const entry = calls.get(call.name) ?? { name: call.name, count: 0, failed: 0 };
    entry.count += 1;
    if (!call.ok) entry.failed += 1;
    calls.set(call.name, entry);
  }
  const shown = (value: unknown) => value !== undefined && value !== null;
  const parts: ExecParts = {
    ...(view.script?.trim() && { script: view.script.replace(/\n$/, "") }),
    calls: [...calls.values()],
    ...(answer && shown(answer.result) && { result: valueTree(answer.result, clean) }),
    ...(answer && shown(answer.error) && { error: valueTree(answer.error, clean) }),
    ...(answer?.logs.length && { logs: answer.logs.join("\n") }),
    rawResponse: !answer,
  };
  partsCache.set(view, parts);
  return parts;
}

/// A called tool's line in the opened row: its name, and how many times it ran.
export const callLine = (call: ExecParts["calls"][number]) =>
  call.count > 1 ? `${call.name} ×${call.count}` : call.name;

/// The text an opened row draws, for Find (the failure counts and heads are not searched).
export function execText(parts: ExecParts, response: string | undefined): string {
  return [
    parts.script,
    parts.calls.map(callLine).join("\n"),
    parts.result && treeText(parts.result),
    parts.error && treeText(parts.error),
    parts.logs,
    parts.rawResponse ? response : undefined,
  ]
    .filter(Boolean)
    .join("\n");
}
