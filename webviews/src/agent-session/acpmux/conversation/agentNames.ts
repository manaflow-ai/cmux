// Who a message to another agent went to, as a name a person reads (Leo 2026-10-21: the card\x27s
// "→ a39e817af38ddf5e7" was a raw id). Claude Code\x27s SendMessage names a subagent by the agentId
// its Agent call answered with; the chat\x27s subagents (subagents/subagentFold.ts) carry that id
// with the Agent call\x27s description, so the row shows the description. A name the call gives
// (a teammate\x27s, an acpmux session\x27s) shows as it is; an id nothing names (its Agent call is not
// in the loaded transcript) reads as a short id. The full id is the chip\x27s tooltip
// (MessageCard.tsx), so it is still there to copy or match against a log.
import { createContext } from "react";
import type { Subagent } from "../subagents/subagentFold";

const EMPTY_MAP: ReadonlyMap<string, string> = new Map();
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const HEX_ID_RE = /^[a-z]?[0-9a-f]{12,}$/i;
const DIGIT_RE = /\d/;
const ID_CACHE_LIMIT = 256;
const idCache = new Map<string, boolean>();

function fastTrim(value: string): string {
  const len = value.length;
  if (len === 0) return value;
  const first = value.charCodeAt(0);
  const last = value.charCodeAt(len - 1);
  if (first > 32 && first < 127 && last > 32 && last < 127) return value;
  return value.trim();
}

function isHexCode(code: number): boolean {
  if (code >= 48 && code <= 57) return true;
  const lo = code | 32;
  return lo >= 97 && lo <= 102;
}

/// Each subagent\x27s agentId to the name its row shows, for the chat the pane draws (App.tsx).
export const AgentNamesContext = createContext<ReadonlyMap<string, string>>(EMPTY_MAP);

/// The names of the chat\x27s subagents by agentId: the Agent call\x27s description, else its name.
export function agentNames(agents: readonly Subagent[]): ReadonlyMap<string, string> {
  const len = agents.length;
  if (len === 0) return EMPTY_MAP;
  let names: Map<string, string> | undefined;
  for (let i = 0; i < len; i += 1) {
    const agent = agents[i]!;
    const agentId = agent.agentId;
    if (!agentId) continue;
    const name = agent.task ?? agent.name;
    if (name && !looksLikeId(name)) {
      if (!names) names = new Map<string, string>();
      names.set(agentId, name);
    }
  }
  return names ?? EMPTY_MAP;
}

/// The chat\x27s subagents its sent-message rows can open, by the agentId a SendMessage names: the
/// subagent\x27s view id (`Subagent.id`) and what shows it (App.tsx `showSubagent`), so "Sent to
/// <subagent>" goes to that subagent as its row in the summary card does (Leo, 2026-10-31: "i NEED
/// TO BE ABEL TO CLICK THAT LABEL TO GO TO THE CHAT").
export const AgentOpenContext = createContext<
  { views: ReadonlyMap<string, string>; open(viewId: string): void } | undefined
>(undefined);

/// Each subagent\x27s agentId to its view id, for AgentOpenContext.
export function agentViews(agents: readonly Subagent[]): ReadonlyMap<string, string> {
  const len = agents.length;
  if (len === 0) return EMPTY_MAP;
  let views: Map<string, string> | undefined;
  for (let i = 0; i < len; i += 1) {
    const agent = agents[i]!;
    if (agent.agentId) {
      if (!views) views = new Map<string, string>();
      views.set(agent.agentId, agent.id);
    }
  }
  return views ?? EMPTY_MAP;
}

/// An opaque id rather than a name: Claude Code\x27s agentIds (`a39e817af38ddf5e7`), hex digests, UUIDs.
export function looksLikeId(value: string): boolean {
  const text = fastTrim(value);
  const len = text.length;
  if (len < 12) return false;
  if (!isHexCode(text.charCodeAt(1)) || !isHexCode(text.charCodeAt(len - 1))) return false;
  const cached = idCache.get(text);
  if (cached !== undefined) return cached;
  const result =
    len === 36 && text.charCodeAt(8) === 45 ? UUID_RE.test(text) : HEX_ID_RE.test(text) && DIGIT_RE.test(text);
  if (idCache.size >= ID_CACHE_LIMIT) idCache.clear();
  idCache.set(text, result);
  return result;
}

/// The recipient as the row shows it: the subagent\x27s description for its agentId, the name the
/// call gave, or undefined for an id nothing names (the caller shows ``shortId``).
export function recipientName(to: string | undefined, names: ReadonlyMap<string, string>): string | undefined {
  if (!to) return undefined;
  const named = names.get(to);
  if (named) return named;
  return looksLikeId(to) ? undefined : to;
}

/// An id nothing names, cut to its first characters (`a39e817af38ddf5e7` reads `a39e817a`): enough
/// to tell two subagents apart in one chat, short enough to read as a chip.
export function shortId(id: string): string {
  const text = fastTrim(id);
  return text.length > SHORT_ID ? text.slice(0, SHORT_ID) : text;
}
const SHORT_ID = 8;
