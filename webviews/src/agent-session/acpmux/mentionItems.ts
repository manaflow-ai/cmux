import { intl } from "../../ui/intl";
// What the composer's @ picker lists (MentionMenu.tsx), as Codex's @ does: the plugins (computer use,
// browser use), another installed harness to ask, installed extensions' own items
// (`cmux.composer.mention/1`, composer/extensionMentions.ts; first when the word names their prefix,
// `@pr`), then folders and files of the chat's folder once the word is specific. No chats (Lucas
// 2026-11-21): a chat is found in the sidebar and All chats. Files come from the host's search
// (`file.search`, fileSearchModel.ts) with its ranking and matched letters; folders are matched here
// as the path picker's fuzzy filter ranks a name (viewer-empty/fuzzy.ts).
import { fuzzyScore } from "../../viewer-empty/fuzzy";
import { matchRuns, type FileMatch, type Run } from "./fileSearchModel";
import { mentionText } from "./mentionMenuModel";
import type { AcpmuxSnapshot } from "./model";
import { isModelRouterKind } from "./routerKinds";
import { TOOL_MENTIONS, toolMentionsFor, toolMentionsIn, type ToolMention, type ToolMentionId } from "./toolMentions";

/// The built-in tools' words (`@computer-use`, `@browser-use`) are theirs alone: a harness with the same id
/// is never a guest row nor a guest @ (its pick would write the tool's token and lose the tool's note).
const TOOL_IDS = new Set<string>(TOOL_MENTIONS.map((tool) => tool.id));
import type { ExtensionMention } from "./composer/extensionMentions";
import { withoutAnnotationsBlock } from "./annotations/annotationModel";

export type MentionItem =
  | { kind: "harness"; key: string; harnessId: string; family?: string; name: Run[] }
  /** A built-in tool (toolMentions.ts), named from the pane's table (`toolName`). */
  | { kind: "tool"; key: string; toolId: ToolMentionId; icon: string; name: Run[] }
  | { kind: "folder" | "file"; key: string; path: string; name: Run[]; dir: Run[] }
  | { kind: "extension"; key: string; mention: ExtensionMention; name: Run[] };

/// How many extension items the picker lists.
export const MENTION_EXTENSION_ITEMS = 6;

/// How many folders the picker lists ahead of the files.
export const MENTION_FOLDERS = 3;
const RECENT_MENTION_PATHS_KEY = "cmux.acpmux.recentMentionPaths";
const RECENT_MENTION_PATHS_LIMIT = 12;
export const MAX_RECENT_MENTION_SCOPES = 64;

/// A file or folder picked from the @ menu, kept for the next bare `@` in the same project.
export type RecentMention = { kind: "file" | "folder"; path: string };

/// Recent paths are local UI memory, never sent to the host. They are kept per project folder on
/// its host (`scope`): a relative path means nothing in another folder or on another machine.
function recentKey(scope: string): string {
  return `${RECENT_MENTION_PATHS_KEY}:${scope}`;
}

/// The project a chat's recent picks belong to: its host and folder. Undefined: none are kept.
export function recentMentionScope(cwd: string | undefined, host: string | undefined): string | undefined {
  return cwd ? JSON.stringify([host ?? "local", cwd]) : undefined;
}

const recentMentionCache = new Map<string, { raw: string | null; list: readonly RecentMention[] }>();

function cacheRecentMentions(scope: string, raw: string | null, list: readonly RecentMention[]): void {
  recentMentionCache.delete(scope);
  recentMentionCache.set(scope, { raw, list });
  while (recentMentionCache.size > MAX_RECENT_MENTION_SCOPES) {
    const oldest = recentMentionCache.keys().next().value;
    if (oldest === undefined) break;
    recentMentionCache.delete(oldest);
  }
}

/// Tests only: current bounded recent-mentions cache size.
export const recentMentionCacheSizeForTests = (): number => recentMentionCache.size;

/// Tests only: clear recent-mentions memoization cache.
export const resetRecentMentionCacheForTests = (): void => {
  recentMentionCache.clear();
};

export function loadRecentMentionPaths(scope: string | undefined): RecentMention[] {
  if (!scope) return [];
  try {
    const raw = localStorage.getItem(recentKey(scope));
    const cached = recentMentionCache.get(scope);
    if (cached && cached.raw === raw) {
      recentMentionCache.delete(scope);
      recentMentionCache.set(scope, cached);
      return cached.list.slice();
    }
    const value: unknown = raw ? JSON.parse(raw) : [];
    const list = Array.isArray(value)
      ? value
          .filter(
            (entry): entry is RecentMention =>
              typeof entry === "object" &&
              entry !== null &&
              (entry.kind === "file" || entry.kind === "folder") &&
              typeof entry.path === "string" &&
              entry.path.length > 0,
          )
          .slice(0, RECENT_MENTION_PATHS_LIMIT)
      : [];
    cacheRecentMentions(scope, raw, list);
    return list.slice();
  } catch {
    return [];
  }
}

export function rememberMentionPath(scope: string | undefined, item: MentionItem): void {
  if (!scope || item.kind === "harness" || item.kind === "tool" || item.kind === "extension") return;
  const picked: RecentMention = { kind: item.kind, path: item.path };
  const existing = loadRecentMentionPaths(scope);
  if (existing[0]?.kind === picked.kind && existing[0]?.path === picked.path) return;
  const next = [picked, ...existing.filter((entry) => entry.kind !== picked.kind || entry.path !== picked.path)].slice(
    0,
    RECENT_MENTION_PATHS_LIMIT,
  );
  const serialized = JSON.stringify(next);
  try {
    const key = recentKey(scope);
    if (localStorage.getItem(key) !== serialized) localStorage.setItem(key, serialized);
    cacheRecentMentions(scope, serialized, next);
  } catch {}
}

/// `text` lowercased a character at a time, with the string index in `text` of the character each
/// of its units comes from. Some characters lowercase to more units than they take (`İ` is one
/// unit, `i̇` two), so an index into `text.toLowerCase()` is not one into `text`.
function folded(text: string): { text: string; at: number[] } {
  let out = "";
  const at: number[] = [];
  let index = 0;
  for (const char of text) {
    const lower = char.toLowerCase();
    out += lower;
    for (let unit = 0; unit < lower.length; unit++) at.push(index);
    index += char.length;
  }
  return { text: out, at };
}

/// Adds to `out` the string indexes in `text` of the characters that units `start` to `end` of its
/// fold come from, every unit of each, so a row bolds a character outside the BMP (an emoji) whole.
function unfold(text: string, fold: { at: number[] }, start: number, end: number, out: Set<number>) {
  for (let unit = start; unit < end; unit++) {
    const first = fold.at[unit]!;
    out.add(first);
    if (text.codePointAt(first)! > 0xffff) out.add(first + 1);
  }
}

const ascending = (indexes: Set<number>) => [...indexes].sort((a, b) => a - b);

/// The string indexes of `text` that `query` matches, case aside: its first run as written, else
/// its characters in order (greedy, the way the host's file search marks a path). An emoji covers
/// both of its string units, so a row bolds it whole and the letters after it stay where they are.
/// Undefined when it does not match; an empty query matches with none.
function isAsciiString(value: string): boolean {
  for (let i = 0; i < value.length; i += 1) {
    if (value.charCodeAt(i) >= 128) return false;
  }
  return true;
}

export function fuzzyIndices(query: string, text: string): number[] | undefined {
  if (!query) return [];
  if (isAsciiString(query) && isAsciiString(text)) {
    const q = query.toLowerCase();
    const t = text.toLowerCase();
    const at = t.indexOf(q);
    if (at >= 0) {
      const out: number[] = [];
      for (let i = 0; i < q.length; i += 1) out.push(at + i);
      return out;
    }
    const out: number[] = [];
    let from = 0;
    for (let i = 0; i < q.length; i += 1) {
      const index = t.indexOf(q[i]!, from);
      if (index < 0) return undefined;
      out.push(index);
      from = index + 1;
    }
    return out;
  }
  const q = folded(query).text;
  if (!q) return [];
  const t = folded(text);
  const out = new Set<number>();
  const at = t.text.indexOf(q);
  if (at >= 0) {
    unfold(text, t, at, at + q.length, out);
    return ascending(out);
  }
  let from = 0;
  for (const char of q) {
    const index = t.text.indexOf(char, from);
    if (index < 0) return undefined;
    unfold(text, t, index, index + char.length, out);
    from = index + char.length;
  }
  return ascending(out);
}

/// A catalog row that can answer as a read-only guest: an installed agent harness the daemon
/// resolves by name. A folder's own profile is not one yet: the guest path resolves only the
/// global profiles (hq#8327).
export function canBeGuest(entry: AcpmuxSnapshot["catalog"][number]): boolean {
  return (
    Boolean(entry.id) &&
    entry.pickable !== false &&
    (!entry.unavailable || Boolean(entry.probeFailed)) &&
    entry.kind !== "terminal" &&
    entry.kind !== "unknown" &&
    !isModelRouterKind(entry.kind) &&
    entry.folder === undefined
  );
}

function prefixIndexes(length: number): number[] {
  const out: number[] = [];
  for (let i = 0; i < length; i += 1) out.push(i);
  return out;
}

function harnessItems(catalog: readonly AcpmuxSnapshot["catalog"][number][], query: string): MentionItem[] {
  const lower = query.toLowerCase();
  const ranked: { entry: AcpmuxSnapshot["catalog"][number]; score: number; named: boolean; label: string }[] = [];
  for (let i = 0; i < catalog.length; i += 1) {
    const entry = catalog[i]!;
    const idLower = entry.id.toLowerCase();
    if (!canBeGuest(entry) || TOOL_IDS.has(idLower)) continue;
    const label = entry.name?.trim() || entry.id;
    // A harness answers only to its own name's start: "@ini" is a file, never Gemini.
    const named = query ? label.toLowerCase().startsWith(lower) : true;
    const idStarts = query ? idLower.startsWith(lower) : false;
    if (query && !named && !idStarts) continue;
    const score = query ? (idStarts ? 2 : 1) : 0;
    ranked.push({ entry, score, named, label });
  }
  if (ranked.length === 0) return [];
  if (ranked.length > 1) {
    const collator = intl.Collator();
    ranked.sort((a, b) => b.score - a.score || collator.compare(a.entry.id, b.entry.id));
  }
  const limit = Math.min(8, ranked.length);
  const sharedPrefix = query ? prefixIndexes(query.length) : undefined;
  const out: MentionItem[] = [];
  for (let i = 0; i < limit; i += 1) {
    const { entry, named, label } = ranked[i]!;
    out.push({
      kind: "harness",
      key: `harness:${entry.id}`,
      harnessId: entry.id,
      family: entry.family,
      name: textRuns(label, sharedPrefix && named ? sharedPrefix : undefined),
    });
  }
  return out;
}

/// The installed harness a send asks as a read-only guest, and the question it asks: the first
/// `@id` naming one outside code (a fenced block or an inline span is literal text, never a
/// mention). One guest per send: each guest request spends the send's one gesture. Only that
/// token leaves the question, so a file's `@path` and the rest of the text stay as written.
const CODE_SPAN_RE = /(```|~~~)[\s\S]*?(?:\1|$)|`[^`\n]*`/g;
const NON_NEWLINE_RE = /[^\n]/g;
const AT_MENTION_RE = /(^|\s)@([A-Za-z0-9_.:/-]+)(?=\s|$)/g;
const PATH_CHAR_RE = /[./]/;
const EXTENSION_WS_RE = /\s+/g;
const EXTENSION_INLINE_ESCAPE_RE = /[\\`*_[\]~<&]/g;
const EXTENSION_BLOCK_ESCAPE_RE = /^(#{1,6}|[>+-])(?= )/;
const EXTENSION_LIST_ESCAPE_RE = /^(\d+)([.)])(?= )/;

function pathBasenameEquals(path: string, lowerTarget: string): boolean {
  const end = path.endsWith("/") ? path.length - 1 : path.length;
  if (end === 0) return lowerTarget.length === 0;
  const start = path.lastIndexOf("/", end - 1) + 1;
  if (end - start > lowerTarget.length) return false;
  return path.slice(start, end).toLowerCase() === lowerTarget;
}

export function guestMention(
  text: string,
  catalog: readonly AcpmuxSnapshot["catalog"][number][],
): { harnessId: string; question: string } | undefined {
  if (!text.includes("@") || catalog.length === 0) return undefined;
  // Quoted reply text in a response annotations block never names a guest: only the person's words do.
  text = withoutAnnotationsBlock(text);
  if (!text.includes("@")) return undefined;
  const outsideCode =
    text.includes("`") || text.includes("~~~")
      ? text.replace(CODE_SPAN_RE, (code) => code.replace(NON_NEWLINE_RE, " "))
      : text;
  AT_MENTION_RE.lastIndex = 0;
  let match: RegExpExecArray | null;
  while ((match = AT_MENTION_RE.exec(outsideCode)) !== null) {
    const id = match[2]!.toLowerCase();
    if (TOOL_IDS.has(id)) continue;
    const entry = catalog.find((candidate) => candidate.id.toLowerCase() === id && canBeGuest(candidate));
    if (!entry) continue;
    const start = match.index + match[1]!.length;
    const question = `${text.slice(0, start)}${text.slice(start + 1 + match[2]!.length)}`.trim();
    return { harnessId: entry.id, question };
  }
  return undefined;
}

/// `text` as runs marked matched or not, without splitting it at a slash as a path is.
function textRuns(text: string, indexes: readonly number[] = []): Run[] {
  if (!text) return [];
  if (indexes.length === 0) return [{ text, matched: false }];
  const hit = new Set(indexes);
  const out: Run[] = [];
  let runStart = 0;
  let runMatched = hit.has(0);
  for (let index = 1; index < text.length; index += 1) {
    const matched = hit.has(index);
    if (matched !== runMatched) {
      out.push({ text: text.slice(runStart, index), matched: runMatched });
      runStart = index;
      runMatched = matched;
    }
  }
  out.push({ text: text.slice(runStart), matched: runMatched });
  return out;
}

/// The folders of the found files whose own name matches `query`, best first.
function folderItems(files: readonly FileMatch[], query: string): MentionItem[] {
  if (!query) return [];
  const seen = new Set<string>();
  const ranked: { path: string; score: number; order: number }[] = [];
  for (let i = 0; i < files.length; i += 1) {
    const filePath = files[i]!.path;
    let prev = -1;
    for (let slash = filePath.indexOf("/"); slash >= 0; slash = filePath.indexOf("/", slash + 1)) {
      const path = filePath.slice(0, slash);
      const segment = filePath.slice(prev + 1, slash);
      prev = slash;
      if (seen.has(path)) continue;
      seen.add(path);
      const score = fuzzyScore(query, segment);
      if (score !== null) ranked.push({ path, score, order: ranked.length });
    }
  }
  if (ranked.length === 0) return [];
  if (ranked.length > 1) ranked.sort((a, b) => b.score - a.score || a.order - b.order);
  const limit = Math.min(MENTION_FOLDERS, ranked.length);
  const out: MentionItem[] = [];
  for (let i = 0; i < limit; i += 1) {
    const path = ranked[i]!.path;
    const slash = path.lastIndexOf("/");
    const rawIndexes = fuzzyIndices(query, path.slice(slash + 1))!;
    const indexes: number[] = [];
    const shift = slash + 1;
    for (let j = 0; j < rawIndexes.length; j += 1) indexes.push(rawIndexes[j]! + shift);
    out.push({ kind: "folder", key: `folder:${path}`, path, ...matchRuns(path, indexes) });
  }
  return out;
}

/// Whether a typed `@word` lists files (Lucas 2026-11-21, as Codex's @ lists them "only once you get very
/// specific"): it holds a `.` or `/` (`app.ts`, `src/`), or has at least MENTION_FILE_LETTERS letters. A
/// bare `@` or a short word lists the plugins only, and asks the host for no files.
export const MENTION_FILE_LETTERS = 4;
export function mentionWantsFiles(query: string): boolean {
  const text = query.trim();
  return text.length >= MENTION_FILE_LETTERS || PATH_CHAR_RE.test(text);
}

/// Rows for the extension items the daemon matched (in its order), their label's matched letters bold.
function extensionItems(mentions: readonly ExtensionMention[], query: string): MentionItem[] {
  if (mentions.length === 0) return [];
  const colon = query.indexOf(":");
  const word = colon >= 0 ? query.slice(colon + 1) : query;
  const limit = Math.min(MENTION_EXTENSION_ITEMS, mentions.length);
  const out: MentionItem[] = [];
  for (let i = 0; i < limit; i += 1) {
    const mention = mentions[i]!;
    out.push({
      kind: "extension",
      key: `extension:${mention.app}:${mention.prefix}:${mention.id}`,
      mention,
      name: textRuns(mention.label, word ? fuzzyIndices(word, mention.label) : undefined),
    });
  }
  return out;
}

/// The picker's rows for `query`: the plugins and harnesses, then extension items, then folders, then
/// the host's files in its order. A query with a `.` or `/` is a path (`app.ts`, `src/`), so its folders
/// and files come first. Extension items lead when the word names a provider (`extensionFirst`).
export function mentionItems({
  query,
  files,
  recent = [],
  harnesses = [],
  toolName = (tool) => tool.id,
  extension = [],
  extensionFirst = false,
}: {
  query: string;
  files: readonly FileMatch[];
  recent?: readonly RecentMention[];
  harnesses?: readonly AcpmuxSnapshot["catalog"][number][];
  /** A built-in tool's name in the app's language ("Computer use"). */
  toolName?: (tool: ToolMention) => string;
  extension?: readonly ExtensionMention[];
  extensionFirst?: boolean;
}): MentionItem[] {
  const text = query.trim();
  const wantsFiles = mentionWantsFiles(text);
  const harnessRows = text ? harnessItems(harnesses, text) : [];
  // The built-in tools show for a bare @ too (CMUX-682: always offered, set up or not).
  const lowerText = text ? text.toLowerCase() : "";
  const toolPrefix = text ? prefixIndexes(text.length) : undefined;
  const matchedTools = toolMentionsFor(text);
  const toolRows: MentionItem[] = [];
  for (let i = 0; i < matchedTools.length; i += 1) {
    const tool = matchedTools[i]!;
    const label = toolName(tool);
    const named = lowerText.length > 0 && label.toLowerCase().startsWith(lowerText);
    toolRows.push({
      kind: "tool",
      key: `tool:${tool.id}`,
      toolId: tool.id,
      icon: tool.icon,
      name: textRuns(label, named ? toolPrefix : undefined),
    });
  }
  const known = new Set<string>();
  for (let i = 0; i < files.length; i += 1) known.add(files[i]!.path);
  const recentFiles: FileMatch[] = [];
  for (let i = 0; i < recent.length; i += 1) {
    const entry = recent[i]!;
    if (entry.kind !== "file" || known.has(entry.path)) continue;
    if (!text) {
      recentFiles.push({ path: entry.path });
      continue;
    }
    const matches = fuzzyIndices(text, entry.path);
    if (matches !== undefined) recentFiles.push({ path: entry.path, matches });
  }
  // A bare @ leads with recent picks; once there is a query, the host's own results come first.
  const allFiles = recentFiles.length === 0 ? files : text ? [...files, ...recentFiles] : [...recentFiles, ...files];
  const searchedFolders = folderItems(allFiles, text);
  const shownFolders = new Set<string>();
  for (let i = 0; i < searchedFolders.length; i += 1) {
    const item = searchedFolders[i]!;
    if (item.kind === "folder") shownFolders.add(item.path);
  }
  const recentFolders: MentionItem[] = [];
  for (let i = 0; i < recent.length; i += 1) {
    const entry = recent[i]!;
    if (entry.kind !== "folder" || shownFolders.has(entry.path)) continue;
    if (!text) {
      recentFolders.push({
        kind: "folder",
        key: `folder:${entry.path}`,
        path: entry.path,
        ...matchRuns(entry.path, undefined),
      });
      continue;
    }
    const indexes = fuzzyIndices(text, entry.path);
    if (indexes !== undefined) {
      recentFolders.push({
        kind: "folder",
        key: `folder:${entry.path}`,
        path: entry.path,
        ...matchRuns(entry.path, indexes),
      });
    }
  }
  // A short word lists only a file or folder it names exactly (`@go`, a root file `go`): specific
  // enough, while a short word's partial matches would bury the plugins.
  const paths: MentionItem[] = [];
  if (!wantsFiles) {
    if (text) {
      for (let i = 0; i < searchedFolders.length; i += 1) {
        const item = searchedFolders[i]!;
        if (item.kind === "folder" && pathBasenameEquals(item.path, lowerText)) paths.push(item);
      }
      for (let i = 0; i < recentFolders.length; i += 1) {
        const item = recentFolders[i]!;
        if (item.kind === "folder" && pathBasenameEquals(item.path, lowerText)) paths.push(item);
      }
      for (let i = 0; i < allFiles.length; i += 1) {
        const file = allFiles[i]!;
        if (pathBasenameEquals(file.path, lowerText)) {
          paths.push({
            kind: "file",
            key: `file:${file.path}`,
            path: file.path,
            ...matchRuns(file.path, file.matches),
          });
        }
      }
    }
  } else {
    const firstFolders = text ? searchedFolders : recentFolders;
    const secondFolders = text ? recentFolders : searchedFolders;
    for (let i = 0; i < firstFolders.length; i += 1) paths.push(firstFolders[i]!);
    for (let i = 0; i < secondFolders.length; i += 1) paths.push(secondFolders[i]!);
    for (let i = 0; i < allFiles.length; i += 1) {
      const file = allFiles[i]!;
      paths.push({
        kind: "file",
        key: `file:${file.path}`,
        path: file.path,
        ...matchRuns(file.path, file.matches),
      });
    }
  }
  const extensionRows = extensionItems(extension, text);
  if (extensionFirst) return [...extensionRows, ...toolRows, ...harnessRows, ...paths];
  if (PATH_CHAR_RE.test(text)) return [...paths, ...toolRows, ...harnessRows, ...extensionRows];
  // The plugins lead, typed word or not, as Codex's @ lists them first (Lucas 2026-11-21): `@c` is
  // Computer Use before a guest harness; files follow, and a word that names no plugin lists only them.
  return [...toolRows, ...harnessRows, ...extensionRows, ...paths];
}

/// The row Return or Tab picks: the one the person moved to (by key, so it stays put when the
/// files land around it), else the first. While the files for the word are still on their way, the
/// first row that is not an extension's item, unless the word named its provider (`@pr`,
/// `providerAsked`), else the first: a listed row is always chosen, so Return never falls through to
/// send. -1: no rows.
export function mentionSelection(
  items: readonly MentionItem[],
  activeKey: string | undefined,
  pending = false,
  providerAsked = false,
) {
  const chosen = activeKey === undefined ? -1 : items.findIndex((item) => item.key === activeKey);
  if (chosen >= 0) return chosen;
  if (items.length === 0) return -1;
  return pending
    ? Math.max(
        0,
        items.findIndex((item) => item.kind !== "extension" || providerAsked),
      )
    : 0;
}

/// What a pick writes in place of the `@word`: a file's or folder's `@path ` (a folder's with its
/// slash), which the agent CLIs read as a path in the chat's folder; a plugin's or harness's `@name `.
export function mentionInsert(item: MentionItem): { markdown: string; shown: string } {
  if (item.kind === "harness") return mentionText(item.harnessId);
  if (item.kind === "tool") return mentionText(item.toolId);
  // An extension's item writes its own text (a PR's link and title, a ticket), not an `@` path.
  if (item.kind === "extension") {
    const shown = `${item.mention.insert.replace(EXTENSION_WS_RE, " ").trim()} `;
    // Inline marks are escaped as a chat's are; a start that reads as a block (`> `, `- `, `1. `,
    // `# `, `+ `) is escaped too, since the pick can sit at the start of a line.
    const markdown = shown
      .replace(EXTENSION_INLINE_ESCAPE_RE, "\\$&")
      .replace(EXTENSION_BLOCK_ESCAPE_RE, "\\$1")
      .replace(EXTENSION_LIST_ESCAPE_RE, "$1\\$2");
    return { markdown, shown };
  }
  const path = mentionPath(item.path);
  return mentionText(item.kind === "folder" ? `${path}/` : path);
}

/// A root file or folder named like a built-in tool (`computer-use`) goes as `./computer-use`, so the
/// send never reads it as the tool's word: the @ picker and Search Files both write it so.
export function mentionPath(path: string): string {
  // As the send reads it: `computer-use`, `computer-use,notes.md` would name the tool, `computer-use.md` not.
  return toolMentionsIn(`@${path}`).length > 0 ? `./${path}` : path;
}
