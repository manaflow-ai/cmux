// Completed recorded writes only: never read paths, execute commands, or rebuild edit hunks.
import { pathKey, toolCanonical, type AcpmuxActivity } from "../model";
import type { Artifact } from "./artifactPreview";

type Tool = NonNullable<AcpmuxActivity["tool"]>;
const cache = new WeakMap<Tool, Artifact[]>();
const HTML_FILE = /\.html?$/i;
const WRITE = /^(?:write|write_file|writefile|create_file)(?:[\s:]|$)/i;
// Older logs did not mark replacement-only diffs as fragments. These calls describe edits, and
// Claude Code's Edit/MultiEdit diff is its replacement strings, not the file. Gemini's replace and
// OpenCode's edit send the whole old and new file in the same calls, so an edit-named diff opens
// only once it is shown to be the file (`completeEditDiff`), as a whole ACP diff (apply_patch) does.
const PARTIAL_EDIT = /^(?:edit|multiedit|replace|replace_in_file|edit_file)(?:[\s:]|$)/i;
// A whole HTML document: it starts with its doctype, or opens <html> and ends closing it.
const wholeDocument = (text: string) =>
  /^\s*<!doctype\s+html\b/i.test(text) || (/^\s*<html\b/i.test(text) && /<\/html\s*>\s*$/i.test(text));
const NEW_TEXT_KEYS = ["new_string", "newString", "new_str", "newText", "replacement"] as const;

type RecordedInput = Record<string, unknown>;
type Diff = NonNullable<Tool["diffs"]>[number];
type PathIndex = {
  canonicalByRawPath: Map<string, string>;
  diffCanonicalKeys: Set<string>;
};
// `named`: the call's recorded changes name at least one file, so they alone decide which diffs open.
type AddedProvenance = { named: boolean; rawPaths: Set<string>; canonicalKeys: Set<string> };

/// One spelling for a recorded path: no `.` segments, no repeated slashes, `..` folded where it can be.
/// It never resolves against a directory, so a relative and an absolute spelling stay apart.
function normalizePath(path: string): string {
  const absolute = path.startsWith("/");
  const parts: string[] = [];
  for (const part of path.split("/")) {
    if (!part || part === ".") continue;
    if (part === ".." && parts.length && parts[parts.length - 1] !== "..") parts.pop();
    else if (part !== ".." || !absolute) parts.push(part);
  }
  const joined = parts.join("/");
  return absolute ? `/${joined}` : joined || path;
}

function inputRecord(summary: string | undefined): RecordedInput | undefined {
  if (!summary) return undefined;
  try {
    const parsed: unknown = JSON.parse(summary);
    return parsed && typeof parsed === "object" && !Array.isArray(parsed) ? (parsed as RecordedInput) : undefined;
  } catch {
    // Malformed or truncated input cannot supply provenance or a document.
    return undefined;
  }
}

function pathIndex(tool: Tool, diffs: readonly Diff[]): PathIndex {
  const canonicalByRawPath = new Map<string, string>();
  const diffCanonicalKeys = new Set<string>();
  // Keyed by both the raw and the normalized spelling, so another spelling of the same path finds it.
  const note = (path: string, canonical: string) => {
    if (!canonicalByRawPath.has(path)) canonicalByRawPath.set(path, canonical);
    const normal = normalizePath(path);
    if (!canonicalByRawPath.has(normal)) canonicalByRawPath.set(normal, canonical);
  };
  for (const diff of diffs) {
    if (diff.canonical === undefined) continue;
    diffCanonicalKeys.add(diff.canonical);
    note(diff.path, diff.canonical);
  }
  for (const location of tool.locations ?? []) {
    if (HTML_FILE.test(location.path) && location.canonical !== undefined) note(location.path, location.canonical);
  }
  const input = tool.inputPath;
  if (input && HTML_FILE.test(input.path)) note(input.path, input.canonical);
  return { canonicalByRawPath, diffCanonicalKeys };
}

const isRecord = (value: unknown): value is Record<string, unknown> =>
  !!value && typeof value === "object" && !Array.isArray(value);

/// Whether one recorded Codex change is a whole add. The normalized list form carries its counts
/// (`{ path, type: "add", additions, deletions: 0 }`); Codex's own path-keyed map carries the file
/// change itself, tagged (`{ type: "add", content }`) or externally tagged (`{ add: { content } }`),
/// whose add is the whole file.
function wholeAdd(change: Record<string, unknown>, listed: boolean): boolean {
  if (!listed && isRecord(change.add) && Object.keys(change).length === 1) return true;
  if (change.type !== "add") return false;
  const { additions, deletions } = change;
  if (!listed && additions === undefined && deletions === undefined) return true;
  return Number.isInteger(additions) && (additions as number) >= 0 && deletions === 0;
}

function addedProvenance(input: RecordedInput, index: PathIndex): AddedProvenance {
  const rawPaths = new Set<string>();
  const canonicalKeys = new Set<string>();
  const changes = input.changes;
  const entries: Array<[unknown, unknown, boolean]> = Array.isArray(changes)
    ? changes.map((change) => [isRecord(change) ? change.path : undefined, change, true])
    : isRecord(changes)
      ? Object.entries(changes).map(([path, change]) => [path, change, false])
      : [];
  let named = false;
  for (const [path, value, listed] of entries) {
    if (typeof path !== "string" || !path || !isRecord(value)) continue;
    named = true;
    if (!HTML_FILE.test(path) || !wholeAdd(value, listed)) continue;
    rawPaths.add(path);
    rawPaths.add(normalizePath(path));
    const canonical = index.canonicalByRawPath.get(path) ?? index.canonicalByRawPath.get(normalizePath(path));
    if (canonical !== undefined) canonicalKeys.add(canonical);
    else if (index.diffCanonicalKeys.has(path)) canonicalKeys.add(path);
  }
  return { named, rawPaths, canonicalKeys };
}

function isCompleteAddedDiff(diff: Diff, provenance: AddedProvenance): boolean {
  if (diff.oldText != null || diff.fragment || diff.fromInput) return false;
  return (
    provenance.rawPaths.has(diff.path) ||
    provenance.rawPaths.has(normalizePath(diff.path)) ||
    (diff.canonical !== undefined && provenance.canonicalKeys.has(diff.canonical))
  );
}

/// The replacement texts an edit call's input records (Claude Code `new_string`, MultiEdit `edits`,
/// OpenCode `newString`, Gemini `new_string`), when it records any.
function replacementTexts(input: RecordedInput | undefined): Set<string> | undefined {
  if (!input) return undefined;
  const texts = new Set<string>();
  const read = (record: Record<string, unknown>) => {
    for (const key of NEW_TEXT_KEYS) if (typeof record[key] === "string") texts.add(record[key] as string);
  };
  read(input);
  if (Array.isArray(input.edits))
    for (const edit of input.edits)
      if (edit && typeof edit === "object" && !Array.isArray(edit)) read(edit as Record<string, unknown>);
  return texts.size ? texts : undefined;
}

/// Whether an edit-named call's unmarked diff is the whole file rather than its replacement: it is
/// not one of the replacements the input records, and either the input records some (so the agent
/// sent the file beside them) or its new text is a whole HTML document. A legacy snippet with no
/// input, or one equal to its input's replacement, never opens.
function completeEditDiff(diff: Diff, replacements: Set<string> | undefined): boolean {
  if (diff.fragment || diff.fromInput) return false;
  if (replacements?.has(diff.newText)) return false;
  return replacements !== undefined || wholeDocument(diff.newText);
}

export function toolArtifacts(tool: Tool): Artifact[] {
  if (tool.status !== "completed" || (tool.kind !== "edit" && tool.kind !== "fileChange")) return [];
  const previous = cache.get(tool);
  if (previous) return previous;
  const found: Artifact[] = [];
  const seen = new Set<string>();
  const input = inputRecord(tool.inputSummary);
  const partialEdit = PARTIAL_EDIT.test(tool.title);
  const diffs = (tool.diffs ?? []).filter((diff) => HTML_FILE.test(diff.path));
  const index = pathIndex(tool, diffs);
  const provenance = partialEdit && input ? addedProvenance(input, index) : undefined;
  // One file, one Open: a spelling with a recorded canonical path anywhere in the call takes it,
  // and every other spelling is normalized first.
  const add = (file: { path: string; canonical?: string }, code: string) => {
    const normal = normalizePath(file.path);
    const path =
      pathKey(file) === file.path
        ? (index.canonicalByRawPath.get(file.path) ?? index.canonicalByRawPath.get(normal) ?? normal)
        : pathKey(file);
    if (!HTML_FILE.test(file.path) || !code.trim() || seen.has(path)) return;
    seen.add(path);
    found.push({ kind: "html", lang: "html", code, path });
  };
  const replacements = partialEdit ? replacementTexts(input) : undefined;
  for (const diff of diffs) {
    const wholeDiff = !diff.fragment || (diff.fromInput && diff.oldText == null);
    const completeAddedDiff = provenance ? isCompleteAddedDiff(diff, provenance) : false;
    // Recorded changes that name files decide on their own: an update or an unnamed path never opens.
    const completeEdit = partialEdit && !provenance?.named && completeEditDiff(diff, replacements);
    if ((!partialEdit && wholeDiff) || completeAddedDiff || completeEdit) add(diff, diff.newText);
  }

  // Claude/pi/OpenCode/Gemini whole-file writes may carry their contents only in rawInput, each
  // naming the file its own way (toolPaths.ts). Even when their diff is marked unknown-old/fragment,
  // the completed Write still records the whole new file. Other tools' content fields, shell
  // redirections and patches are never treated this way.
  if (WRITE.test(tool.title) && input) {
    const path = input.file_path ?? input.filePath ?? input.absolute_path ?? input.path;
    if (typeof path === "string" && typeof input.content === "string")
      add({ path, canonical: toolCanonical(tool, path) }, input.content);
  }
  // mergeToolItem allocates a new tool for each update; completion and late content cannot
  // reuse an earlier result. Only completed tools enter this weak cache.
  cache.set(tool, found);
  return found;
}
