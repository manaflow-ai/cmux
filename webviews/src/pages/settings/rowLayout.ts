// The row layout settings (CMUX-383): `sidebar.workspaceRow.lines`, `.linesByKind` and
// `.linesByAgent`, the token lines a workspace row draws. The Rust reducer
// (cmux-tui/crates/cmux-layout-reducer/src/sidebar_row_layout.rs) resolves a row from them and the
// daemon (cmux-config) refuses a value it would drop parts of, saying where (`accepted.problems`).
// This file is the editor's model only: it reads a stored value into what the editor shows, makes
// each edit, and writes a value inside the reducer's bounds, so an edit made here is never refused.
// The names and bounds below are the reducer's (TOKENS, SLOTS, MAX_LINES, MAX_TOKENS).

export const LINES_KEY = "sidebar.workspaceRow.lines";
export const BY_KIND_KEY = "sidebar.workspaceRow.linesByKind";
export const BY_AGENT_KEY = "sidebar.workspaceRow.linesByAgent";
export const LAYOUT_KEYS = [LINES_KEY, BY_KIND_KEY, BY_AGENT_KEY] as const;
export type LayoutKey = (typeof LAYOUT_KEYS)[number];

const LAYOUT_KEY_SET: ReadonlySet<string> = new Set(LAYOUT_KEYS);

export function isLayoutKey(key: string): key is LayoutKey {
  return LAYOUT_KEY_SET.has(key);
}

/** Every token, in the reducer's order. */
export const TOKENS = [
  "icon",
  "name",
  "working",
  "progress",
  "notification",
  "directory",
  "branch",
  "process",
  "agentStatus",
  "tabCount",
  "ports",
  "lastActivity",
  "pullRequest",
  "log",
] as const;
export type Token = (typeof TOKENS)[number];

/** The fixed slots: writing one turns it on; the native grid owns where it draws. */
export const SLOTS = ["icon", "working", "progress"] as const;
export type Slot = (typeof SLOTS)[number];
const SLOT_SET: ReadonlySet<string> = new Set(SLOTS);
const TOKEN_SET: ReadonlySet<string> = new Set(TOKENS);

/** The tokens that draw text on a line, in the order the Add Item menu lists them. */
export const TEXT_TOKENS = TOKENS.filter((token) => token !== "name" && !isSlot(token)) as Exclude<
  Token,
  Slot | "name"
>[];
export type TextToken = (typeof TEXT_TOKENS)[number];
const TEXT_TOKEN_SET: ReadonlySet<string> = new Set(TEXT_TOKENS);

export const MAX_LINES = 3;
/** Text tokens on one line, the name not counted. */
export const MAX_TOKENS = 6;
/** The row kinds `linesByKind` names (the kinds of `sidebar.workspaceRow.<kind>.*`). */
export const KINDS = ["terminal", "agent", "browser", "mixed"] as const;
export type Kind = (typeof KINDS)[number];
/** `linesByAgent`'s shape: at most 32 agents, ids of 1 to 64 characters. */
export const MAX_AGENTS = 32;
export const MAX_AGENT_ID = 64;

export function isSlot(token: string): token is Slot {
  return SLOT_SET.has(token);
}

function isToken(token: unknown): token is Token {
  return typeof token === "string" && TOKEN_SET.has(token);
}

/**
 * One layout as the editor shows it: the slots that are on, and the text lines. `lines[0]` is line
 * one and always exists; the name leads it and is never in `lines` (it cannot move or go).
 */
export type Layout = { slots: ReadonlySet<Slot>; lines: TextToken[][] };

/** Where a chip is: its line and its place among the line's text tokens. */
export type Place = { line: number; index: number };

/**
 * A stored layout (a list of token lists) as it applies: known tokens once each, the name first on
 * line one, empty lines dropped, at most MAX_LINES lines of MAX_TOKENS text tokens (what the reducer
 * draws from the same value). Null when the value is not a list.
 */
export function readLayout(value: unknown): Layout | null {
  if (!Array.isArray(value)) return null;
  const slots = new Set<Slot>();
  const seen = new Set<Token>();
  const lines: TextToken[][] = [];
  const lineLimit = Math.min(value.length, MAX_LINES);
  for (let lineIndex = 0; lineIndex < lineLimit; lineIndex += 1) {
    const line = value[lineIndex];
    if (!Array.isArray(line)) continue;
    const out: TextToken[] = [];
    let named = false;
    for (const token of line) {
      if (!isToken(token) || seen.has(token)) continue;
      seen.add(token);
      if (isSlot(token)) slots.add(token);
      // The name counts only on the first line drawn; elsewhere the reducer drops it.
      else if (token === "name") named = lines.length === 0;
      else if (out.length < MAX_TOKENS) out.push(token);
    }
    // As the reducer: a line is drawn when something on it is (the name, or text). A slot-only
    // line is not, so `[["icon"], ["name", "branch"]]` draws Name and Git Branch on line one.
    if (out.length > 0 || named) lines.push(out);
  }
  if (lines.length === 0) lines.push([]);
  return { slots, lines };
}

/** The value to store: the icon before the name, working and progress after line one's text. */
export function writeLayout(layout: Layout): Token[][] {
  const out: Token[][] = [];
  for (let i = 0; i < layout.lines.length && out.length < MAX_LINES; i += 1) {
    const line = layout.lines[i]!;
    if (i > 0 && line.length === 0) continue;
    if (out.length === 0) {
      const first: Token[] = [];
      if (layout.slots.has("icon")) first.push("icon");
      first.push("name");
      for (let j = 0; j < line.length; j += 1) first.push(line[j]!);
      if (layout.slots.has("working")) first.push("working");
      if (layout.slots.has("progress")) first.push("progress");
      out.push(first);
    } else {
      out.push(line.slice());
    }
  }
  return out;
}

function hasToken(layout: Layout, target: TextToken): boolean {
  const lines = layout.lines;
  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i]!;
    for (let j = 0; j < line.length; j += 1) {
      if (line[j] === target) return true;
    }
  }
  return false;
}

export function usedTokens(layout: Layout): Set<TextToken> {
  const used = new Set<TextToken>();
  const lines = layout.lines;
  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i]!;
    for (let j = 0; j < line.length; j += 1) used.add(line[j]!);
  }
  return used;
}

/** The text tokens a line can still take, in menu order. */
export function addable(layout: Layout): TextToken[] {
  const out: TextToken[] = [];
  for (let i = 0; i < TEXT_TOKENS.length; i += 1) {
    const token = TEXT_TOKENS[i]!;
    if (!hasToken(layout, token)) out.push(token);
  }
  return out;
}

export function lineFull(layout: Layout, line: number): boolean {
  return (layout.lines[line]?.length ?? 0) >= MAX_TOKENS;
}

function compactLines(lines: TextToken[][]): TextToken[][] {
  const out: TextToken[][] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i]!;
    if (i === 0 || line.length > 0) out.push(line);
  }
  return out;
}

/** `token` at the end of `line`; `line` one past the last starts a new line (up to MAX_LINES). */
export function addToken(layout: Layout, line: number, token: TextToken): Layout {
  if (hasToken(layout, token)) return layout;
  const prev = layout.lines;
  if (line > prev.length || line >= MAX_LINES || lineFull(layout, line)) return layout;
  const next: TextToken[][] = [];
  for (let i = 0; i < prev.length; i += 1) {
    const items = prev[i]!;
    if (i === line) {
      const updated = items.slice();
      updated.push(token);
      next.push(updated);
    } else if (i === 0 || items.length > 0) {
      next.push(items);
    }
  }
  if (line === prev.length) next.push([token]);
  return { slots: layout.slots, lines: next };
}

export function removeToken(layout: Layout, at: Place): Layout {
  const prev = layout.lines;
  const next: TextToken[][] = [];
  for (let i = 0; i < prev.length; i += 1) {
    const items = prev[i]!;
    if (i === at.line) {
      const updated: TextToken[] = [];
      for (let j = 0; j < items.length; j += 1) {
        if (j !== at.index) updated.push(items[j]!);
      }
      if (i === 0 || updated.length > 0) next.push(updated);
    } else if (i === 0 || items.length > 0) {
      next.push(items);
    }
  }
  return { slots: layout.slots, lines: next };
}

/** Line `line` and its tokens removed; line one stays (it holds the name), so it only empties. */
export function removeLine(layout: Layout, line: number): Layout {
  const prev = layout.lines;
  if (line === 0) {
    const next: TextToken[][] = [[]];
    for (let i = 1; i < prev.length; i += 1) next.push(prev[i]!);
    return { slots: layout.slots, lines: next };
  }
  const next: TextToken[][] = [];
  for (let i = 0; i < prev.length; i += 1) {
    if (i === line) continue;
    const items = prev[i]!;
    if (i === 0 || items.length > 0) next.push(items);
  }
  return { slots: layout.slots, lines: next };
}

/**
 * The chip at `from` moved to `to` (`to.index` counted among the target line's tokens without the
 * moved one; `to.line` one past the last makes a new line). A move into a full line, or past the
 * line limit, changes nothing.
 */
export function moveToken(layout: Layout, from: Place, to: Place): Layout {
  const prev = layout.lines;
  const token = prev[from.line]?.[from.index];
  if (token === undefined) return layout;
  if (to.line > prev.length || to.line >= MAX_LINES) return layout;
  if (to.line !== from.line && to.line < prev.length && lineFull(layout, to.line)) return layout;
  const lines = prev.slice();
  const source = prev[from.line]!.slice();
  source.splice(from.index, 1);
  lines[from.line] = source;
  let target: TextToken[];
  if (to.line === from.line) {
    target = source;
  } else if (to.line === lines.length) {
    target = [];
    lines.push(target);
  } else {
    target = prev[to.line]!.slice();
    lines[to.line] = target;
  }
  target.splice(Math.max(0, Math.min(to.index, target.length)), 0, token);
  // Emptying a line before the target shifts it up; compactLines drops the empty line either way.
  return { slots: layout.slots, lines: compactLines(lines) };
}

/**
 * The place a keyboard move takes the chip at `from` to: left and right within its line, up and
 * down to the end of the line above or below (down from the last line starts a new one). Null
 * where it cannot go.
 */
export function stepPlace(layout: Layout, from: Place, direction: "left" | "right" | "up" | "down"): Place | null {
  const line = layout.lines[from.line];
  if (!line) return null;
  if (direction === "left") return from.index > 0 ? { line: from.line, index: from.index - 1 } : null;
  if (direction === "right") return from.index < line.length - 1 ? { line: from.line, index: from.index + 1 } : null;
  const next = from.line + (direction === "up" ? -1 : 1);
  if (next < 0) return null;
  // A later last line's only chip has nowhere new to go: moving it down would leave its line empty.
  // Line one keeps the name, so its last chip can start line two.
  if (from.line > 0 && next === layout.lines.length && line.length === 1) return null;
  if (next > layout.lines.length || next >= MAX_LINES) return null;
  if (next < layout.lines.length && lineFull(layout, next)) return null;
  return { line: next, index: layout.lines[next]?.length ?? 0 };
}

export function toggleSlot(layout: Layout, slot: Slot): Layout {
  const slots = new Set(layout.slots);
  if (slots.has(slot)) slots.delete(slot);
  else slots.add(slot);
  return { slots, lines: layout.lines };
}

/** The name the preview row shows (a sample workspace). */
// l10n-allow: sample data (a workspace name), not words.
export const PREVIEW_NAME = "cmux";

/** What the preview row shows for each text item: sample data (a path, a branch, a port). */
export const PREVIEW_SAMPLE: Record<TextToken, string> = {
  // l10n-allow: sample row values, the same in every language.
  notification: "1",
  directory: "~/cmux",
  branch: "main",
  process: "zsh",
  agentStatus: "claude",
  tabCount: "3",
  ports: ":3000",
  lastActivity: "2m",
  pullRequest: "#128", // colour-allow: a pull request number, not a colour
  log: "build ✓",
};

/** The element switch keys a layout replaces (`sidebar.workspaceRow.<token>`). */
export function switchKey(token: Token): string {
  return `sidebar.workspaceRow.${token}`;
}

/**
 * Where a person starts when they customize: the row as the element switches draw it today (the
 * switched-on slots, then the switched-on text items on line two in Second Line Order), so the
 * first edit changes only what it changes.
 */
export function layoutFromSwitches(value: (key: string) => unknown): Layout {
  const on = (token: Token) => value(switchKey(token)) === true;
  const slots = new Set<Slot>();
  for (const slot of SLOTS) if (on(slot)) slots.add(slot);
  const order = value("sidebar.workspaceRow.secondLineOrder");
  const seen = new Set<TextToken>();
  const second: TextToken[] = [];
  const pushToken = (token: TextToken) => {
    if (second.length >= MAX_TOKENS || seen.has(token)) return;
    seen.add(token);
    if (on(token)) second.push(token);
  };
  if (Array.isArray(order)) {
    for (const token of order)
      if (typeof token === "string" && TEXT_TOKEN_SET.has(token)) pushToken(token as TextToken);
  }
  for (const token of TEXT_TOKENS) pushToken(token);
  return { slots, lines: second.length > 0 ? [[], second] : [[]] };
}

/** A by-kind or by-agent map as stored: its entries that are layouts, in stored order. */
export function readMap(value: unknown): Array<[string, Layout]> {
  if (typeof value !== "object" || value === null || Array.isArray(value)) return [];
  const record = value as Record<string, unknown>;
  const out: Array<[string, Layout]> = [];
  for (const key in record) {
    if (!Object.prototype.hasOwnProperty.call(record, key)) continue;
    const layout = readLayout(record[key]);
    if (layout) out.push([key, layout]);
  }
  return out;
}

/**
 * The stored map with `id` set to `layout` (null removes it). Every other entry is kept exactly as
 * stored, so editing one kind or agent never rewrites another's layout. Keys are set as own
 * properties, so an agent id such as `__proto__` stays an entry.
 */
function defineOwnEntry(out: Record<string, unknown>, key: string, entry: unknown): void {
  Object.defineProperty(out, key, { value: entry, enumerable: true, writable: true, configurable: true });
}

export function writeMap(stored: unknown, id: string, layout: Layout | null): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  let placed = false;
  if (typeof stored === "object" && stored !== null && !Array.isArray(stored)) {
    const record = stored as Record<string, unknown>;
    for (const key in record) {
      if (!Object.prototype.hasOwnProperty.call(record, key)) continue;
      if (key === id) {
        placed = true;
        if (layout) defineOwnEntry(out, key, writeLayout(layout));
      } else defineOwnEntry(out, key, record[key]);
    }
  }
  if (!placed && layout) defineOwnEntry(out, id, writeLayout(layout));
  return out;
}

/** A trimmed agent id the map can take, or null. */
export function agentId(text: string): string | null {
  const id = text.trim().toLowerCase();
  return id.length > 0 && id.length <= MAX_AGENT_ID ? id : null;
}

/** One problem of a daemon refusal (`accepted.problems`): where, why, and the token when there is one. */
export type Problem = { at: string; why: string; token?: string };

/** A problem's place: its setting, the by-kind or by-agent entry, and the line and item indexes. */
export type ProblemPlace = { key: LayoutKey; entry: string | null; line: number | null; index: number | null };

const AT = /^(sidebar\.workspaceRow\.lines(?:ByKind|ByAgent)?)(?:\.(.+?))?((?:\[\d+\])*)$/;
const BRACKET_INDEX_RE = /\[(\d+)\]/g;

/** `sidebar.workspaceRow.linesByKind.agent[1][0]` to its place; null for a path of another key. */
export function problemPlace(at: string): ProblemPlace | null {
  const match = AT.exec(at);
  if (!match || !isLayoutKey(match[1]!)) return null;
  let line: number | null = null;
  let index: number | null = null;
  BRACKET_INDEX_RE.lastIndex = 0;
  let part: RegExpExecArray | null;
  while ((part = BRACKET_INDEX_RE.exec(match[3]!)) !== null) {
    if (line === null) line = Number(part[1]);
    else if (index === null) {
      index = Number(part[1]);
      break;
    }
  }
  return { key: match[1], entry: match[2] ?? null, line, index };
}

/** The problems of a refused write (the daemon's `accepted.problems`, in the error's details). */
export function refusalProblems(details: unknown): Problem[] {
  const holder = details as { accepted?: { problems?: unknown }; problems?: unknown } | null | undefined;
  const list = holder?.accepted?.problems ?? holder?.problems;
  if (!Array.isArray(list)) return [];
  const out: Problem[] = [];
  for (const item of list) {
    const problem = item as { at?: unknown; why?: unknown; token?: unknown } | null;
    if (!problem || typeof problem.at !== "string" || typeof problem.why !== "string") continue;
    const next: Problem = { at: problem.at, why: problem.why };
    if (typeof problem.token === "string") next.token = problem.token;
    out.push(next);
  }
  return out;
}

/**
 * The token a problem names: its own `token`, else the one the refused value had at its place
 * (the item indexes count the written list, slots included).
 */
export function problemToken(problem: Problem, written: unknown): string | null {
  if (problem.token) return problem.token;
  const place = problemPlace(problem.at);
  if (!place || place.line === null || place.index === null) return null;
  const layout = place.entry === null ? written : (written as Record<string, unknown> | null)?.[place.entry];
  const token = (layout as unknown[][] | undefined)?.[place.line]?.[place.index];
  return typeof token === "string" ? token : null;
}
