// Settings > Customize (Leo, 2026-11-22, ask-931361017e: "it should just be as easy as a click
// toggle"): every customization in one checklist, one click each. This is the pure model the card
// (components/CustomizeChecklist.tsx), the App Store's Customize cmux… card and the gallery draw:
// which rows go in which group, each group's count, and the search over all of them.
//
// Rows come from the schema export the page already loads, never from a list kept here: a new
// `experiments.*` or `labs.*` toggle, and any other toggle the page shows, appears with no edit.
// The Customization Library's entries come from `cmux customize library` (the library card's own
// query), and the verified looks from the examples gallery index (examples/gallery/gallery.json,
// whose looks `cargo test -p cmux-customize --test gallery` installs and removes on every run).
import type { LibraryEntry, LibraryListing, Standup, StandupLine } from "./ops";
import type { SchemaRow } from "./schema";
import { text } from "./strings";
import { intl } from "../../ui/intl";

/** The checklist's groups, in the order they draw. `code` is the unmerged code in this build (Leo,
 * 2026-11-23: "additional yolo mode "merges""): each PR, branch, commit, folder or fork the library
 * holds, one switch each, worded by `cmux customize library standup`. */
export const CHECKLIST_GROUPS = ["code", "experiments", "labs", "library", "looks", "all"] as const;
export type ChecklistGroupId = (typeof CHECKLIST_GROUPS)[number];

/** The Labs switch that is not under `labs.` (Settings > Experimental > Customize From the Window). */
export const LABS_EXTRA_KEYS: ReadonlySet<string> = new Set(["customize.fromTheApp"]);

/** The choice setting whose non-default choices the Looks group lists as switches: a sidebar look
 * (Leo, ask-b9d8846cc2: "having people be able to easily toggle my customieer or whatever would be
 * god"). Switching one on picks it; switching it off puts the setting back to its default. */
export const SIDEBAR_LOOK_KEY = "sidebar.look";

/** The id of a sidebar look's switch: `sidebar.look=rex`. */
export function sidebarLookItemId(value: string): string {
  return `${SIDEBAR_LOOK_KEY}=${value}`;
}

/** The choice a sidebar look switch picks, or null for any other item. */
export function sidebarLookOf(item: Pick<ChecklistItem, "id">): string | null {
  const prefix = `${SIDEBAR_LOOK_KEY}=`;
  return item.id.startsWith(prefix) ? item.id.slice(prefix.length) : null;
}

/** One switch of the checklist. `id` is unique across groups: a setting key, `library:NAME`,
 * `look:ID` or a sidebar look (`sidebar.look=rex`). */
export type ChecklistItem = {
  id: string;
  group: ChecklistGroupId;
  title: string;
  /** The one short line under the title (a row's summary; a look's or entry's words when they fit
   * SHORT_LINE), else empty: a setting row says what it is in one short line, or nothing (Leo,
   * 2026-10-11, rowSummary.test.tsx). */
  help: string;
  /** The longer words (a row's help, a look's tagline), shown on hover and matched by the search. */
  detail: string;
  /** Extra words the search matches (the setting key, a look's folder). */
  terms: string;
  on: boolean;
  /** Why the switch cannot change (a managed key, the page not connected yet), else null. */
  locked: string | null;
  /** A look that is not installed: the click asks cmux to install it instead of switching. */
  installs?: boolean;
};

export type ChecklistGroup = {
  id: ChecklistGroupId;
  items: ChecklistItem[];
  /** Switches on, of every switch in the group (before the search filters). */
  on: number;
  total: number;
};

/** Which of the schema's toggle rows each settings group holds. `shown` says whether the page
 * draws a row in this build (its home category; DEV-only categories only in DEV builds). */
export function toggleRowsByGroup(
  rows: readonly SchemaRow[],
  shown: (row: SchemaRow) => boolean,
): Record<"experiments" | "labs" | "all", SchemaRow[]> {
  const out = { experiments: [] as SchemaRow[], labs: [] as SchemaRow[], all: [] as SchemaRow[] };
  for (const row of rows) {
    if (row.kind !== "toggle" || !shown(row)) continue;
    out[settingGroup(row.key)].push(row);
  }
  return out;
}

/** The group a toggle row's key belongs to. */
export function settingGroup(key: string): "experiments" | "labs" | "all" {
  if (key.startsWith("experiments.")) return "experiments";
  if (key.startsWith("labs.") || LABS_EXTRA_KEYS.has(key)) return "labs";
  return "all";
}

/** The longest line drawn under a title, in characters as a reader counts them (rowSummary.test.tsx). */
export const SHORT_LINE = 60;

const graphemes = intl.Segmenter(undefined, { granularity: "grapheme" });
const CLAUSE_RE = /^(.+?)\s*(?:[:;]|\s[—–-]\s)/u;
const SENTENCE_END_RE = /[.!?。](\s|$)/;
const NON_ALNUM_RE = /[^A-Za-z0-9]/g;
const TRAILING_DASH_RE = /-+$/;
const WHITESPACE_SPLIT_RE = /\s+/;
const TRAILING_COMMA_RE = /,(\s*[}\]])/g;

/** `words` when they fit one short line, else their first sentence when that fits, else the part
 * before its first colon, semicolon or dash when that fits ("A quiet, near-black agent-editor look"
 * of a look's tagline), else empty. The whole words show on hover. */
export function shortLine(words: string): string {
  const trimmed = words.trim();
  if (fits(trimmed)) return trimmed;
  const sentence = firstSentence(trimmed);
  if (fits(sentence)) return sentence;
  const clause = CLAUSE_RE.exec(sentence)?.[1]?.trim() ?? "";
  return clause && fits(clause) ? clause : "";
}

function fits(words: string): boolean {
  const len = words.length;
  if (len === 0) return true;
  let asciiPrintable = true;
  for (let i = 0; i < len; i += 1) {
    const c = words.charCodeAt(i);
    if (c < 0x20 || c > 0x7e) {
      asciiPrintable = false;
      break;
    }
  }
  if (asciiPrintable) return len <= SHORT_LINE;
  let count = 0;
  for (const _ of graphemes.segment(words)) {
    count += 1;
    if (count > SHORT_LINE) return false;
  }
  return true;
}

export function firstSentence(words: string): string {
  const trimmed = words.trim();
  const end = trimmed.search(SENTENCE_END_RE);
  return end < 0 ? trimmed : trimmed.slice(0, end + 1);
}

/** A verified look, as the gallery index and its `cmux-setup.json` name it. */
export type VerifiedLook = {
  /** `manaflow-ai/ember-look`: the setup's id, which names its library entry. */
  id: string;
  name: string;
  tagline: string;
  /** What `cmux setup install` takes: `github.com/manaflow-ai/cmux/examples/looks/ember@feat-cmux-next`. */
  reference: string;
  folder: string;
};

/** The library entry `cmux setup install` makes for a setup id (cmux-customize setup.rs
 * `profile_name`): `setup-` and the id, lower case, every other character a dash, at most 64. */
export function setupEntryName(id: string): string {
  const name = `setup-${id}`.replace(NON_ALNUM_RE, "-").toLowerCase().slice(0, 64);
  return name.replace(TRAILING_DASH_RE, "");
}

/** The settings, library and look items as the checklist draws them. */
export type ChecklistInput = {
  rows: Record<"experiments" | "labs" | "all", SchemaRow[]>;
  value: (key: string) => unknown;
  /** Why a setting cannot change now (SettingRow's rule: managed, not connected, not readable). */
  locked: (key: string) => string | null;
  library: LibraryListing | null;
  /** Why the library cannot change now (a change on its way), else null. */
  libraryLocked: string | null;
  looks: readonly VerifiedLook[];
  /** The `sidebar.look` row when the page shows it: each choice but its default is one switch. */
  sidebarLook?: SchemaRow | null;
  /** The CLI's standup lines, which word the code group's rows; null draws them from the entry. */
  standup?: Standup | null;
};

export function checklistGroups(input: ChecklistInput): ChecklistGroup[] {
  const setting = (group: ChecklistGroupId, row: SchemaRow): ChecklistItem => ({
    id: row.key,
    group,
    title: text(row.title),
    // The row's summary, else its help's first sentence (one line, cut with an ellipsis; all of it on hover).
    help: shortLine(text(row.summary) || text(row.help)),
    detail: text(row.help),
    terms: row.key,
    on: input.value(row.key) === true,
    locked: input.locked(row.key),
  });
  const entries = input.library?.entries ?? [];
  const byName = new Map<string, LibraryEntry>();
  for (let i = 0; i < entries.length; i += 1) {
    const entry = entries[i]!;
    byName.set(entry.name, entry);
  }
  const lookNames: string[] = [];
  const lookEntries = new Set<string>();
  for (let i = 0; i < input.looks.length; i += 1) {
    const name = setupEntryName(input.looks[i]!.id);
    lookNames.push(name);
    lookEntries.add(name);
  }
  const standupLines = input.standup?.lines;
  let said: Map<string, StandupLine> | undefined;
  if (standupLines && standupLines.length > 0) {
    said = new Map();
    for (let i = 0; i < standupLines.length; i += 1) {
      const line = standupLines[i]!;
      said.set(line.name, line);
    }
  }
  const code: ChecklistItem[] = [];
  const library: ChecklistItem[] = [];
  for (let i = 0; i < entries.length; i += 1) {
    const entry = entries[i]!;
    if (lookEntries.has(entry.name)) continue;
    if (entry.code) code.push(codeItem(entry, said?.get(entry.name), input.libraryLocked));
    else library.push(libraryItem(entry, input.libraryLocked));
  }
  const looks = sidebarLookItems(input);
  for (let i = 0; i < input.looks.length; i += 1) {
    const look = input.looks[i]!;
    const entry = byName.get(lookNames[i]!);
    looks.push({
      id: `look:${look.id}`,
      group: "looks",
      title: look.name,
      help: shortLine(look.tagline),
      detail: look.tagline,
      terms: `${look.folder} ${look.id}`,
      on: entry?.on === true,
      locked: entry ? input.libraryLocked : null,
      installs: entry === undefined,
    });
  }
  const experiments: ChecklistItem[] = [];
  for (let i = 0; i < input.rows.experiments.length; i += 1) {
    experiments.push(setting("experiments", input.rows.experiments[i]!));
  }
  const labs: ChecklistItem[] = [];
  for (let i = 0; i < input.rows.labs.length; i += 1) {
    labs.push(setting("labs", input.rows.labs[i]!));
  }
  const all: ChecklistItem[] = [];
  for (let i = 0; i < input.rows.all.length; i += 1) {
    all.push(setting("all", input.rows.all[i]!));
  }
  return [
    counted("code", code),
    counted("experiments", experiments),
    counted("labs", labs),
    counted("library", library),
    counted("looks", looks),
    counted("all", all),
  ];
}

/** The sidebar looks as switches ("Sidebar Look: Rex"), in the schema's choice order. The default
 * (`cmux`) has none: it is what every switch off goes back to. */
function sidebarLookItems(input: ChecklistInput): ChecklistItem[] {
  const row = input.sidebarLook;
  if (!row?.choices) return [];
  const current = input.value(row.key) ?? row.default;
  const locked = input.locked(row.key);
  const rowTitle = text(row.title);
  const rowDetail = text(row.help);
  const rowHelp = shortLine(text(row.summary) || rowDetail);
  const rowKeywords = row.keywords.join(" ");
  const out: ChecklistItem[] = [];
  for (let i = 0; i < row.choices.length; i += 1) {
    const choice = row.choices[i]!;
    if (choice.value === row.default) continue;
    out.push({
      id: sidebarLookItemId(choice.value),
      group: "looks",
      title: `${rowTitle}: ${text(choice.title)}`,
      help: rowHelp,
      detail: rowDetail,
      terms: `${row.key} ${choice.value} ${rowKeywords}`,
      on: current === choice.value,
      locked,
    });
  }
  return out;
}

function libraryItem(entry: LibraryEntry, locked: string | null): ChecklistItem {
  const words = entry.words[0] || entry.description || "";
  return {
    id: `library:${entry.name}`,
    group: "library",
    title: entry.name,
    help: shortLine(words),
    detail: words,
    terms:
      entry.settings.length === 0
        ? entry.files.join(" ")
        : entry.files.length === 0
          ? entry.settings.join(" ")
          : `${entry.settings.join(" ")} ${entry.files.join(" ")}`,
    on: entry.on,
    locked,
  };
}

/** A code entry: the standup line's title and state (`#43496 Cat icon`, `on · in your build`),
 * else the entry's own name and note; the link is the detail, so hover and search show it. */
function codeItem(entry: LibraryEntry, line: StandupLine | undefined, locked: string | null): ChecklistItem {
  const code = entry.code!;
  const title = line?.title ?? (code.pr ? `#${code.pr} ${code.title ?? ""}`.trim() : entry.name);
  const status = line?.status ?? code.note ?? "";
  return {
    id: `library:${entry.name}`,
    group: "code",
    title,
    help: shortLine(status),
    detail: status ? (line?.link ? `${status} ${line.link}` : status) : (line?.link ?? ""),
    terms: `${entry.name} ${line?.link ?? ""} ${code.repo}`,
    on: entry.on,
    locked,
  };
}

function counted(id: ChecklistGroupId, items: ChecklistItem[]): ChecklistGroup {
  let on = 0;
  for (let i = 0; i < items.length; i += 1) {
    if (items[i]!.on) on += 1;
  }
  return { id, items, on, total: items.length };
}

function queryWords(query: string): string[] {
  const trimmed = query.trim();
  if (trimmed === "") return [];
  return trimmed.toLowerCase().split(WHITESPACE_SPLIT_RE);
}

function matchesWords(item: ChecklistItem, words: readonly string[]): boolean {
  const title = item.title.toLowerCase();
  let help: string | undefined;
  let detail: string | undefined;
  let terms: string | undefined;
  for (let i = 0; i < words.length; i += 1) {
    const word = words[i]!;
    if (title.includes(word)) continue;
    if (help === undefined) help = item.help.toLowerCase();
    if (help.includes(word)) continue;
    if (detail === undefined) detail = item.detail.toLowerCase();
    if (detail.includes(word)) continue;
    if (terms === undefined) terms = item.terms.toLowerCase();
    if (terms.includes(word)) continue;
    return false;
  }
  return true;
}

/** The search: every word must be in the title, the line, the detail or the terms (any case). */
export function matches(item: ChecklistItem, query: string): boolean {
  const words = queryWords(query);
  return words.length === 0 || matchesWords(item, words);
}

/** Each group with only the items the search matches; a group left empty by a search is dropped,
 * and with no search an empty group stays (its header says 0 of 0). Counts stay the group's own. */
export function filterGroups(groups: readonly ChecklistGroup[], query: string): ChecklistGroup[] {
  const words = queryWords(query);
  if (words.length === 0) return groups.slice();
  const out: ChecklistGroup[] = [];
  for (let g = 0; g < groups.length; g += 1) {
    const group = groups[g]!;
    const items: ChecklistItem[] = [];
    for (let i = 0; i < group.items.length; i += 1) {
      const item = group.items[i]!;
      if (matchesWords(item, words)) items.push(item);
    }
    if (items.length > 0) out.push({ ...group, items });
  }
  return out;
}

/** Every group's switches on and in all, for the App Store card's line ("3 on · 41 available"). */
export function totals(groups: readonly ChecklistGroup[]): { on: number; total: number } {
  let on = 0;
  let total = 0;
  for (let i = 0; i < groups.length; i += 1) {
    on += groups[i]!.on;
    total += groups[i]!.total;
  }
  return { on, total };
}

// The verified looks: every examples/looks/NAME and examples/recipes/NAME folder that has a
// cmux-setup.json, each named by that file (JSONC), so a look or recipe added there shows with no
// edit. The gallery index gives the repository and ref `cmux setup install` takes, and a look it
// marks `needs` (an unmerged change) is left out. Read at build time; no request.
type GalleryIndex = {
  repository: string;
  ref: string;
  root: string;
  entries: Array<{ kind: string; path: string; needs?: string }>;
};

/** The folders the looks group reads, under the examples root. */
export const LOOK_FOLDERS = ["looks/", "recipes/"] as const;

/** Strips line and block comments outside strings, and trailing commas (cmux-setup.json is JSONC). */
export function stripJsonComments(source: string): string {
  const hasSlash = source.includes("//") || source.includes("/*");
  if (!hasSlash) return source.includes(",") ? source.replace(TRAILING_COMMA_RE, "$1") : source;
  const len = source.length;
  const parts: string[] = [];
  let chunkStart = 0;
  let inString = false;
  for (let index = 0; index < len; index += 1) {
    const code = source.charCodeAt(index);
    if (inString) {
      if (code === 92 /* \ */) {
        index += 1;
      } else if (code === 34 /* " */) {
        inString = false;
      }
    } else if (code === 34 /* " */) {
      inString = true;
    } else if (code === 47 /* / */ && index + 1 < len) {
      const next = source.charCodeAt(index + 1);
      if (next === 47 /* / */) {
        if (index > chunkStart) parts.push(source.slice(chunkStart, index));
        const nl = source.indexOf("\n", index + 2);
        parts.push("\n");
        if (nl < 0) {
          chunkStart = len;
          break;
        }
        index = nl;
        chunkStart = nl + 1;
      } else if (next === 42 /* * */) {
        if (index > chunkStart) parts.push(source.slice(chunkStart, index));
        const close = source.indexOf("*/", index + 2);
        if (close < 0) {
          chunkStart = len;
          break;
        }
        index = close + 1;
        chunkStart = close + 2;
      }
    }
  }
  if (chunkStart < len) parts.push(source.slice(chunkStart));
  const out = parts.length === 1 ? parts[0]! : parts.join("");
  return out.includes(",") ? out.replace(TRAILING_COMMA_RE, "$1") : out;
}

/** The verified looks from each setup's text (by folder under the examples root, `looks/ember`),
 * in folder order. A setup that does not parse, or that the index marks `needs`, is left out. */
export function verifiedLooks(index: GalleryIndex, setups: ReadonlyMap<string, string>): VerifiedLook[] {
  const waiting = new Set<string>();
  for (let i = 0; i < index.entries.length; i += 1) {
    const entry = index.entries[i]!;
    if (entry.needs) waiting.add(entry.path);
  }
  const folders: string[] = [];
  for (const folder of setups.keys()) {
    if (waiting.has(folder)) continue;
    for (let r = 0; r < LOOK_FOLDERS.length; r += 1) {
      if (folder.startsWith(LOOK_FOLDERS[r]!)) {
        folders.push(folder);
        break;
      }
    }
  }
  folders.sort();
  const out: VerifiedLook[] = [];
  for (let i = 0; i < folders.length; i += 1) {
    const folder = folders[i]!;
    try {
      const setup = JSON.parse(stripJsonComments(setups.get(folder)!)) as {
        id?: string;
        name?: string;
        tagline?: string;
      };
      if (!setup.id || !setup.name) continue;
      out.push({
        id: setup.id,
        name: setup.name,
        tagline: setup.tagline ?? "",
        reference: `${index.repository}/${index.root}/${folder}@${index.ref}`,
        folder,
      });
    } catch {
      // Ignore malformed setup entries.
    }
  }
  return out;
}
