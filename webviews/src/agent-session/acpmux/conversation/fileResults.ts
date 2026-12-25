// What a finished read, text search or file search found, read out of its result text so the opened
// call draws it as a card (FileResultCard.tsx) instead of raw text: a Read as its file, line range
// and lines; a Grep, Glob or list as its files, each with its matching lines. Picked off the call's
// canonical tool (toolNames.ts), never its title, so every harness's read and search draw alike.
// Result text a card cannot read whole (a summary line it does not know, prose) is left to the
// generic body (ToolDetail.tsx): a card never drops lines it did not understand.
import type { AcpmuxActivity } from "../model";
import { canonicalCall } from "../toolNames";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

/// A read file: its path, the first and last line shown, and the lines without their numbers.
export type ReadPeek = { path: string; start: number; end: number; code: string };

/// One matching line of a file; `line` when the result numbered it.
export type SearchMatch = { line?: number; text: string };

/// One file a search named: its path as given, as the card names it (without the folder every file of
/// the result shares), the path to open (absolute where the session's folder is known), its matching
/// lines, and the count a count-only search gave.
export type SearchFile = {
  path: string;
  shown: string;
  open: string;
  matches: SearchMatch[];
  count?: number;
};

/// A search's files in result order, how many lines matched, and whether the harness cut it short.
export type SearchResult = { files: SearchFile[]; matches: number; truncated: boolean };

export type FileCard =
  | { kind: "read"; read: ReadPeek }
  | { kind: "search"; tool: "search" | "glob" | "list"; result: SearchResult };

/// Claude Code numbers a Read's lines `     1→text`, or `1\ttext` (cat -n). The tab form is read only
/// from Claude's own Read (`file_path` in its input): another harness's read of a TSV file keeps its
/// first column.
const NUMBERED = /^\s*(\d+)→(.*)$/;
const TAB_NUMBERED = /^\s*(\d+)\t(.*)$/;
/// `sed -n 120,160p file`, as Codex reads a range.
const SED_RANGE = /\bsed\s+-n\s+['"]?(\d+)(?:,(\d+))?p/;

/// The card a finished call's result draws as, or undefined to draw the generic body. `text` is the
/// result as the row shows it (toolResult.ts); `cwd` resolves the relative paths a search prints.
export function fileCard(tool: Tool, text: string | undefined, cwd?: string): FileCard | undefined {
  if (tool.status !== "completed" || !text?.trim()) return undefined;
  const call = canonicalCall(tool);
  if (!call) return undefined;
  if (call.tool === "read") {
    const tabs = /"file_path"\s*:/.test(tool.inputSummary ?? "");
    const read = call.input.path ? readPeek(call.input.path, text, startOf(tool, call.input.command), tabs) : undefined;
    return read && { kind: "read", read };
  }
  if (call.tool === "search" || call.tool === "glob" || call.tool === "list") {
    // A Glob or listing prints only paths, as does a Grep that says "Found N files" (Claude's default).
    const filesOnly = call.tool !== "search" || FOUND_FILES.test(text.trimStart());
    const result = searchResult(text, inputCwd(tool) ?? cwd, filesOnly);
    return result && { kind: "search", tool: call.tool, result };
  }
  return undefined;
}

/// A read's lines: numbered lines lose their numbers and start where they say; plain lines start at
/// the line the call asked for (Claude's `offset`, Codex's `sed -n A,Bp`), else 1.
export function readPeek(path: string, text: string, from = 1, tabs = true): ReadPeek | undefined {
  let end = text.length;
  while (end > 0 && text.charCodeAt(end - 1) === 10) end -= 1;
  const trimmed = end === text.length ? text : text.slice(0, end);
  const hasArrow = trimmed.includes("→");
  const hasTab = tabs && trimmed.includes("\t");
  if (!hasArrow && !hasTab) {
    let count = 1;
    for (let at = trimmed.indexOf("\n"); at >= 0; at = trimmed.indexOf("\n", at + 1)) count += 1;
    return { path, start: from, end: from + count - 1, code: trimmed };
  }
  const codeLines: string[] = [];
  let lineCount = 0;
  let counted = 0;
  let startNum = -1;
  let allConsecutive = true;
  let pos = 0;
  while (pos <= end) {
    const nl = trimmed.indexOf("\n", pos);
    const lineEnd = nl < 0 ? end : nl;
    const line = trimmed.slice(pos, lineEnd);
    let match: RegExpExecArray | null = null;
    if (hasArrow && line.includes("→")) match = NUMBERED.exec(line);
    if (!match && hasTab && line.includes("\t")) match = TAB_NUMBERED.exec(line);
    if (match) {
      counted += 1;
      const num = Number(match[1]);
      if (allConsecutive) {
        if (lineCount === 0) startNum = num;
        else if (num !== startNum + lineCount) allConsecutive = false;
        if (allConsecutive) codeLines.push(match[2]!);
      }
    } else {
      allConsecutive = false;
    }
    lineCount += 1;
    if (nl < 0) break;
    pos = nl + 1;
  }
  if (allConsecutive && counted === lineCount && lineCount > 0) {
    return {
      path,
      start: startNum,
      end: startNum + lineCount - 1,
      code: codeLines.join("\n"),
    };
  }
  // Mostly numbered lines that do not count up are a listing, not a file's lines: no card.
  if (counted > 0 && counted >= lineCount - 1) return undefined;
  return { path, start: from, end: from + lineCount - 1, code: trimmed };
}

/// Lines of a search's result that say something about it rather than name a match.
const FOUND_FILES = /^Found \d+ files?\b/;
const FOUND_TOTAL = /^Found \d+ total occurrences?\b/;
const NONE = /^No (?:files|matches) found\b/;
const TRUNCATED = /^\(Results are truncated\b/;
/// `path:12:text` (grep -n, rg), `path:text` (rg without numbers), `path:3` (a count), `12:text` (rg
/// --heading, under its file), and a bare path (files with matches, Glob, a listing).
const LINE_MATCH = /^(.+?):(\d+):(.*)$/;
const COUNT = /^(.+?):(\d+)$/;
const HEADING_MATCH = /^(\d+)[:-](.*)$/;
/// A file name without an extension or folder, as a Glob prints one at the root.
const NAME = /^[\w.-]+$/;
const TEXT_MATCH = /^([^:\s]+\.[A-Za-z0-9]{1,12}):(.*)$/;

/// A search's files and matches, or undefined when any line is neither a match, a path nor a summary
/// line it knows, or names no file. `filesOnly` (a Glob or a listing, which print only paths) also
/// takes a bare name with no extension (`LICENSE`, `Makefile`).
const TRAILING_WS_RE = /\s+$/;
const ANY_WS_RE = /\s/;
const DIGITS_ONLY_RE = /^\d+$/;
const SIMPLE_FILE_EXT_RE = /^[^\s/]+\.[A-Za-z0-9]{1,12}$/;

function trimLineEnd(text: string, start: number, end: number): string {
  let stop = end;
  while (stop > start) {
    const c = text.charCodeAt(stop - 1);
    if (c === 32 || c === 9 || c === 13 || c === 11 || c === 12) {
      stop -= 1;
      continue;
    }
    if (c >= 160) return text.slice(start, stop).replace(TRAILING_WS_RE, "");
    break;
  }
  return text.slice(start, stop);
}

export function searchResult(text: string, cwd?: string, filesOnly = false): SearchResult | undefined {
  const files = new Map<string, SearchFile>();
  let truncated = false;
  let heading: SearchFile | undefined;
  let cwdBase: string | undefined;
  if (cwd) {
    let end = cwd.length;
    while (end > 0 && cwd.charCodeAt(end - 1) === 47) end -= 1;
    cwdBase = end === cwd.length ? cwd : cwd.slice(0, end);
  }
  const file = (path: string) => {
    let entry = files.get(path);
    if (!entry) files.set(path, (entry = { path, shown: path, open: resolve(path, cwdBase), matches: [] }));
    return entry;
  };
  let pos = 0;
  const len = text.length;
  while (pos <= len) {
    const nl = text.indexOf("\n", pos);
    const lineEnd = nl < 0 ? len : nl;
    const line = trimLineEnd(text, pos, lineEnd);
    pos = nl < 0 ? len + 1 : nl + 1;
    if (!line) {
      heading = undefined;
      continue;
    }
    const c0 = line.charCodeAt(0);
    if (
      line === "--" ||
      (c0 === 70 && (FOUND_FILES.test(line) || FOUND_TOTAL.test(line))) ||
      (c0 === 78 && NONE.test(line))
    ) {
      continue;
    }
    if (c0 === 40 && TRUNCATED.test(line)) {
      truncated = true;
      continue;
    }
    let match: RegExpExecArray | null;
    const hasColon = line.includes(":");
    if (hasColon && (match = LINE_MATCH.exec(line)) && isPath(match[1]!)) {
      file(match[1]!).matches.push({ line: Number(match[2]), text: match[3]!.trim() });
    } else if (hasColon && (match = COUNT.exec(line)) && isPath(match[1]!)) {
      file(match[1]!).count = Number(match[2]);
    } else if (heading && c0 >= 48 && c0 <= 57 && (match = HEADING_MATCH.exec(line))) {
      // A context line (`12-text`) under its heading is not a match.
      if (line.charCodeAt(match[1]!.length) === 58)
        heading.matches.push({ line: Number(match[1]), text: match[2]!.trim() });
    } else if (hasColon && (match = TEXT_MATCH.exec(line))) {
      file(match[1]!).matches.push({ text: match[2]!.trim() });
    } else if (isPath(line) || (filesOnly && NAME.test(line))) {
      heading = file(line);
    } else {
      return undefined;
    }
  }
  if (files.size === 0) return undefined;
  const list = [...files.values()];
  const shared = sharedFolder(list);
  let matches = 0;
  for (let i = 0; i < list.length; i += 1) {
    const entry = list[i]!;
    entry.shown = shared.length > 0 ? entry.path.slice(shared.length) : entry.path;
    matches += entry.count ?? entry.matches.length;
  }
  return { files: list, matches, truncated };
}

/// One path on its own: no white space, and a folder or an extension in it. A path with a space in
/// it leaves the result to the generic body rather than be read as a match's text.
function isPath(text: string): boolean {
  if (!text || ANY_WS_RE.test(text) || DIGITS_ONLY_RE.test(text)) return false;
  return text.includes("/") || SIMPLE_FILE_EXT_RE.test(text);
}

/// The path to open: as given when absolute or from home, else under the session's folder.
function resolve(path: string, cwdBase: string | undefined): string {
  const c0 = path.charCodeAt(0);
  if (c0 === 47 || c0 === 126 || cwdBase === undefined) return path;
  const rel = c0 === 46 && path.charCodeAt(1) === 47 ? path.slice(2) : path;
  return `${cwdBase}/${rel}`;
}

/// The folder a call ran in, when its input says (Codex's `cwd`).
function inputCwd(tool: Tool): string | undefined {
  try {
    const input: unknown = tool.inputSummary ? JSON.parse(tool.inputSummary) : undefined;
    const cwd = input && typeof input === "object" ? (input as Record<string, unknown>).cwd : undefined;
    return typeof cwd === "string" && cwd.startsWith("/") ? cwd : undefined;
  } catch {
    return undefined;
  }
}

/// The line a read asked to start at: Claude's `offset`, or Codex's `sed -n A,Bp` range.
function startOf(tool: Tool, command: string | undefined): number {
  const sed = (command ?? tool.inputSummary ?? "").match(SED_RANGE);
  if (sed) return Number(sed[1]);
  try {
    const input: unknown = tool.inputSummary ? JSON.parse(tool.inputSummary) : undefined;
    const offset = input && typeof input === "object" ? (input as Record<string, unknown>).offset : undefined;
    return typeof offset === "number" && offset > 0 ? Math.floor(offset) : 1;
  } catch {
    return 1;
  }
}

/// The folder every path starts with, through its last `/` ("" when they share none): a result's
/// paths drop it, so `/home/me/app/src/a.ts` and `…/src/b.ts` read `a.ts` and `b.ts`.
function sharedFolder(files: readonly SearchFile[]): string {
  if (files.length === 0) return "";
  const first = files[0]!.path;
  let end = first.length;
  for (let i = 1; i < files.length && end > 0; i += 1) {
    const path = files[i]!.path;
    const limit = Math.min(end, path.length);
    let j = 0;
    while (j < limit && first.charCodeAt(j) === path.charCodeAt(j)) j += 1;
    end = j;
  }
  if (end === 0) return "";
  const slash = first.lastIndexOf("/", end - 1);
  return slash >= 0 ? first.slice(0, slash + 1) : "";
}

/// What Find reads of a card: a read's lines (its numbers are a gutter it skips); a search's paths as
/// shown, each followed by its matching lines' text. The file name over a read and the counts over a
/// search are labels it skips.
export function fileCardText(card: FileCard): string {
  if (card.kind === "read") return card.read.code;
  const out: string[] = [];
  const files = card.result.files;
  for (let i = 0; i < files.length; i += 1) {
    const entry = files[i]!;
    out.push(entry.shown);
    for (let j = 0; j < entry.matches.length; j += 1) out.push(entry.matches[j]!.text);
  }
  return out.join("\n");
}
