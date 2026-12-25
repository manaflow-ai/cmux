import type { AcpmuxContextBreakdown } from "../model";

/// One part of the context window: its tokens and its share of the window (0 to 1).
export type ContextPart = { readonly id: "used" | "free"; readonly tokens: number; readonly share: number };

/// The window's parts, used first, whose shares add up to 1. Usage past the window counts as full.
export function contextParts(usage: { used: number; size: number }): ContextPart[] {
  const size = Math.max(0, usage.size);
  const used = Math.min(size, Math.max(0, usage.used));
  const share = (tokens: number) => (size > 0 ? tokens / size : 0);
  return [
    { id: "used", tokens: used, share: share(used) },
    { id: "free", tokens: size - used, share: share(size - used) },
  ];
}

type Kind = AcpmuxContextBreakdown["categories"][number]["kind"];
/// A used category's color, as Claude Code desktop's Context card colors it (Lucas, 2026-11-23:
/// "make it more identical to claude"): Messages blue, MCP tools orange, System prompt green, Skills
/// yellow, every other used category one grey (ContextSection.css `data-hue`).
export type BreakdownHue = "messages" | "mcpTools" | "systemPrompt" | "skills" | "other";
/// A breakdown row: `share` is of the window (0 to 1), none for a deferred category, which takes no
/// room until it loads; `tone` picks a used category's step for the App's panel (0 to TONES - 1,
/// largest first); `hue` is a used category's color in the page's.
export type BreakdownRow = {
  name: string;
  tokens: number;
  kind: Kind;
  share?: number;
  tone?: number;
  hue?: BreakdownHue;
};
export type BreakdownItem = { name: string; detail?: string; tokens: number };
export type Breakdown = {
  rows: BreakdownRow[];
  lists: { id: "mcpTools" | "memoryFiles" | "skills"; items: BreakdownItem[] }[];
};

/// How many colors the used categories cycle through (ContextSection.css `data-tone`).
const TONES = 6;
/// Claude Code's category ids (or its display names, snake-cased, where it sent no id) to a hue.
const HUES: Readonly<Record<string, BreakdownHue>> = {
  messages: "messages",
  mcp_tools: "mcpTools",
  system_prompt: "systemPrompt",
  skills: "skills",
};
const HUE_SLUG_RE = /[^a-z]+/g;
const hueOf = (id: string | undefined, name: string): BreakdownHue =>
  HUES[id ?? name.toLowerCase().replace(HUE_SLUG_RE, "_")] ?? "other";
const count = (value: unknown) => (typeof value === "number" && Number.isFinite(value) ? Math.max(0, value) : 0);
function named(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  const trimmed = value.trim();
  return trimmed || undefined;
}
function tail(path: string): string {
  let end = path.length;
  while (end > 0 && path.charCodeAt(end - 1) === 47) end -= 1;
  if (end === 0) return path;
  const slash = path.lastIndexOf("/", end - 1);
  return slash < 0 && end === path.length ? path : path.slice(slash + 1, end);
}

/// The rows and folds a breakdown draws, or none when it is malformed or names no window. Used
/// categories come largest first, then the buffer, the free space and the deferred ones last; each
/// share is of the window, clamped to it. A category without a name or a known kind is dropped.
export function contextBreakdown(value: unknown): Breakdown | undefined {
  if (value === null || typeof value !== "object") return undefined;
  const source = value as Record<string, unknown>;
  const max = count(source.maxTokens);
  if (max <= 0 || !Array.isArray(source.categories)) return undefined;

  const used: BreakdownRow[] = [];
  const buffer: BreakdownRow[] = [];
  const free: BreakdownRow[] = [];
  const deferred: BreakdownRow[] = [];
  const cats = source.categories;
  for (let i = 0; i < cats.length; i += 1) {
    const raw = cats[i];
    if (raw === null || typeof raw !== "object") continue;
    const category = raw as Record<string, unknown>;
    const name = named(category.name);
    if (!name) continue;
    const kind = category.kind;
    if (kind === "used") {
      const tokens = count(category.tokens);
      used.push({ name, kind, tokens, hue: hueOf(named(category.id), name), share: Math.min(1, tokens / max) });
    } else if (kind === "buffer") {
      const tokens = count(category.tokens);
      buffer.push({ name, kind, tokens, share: Math.min(1, tokens / max) });
    } else if (kind === "free") {
      const tokens = count(category.tokens);
      free.push({ name, kind, tokens, share: Math.min(1, tokens / max) });
    } else if (kind === "deferred") {
      deferred.push({ name, kind, tokens: count(category.tokens) });
    }
  }
  const total = used.length + buffer.length + free.length + deferred.length;
  if (total === 0) return undefined;

  if (used.length > 1) used.sort((a, b) => b.tokens - a.tokens);
  const ordered: BreakdownRow[] = [];
  for (let i = 0; i < used.length; i += 1) {
    const row = used[i]!;
    row.tone = i % TONES;
    ordered.push(row);
  }
  for (let i = 0; i < buffer.length; i += 1) ordered.push(buffer[i]!);
  for (let i = 0; i < free.length; i += 1) ordered.push(free[i]!);
  for (let i = 0; i < deferred.length; i += 1) ordered.push(deferred[i]!);

  const lists: Breakdown["lists"] = [];
  if (Array.isArray(source.mcpTools)) {
    const items: BreakdownItem[] = [];
    for (let i = 0; i < source.mcpTools.length; i += 1) {
      const raw = source.mcpTools[i];
      if (raw === null || typeof raw !== "object") continue;
      const row = raw as Record<string, unknown>;
      const tool = named(row.name);
      if (!tool) continue;
      const server = named(row.serverName);
      // Claude Code names an MCP tool `mcp__<server>__<tool>`: its server is the row's detail.
      const short =
        server && tool.startsWith("mcp__") && tool.startsWith(server, 5) && tool.startsWith("__", 5 + server.length)
          ? tool.slice(server.length + 7)
          : tool;
      if (short) items.push({ name: short, detail: server, tokens: count(row.tokens) });
    }
    if (items.length > 0) lists.push({ id: "mcpTools", items });
  }
  if (Array.isArray(source.memoryFiles)) {
    const items: BreakdownItem[] = [];
    for (let i = 0; i < source.memoryFiles.length; i += 1) {
      const raw = source.memoryFiles[i];
      if (raw === null || typeof raw !== "object") continue;
      const row = raw as Record<string, unknown>;
      const path = named(row.path);
      if (path) items.push({ name: tail(path), detail: path, tokens: count(row.tokens) });
    }
    if (items.length > 0) lists.push({ id: "memoryFiles", items });
  }
  if (Array.isArray(source.skills)) {
    const items: BreakdownItem[] = [];
    for (let i = 0; i < source.skills.length; i += 1) {
      const raw = source.skills[i];
      if (raw === null || typeof raw !== "object") continue;
      const row = raw as Record<string, unknown>;
      const skill = named(row.name);
      if (skill) items.push({ name: skill, tokens: count(row.tokens) });
    }
    if (items.length > 0) lists.push({ id: "skills", items });
  }
  return { rows: ordered, lists };
}
