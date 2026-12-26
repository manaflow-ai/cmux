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
const FILE_PATH_KEY_RE = /"file_path"\s*:/;
/// `sed -n 120,160p file`, as Codex reads a range.
const SED_RANGE = /\bsed\s+-n\s+['"]?(\d+)(?:,(\d+))?p/;

type KeptFileCard = Pick<Tool, "status" | "title" | "kind" | "command" | "inputSummary" | "locations" | "diffs"> & {
  text: string;
  cwd: string | undefined;
  card: FileCard | undefined;
};
const fileCardCache = new WeakMap<Tool, KeptFileCard>();

function isBlank(text: string): boolean {
  for (let i = 0; i < text.length; i += 1) {
    const c = text.charCodeAt(i);
    if (c === 32 || c === 9 || c === 10 || c === 13 || c === 11 || c === 12) continue;
    if (c >= 160 && ANY_WS_RE.test(text[i]!)) continue;
    return false;
  }
  return true;
}

/// The card a finished call's result draws as, or undefined to draw the generic body. `text` is the
/// result as the row shows it (toolResult.ts); `cwd` resolves the relative paths a search prints.
export function fileCard(tool: Tool, text: string | undefined, cwd?: string): FileCard | undefined {
  if (tool.status !== "completed" || !text || isBlank(text)) return undefined;
  const kept = fileCardCache.get(tool);
  if (
    kept &&
    kept.text === text &&
    kept.cwd === cwd &&
    kept.status === tool.status &&
    kept.title === tool.title &&
    kept.kind === tool.kind &&
    kept.command === tool.command &&
    kept.inputSummary === tool.inputSummary &&
    kept.locations === tool.locations &&
    kept.diffs === tool.diffs
  ) {
    return kept.card;
  }
  const card = readFileCard(tool, text, cwd);
  fileCardCache.set(tool, {
    text,
    cwd,
    status: tool.status,
    title: tool.title,
    kind: tool.kind,
    command: tool.command,
    inputSummary: tool.inputSummary,
    locations: tool.locations,
    diffs: tool.diffs,
    card,
  });
  return card;
}

function readFileCard(tool: Tool, text: string, cwd?: string): FileCard | undefined {
  const call = canonicalCall(tool);
  if (!call) return undefined;
  if (call.tool === "read") {
    const summary = tool.inputSummary;
    const tabs = Boolean(summary && summary.includes('"file_path"') && FILE_PATH_KEY_RE.test(summary));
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

function parseAsciiUint(str: string, start: number, end: number): number {
  const digits = end - start;
  if (digits > 15) return Number(str.slice(start, end));
  let n = 0;
  for (let i = start; i < end; i += 1) n = n * 10 + (str.charCodeAt(i) - 48);
  return n;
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
    let p = pos;
    let nonAsciiLead = false;
    while (p < lineEnd) {
      const c = trimmed.charCodeAt(p);
      if (c === 32 || c === 9 || c === 13 || c === 11 || c === 12) {
        p += 1;
      } else {
        if (c >= 160) nonAsciiLead = true;
        break;
      }
    }
    let matched = false;
    let num = 0;
    let bodyStart = 0;
    let fallbackBody: string | undefined;
    if (nonAsciiLead) {
      const line = trimmed.slice(pos, lineEnd);
      let match: RegExpExecArray | null = null;
      if (hasArrow && line.includes("→")) match = NUMBERED.exec(line);
      if (!match && hasTab && line.includes("\t")) match = TAB_NUMBERED.exec(line);
      if (match) {
        matched = true;
        num = Number(match[1]);
        fallbackBody = match[2]!;
      }
    } else {
      const digitStart = p;
      while (p < lineEnd) {
        const c = trimmed.charCodeAt(p);
        if (c >= 48 && c <= 57) p += 1;
        else break;
      }
      if (p > digitStart && p < lineEnd) {
        const sep = trimmed.charCodeAt(p);
        if ((hasArrow && sep === 8594) /* → */ || (hasTab && sep === 9) /* \t */) {
          matched = true;
          num = parseAsciiUint(trimmed, digitStart, p);
          bodyStart = p + 1;
        }
      }
    }
    if (matched) {
      counted += 1;
      if (allConsecutive) {
        if (lineCount === 0) startNum = num;
        else if (num !== startNum + lineCount) allConsecutive = false;
        if (allConsecutive)
          codeLines.push(fallbackBody !== undefined ? fallbackBody : trimmed.slice(bodyStart, lineEnd));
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
/// A file name without an extension or folder, as a Glob prints one at the root.
const NAME = /^[\w.-]+$/;
const ANY_WS_RE = /\s/;

function trimLineEndIndex(text: string, start: number, end: number): number {
  let stop = end;
  while (stop > start) {
    const c = text.charCodeAt(stop - 1);
    if (c === 32 || c === 9 || c === 13 || c === 11 || c === 12) {
      stop -= 1;
      continue;
    }
    if (c >= 160 && ANY_WS_RE.test(text[stop - 1]!)) {
      stop -= 1;
      continue;
    }
    break;
  }
  return stop;
}

function trimSpan(text: string, start: number, end: number): string {
  let a = start;
  let b = end;
  while (a < b) {
    const c = text.charCodeAt(a);
    if (c === 32 || c === 9 || c === 13 || c === 11 || c === 12) a += 1;
    else if (c >= 160) return text.slice(a, b).trim();
    else break;
  }
  while (b > a) {
    const c = text.charCodeAt(b - 1);
    if (c === 32 || c === 9 || c === 13 || c === 11 || c === 12) b -= 1;
    else if (c >= 160) return text.slice(a, b).trim();
    else break;
  }
  return text.slice(a, b);
}

function isAsciiAlnum(c: number): boolean {
  return (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122);
}

/// Exact zero-regex equivalent of `isPath(str.slice(start, end))`:
/// no whitespace, not all ASCII digits, and either contains `/` or matches `^[^\s/]+\.[A-Za-z0-9]{1,12}$`.
function isPathSpan(str: string, start: number, end: number): boolean {
  if (start >= end) return false;
  let hasSlash = false;
  let allDigits = true;
  let lastDot = -1;
  for (let i = start; i < end; i += 1) {
    const c = str.charCodeAt(i);
    if (c <= 32) {
      if (c === 32 || c === 9 || c === 10 || c === 13 || c === 11 || c === 12) return false;
      allDigits = false;
    } else if (c >= 160) {
      if (ANY_WS_RE.test(str[i]!)) return false;
      allDigits = false;
    } else {
      if (c === 47 /* / */) hasSlash = true;
      else if (c === 46 /* . */) lastDot = i;
      if (c < 48 || c > 57) allDigits = false;
    }
  }
  if (allDigits) return false;
  if (hasSlash) return true;
  if (lastDot <= start) return false;
  const extLen = end - lastDot - 1;
  if (extLen < 1 || extLen > 12) return false;
  for (let i = lastDot + 1; i < end; i += 1) {
    if (!isAsciiAlnum(str.charCodeAt(i))) return false;
  }
  return true;
}

/// Exact zero-regex equivalent of `TEXT_MATCH = /^([^:\s]+\.[A-Za-z0-9]{1,12}):(.*)$/` on `[start, firstColon)`.
function isTextMatchPrefix(text: string, start: number, firstColon: number): boolean {
  if (firstColon - start < 3) return false;
  let lastDot = -1;
  for (let i = start; i < firstColon; i += 1) {
    const c = text.charCodeAt(i);
    if (c <= 32) {
      if (c === 32 || c === 9 || c === 10 || c === 13 || c === 11 || c === 12) return false;
    } else if (c >= 160 && ANY_WS_RE.test(text[i]!)) {
      return false;
    } else if (c === 46 /* . */) {
      lastDot = i;
    }
  }
  if (lastDot <= start) return false;
  const extLen = firstColon - lastDot - 1;
  if (extLen < 1 || extLen > 12) return false;
  for (let i = lastDot + 1; i < firstColon; i += 1) {
    if (!isAsciiAlnum(text.charCodeAt(i))) return false;
  }
  return true;
}

function allDigitsSpan(str: string, start: number, end: number): boolean {
  if (start >= end) return false;
  for (let i = start; i < end; i += 1) {
    const c = str.charCodeAt(i);
    if (c < 48 || c > 57) return false;
  }
  return true;
}

/// A search's files and matches, or undefined when any line is neither a match, a path nor a summary
/// line it knows, or names no file. `filesOnly` (a Glob or a listing, which print only paths) also
/// takes a bare name with no extension (`LICENSE`, `Makefile`).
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
  let lastPath = "";
  let lastEntry: SearchFile | undefined;
  let lastPathHasColon = false;
  const file = (path: string) => {
    if (lastEntry !== undefined && path === lastPath) return lastEntry;
    let entry = files.get(path);
    if (!entry) files.set(path, (entry = { path, shown: path, open: resolve(path, cwdBase), matches: [] }));
    lastPath = path;
    lastEntry = entry;
    lastPathHasColon = path.includes(":");
    return entry;
  };
  let pos = 0;
  const len = text.length;
  while (pos <= len) {
    const nl = text.indexOf("\n", pos);
    const rawEnd = nl < 0 ? len : nl;
    const lineStart = pos;
    const lineEnd = trimLineEndIndex(text, lineStart, rawEnd);
    pos = nl < 0 ? len + 1 : nl + 1;
    const lineLen = lineEnd - lineStart;
    if (lineLen === 0) {
      heading = undefined;
      continue;
    }
    const c0 = text.charCodeAt(lineStart);
    if (lineLen === 2 && c0 === 45 && text.charCodeAt(lineStart + 1) === 45) continue;
    if (c0 === 70 /* F */) {
      const line = text.slice(lineStart, lineEnd);
      if (FOUND_FILES.test(line) || FOUND_TOTAL.test(line)) continue;
    } else if (c0 === 78 /* N */) {
      const line = text.slice(lineStart, lineEnd);
      if (NONE.test(line)) continue;
    } else if (c0 === 40 /* ( */) {
      const line = text.slice(lineStart, lineEnd);
      if (TRUNCATED.test(line)) {
        truncated = true;
        continue;
      }
    }
    // Fast path for consecutive `path:line:text` matches from the same file (zero path slice & zero Map lookup).
    if (
      lastEntry !== undefined &&
      !lastPathHasColon &&
      lineLen > lastPath.length + 2 &&
      text.charCodeAt(lineStart + lastPath.length) === 58 /* : */ &&
      text.startsWith(lastPath, lineStart)
    ) {
      const dStart = lineStart + lastPath.length + 1;
      let p = dStart;
      while (p < lineEnd) {
        const d = text.charCodeAt(p);
        if (d >= 48 && d <= 57) p += 1;
        else break;
      }
      if (p > dStart && p < lineEnd && text.charCodeAt(p) === 58 /* : */) {
        lastEntry.matches.push({
          line: parseAsciiUint(text, dStart, p),
          text: trimSpan(text, p + 1, lineEnd),
        });
        continue;
      }
    }
    const rawColon = text.indexOf(":", lineStart);
    const firstColon = rawColon >= 0 && rawColon < lineEnd ? rawColon : -1;
    if (firstColon >= 0) {
      // 1. LINE_MATCH = /^(.+?):(\d+):(.*)$/ (leftmost `:digits:`) && isPath(path)
      let c1 = firstColon === lineStart ? text.indexOf(":", lineStart + 1) : firstColon;
      let lineMatchColon1 = -1;
      let lineMatchColon2 = -1;
      while (c1 > lineStart && c1 < lineEnd) {
        let p = c1 + 1;
        while (p < lineEnd) {
          const d = text.charCodeAt(p);
          if (d >= 48 && d <= 57) p += 1;
          else break;
        }
        if (p > c1 + 1 && p < lineEnd && text.charCodeAt(p) === 58 /* : */) {
          lineMatchColon1 = c1;
          lineMatchColon2 = p;
          break;
        }
        c1 = text.indexOf(":", c1 + 1);
      }
      if (lineMatchColon1 > lineStart && isPathSpan(text, lineStart, lineMatchColon1)) {
        file(text.slice(lineStart, lineMatchColon1)).matches.push({
          line: parseAsciiUint(text, lineMatchColon1 + 1, lineMatchColon2),
          text: trimSpan(text, lineMatchColon2 + 1, lineEnd),
        });
        continue;
      }
      // 2. COUNT = /^(.+?):(\d+)$/ && isPath(path)
      const lastColon = text.lastIndexOf(":", lineEnd - 1);
      if (
        lastColon > lineStart &&
        allDigitsSpan(text, lastColon + 1, lineEnd) &&
        isPathSpan(text, lineStart, lastColon)
      ) {
        file(text.slice(lineStart, lastColon)).count = parseAsciiUint(text, lastColon + 1, lineEnd);
        continue;
      }
    }
    // 3. HEADING_MATCH = /^(\d+)[:-](.*)$/ (works with or without `:`, e.g. context line `12-text`)
    if (heading && c0 >= 48 && c0 <= 57) {
      let p = lineStart + 1;
      while (p < lineEnd) {
        const d = text.charCodeAt(p);
        if (d >= 48 && d <= 57) p += 1;
        else break;
      }
      if (p < lineEnd) {
        const sep = text.charCodeAt(p);
        if (sep === 58 /* : */) {
          heading.matches.push({ line: parseAsciiUint(text, lineStart, p), text: trimSpan(text, p + 1, lineEnd) });
          continue;
        }
        if (sep === 45 /* - */) {
          // A context line (`12-text`) under its heading is not a match.
          continue;
        }
      }
    }
    // 4. TEXT_MATCH = /^([^:\s]+\.[A-Za-z0-9]{1,12}):(.*)$/
    if (firstColon >= lineStart + 3 && isTextMatchPrefix(text, lineStart, firstColon)) {
      file(text.slice(lineStart, firstColon)).matches.push({ text: trimSpan(text, firstColon + 1, lineEnd) });
      continue;
    }
    // 5. Bare path or filesOnly name
    if (isPathSpan(text, lineStart, lineEnd)) {
      heading = file(text.slice(lineStart, lineEnd));
    } else if (filesOnly) {
      const line = text.slice(lineStart, lineEnd);
      if (NAME.test(line)) heading = file(line);
      else return undefined;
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

/// The path to open: as given when absolute or from home, else under the session's folder.
function resolve(path: string, cwdBase: string | undefined): string {
  const c0 = path.charCodeAt(0);
  if (c0 === 47 || c0 === 126 || cwdBase === undefined) return path;
  const rel = c0 === 46 && path.charCodeAt(1) === 47 ? path.slice(2) : path;
  return `${cwdBase}/${rel}`;
}

function parseJsonObjectWithKey(summary: string | undefined, key: string): Record<string, unknown> | undefined {
  if (!summary) return undefined;
  if (!summary.includes(key) && !summary.includes("\\u")) return undefined;
  let i = 0;
  const len = summary.length;
  while (i < len) {
    const c = summary.charCodeAt(i);
    if (c !== 32 && c !== 9 && c !== 10 && c !== 13) break;
    i += 1;
  }
  if (i >= len || summary.charCodeAt(i) !== 123 /* { */) return undefined;
  try {
    const input: unknown = JSON.parse(summary);
    return input && typeof input === "object" ? (input as Record<string, unknown>) : undefined;
  } catch {
    return undefined;
  }
}

/// The folder a call ran in, when its input says (Codex's `cwd`).
function inputCwd(tool: Tool): string | undefined {
  const input = parseJsonObjectWithKey(tool.inputSummary, "cwd");
  const cwd = input?.cwd;
  return typeof cwd === "string" && cwd.startsWith("/") ? cwd : undefined;
}

/// The line a read asked to start at: Claude's `offset`, or Codex's `sed -n A,Bp` range.
function startOf(tool: Tool, command: string | undefined): number {
  const sedText = command ?? tool.inputSummary ?? "";
  if (sedText.includes("sed")) {
    const sed = SED_RANGE.exec(sedText);
    if (sed) return Number(sed[1]);
  }
  const input = parseJsonObjectWithKey(tool.inputSummary, "offset");
  const offset = input?.offset;
  return typeof offset === "number" && offset > 0 ? Math.floor(offset) : 1;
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
