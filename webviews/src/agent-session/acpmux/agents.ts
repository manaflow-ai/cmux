import { agentKey } from "../shared/agentKey";
import { isDefaultChoice } from "./defaultChoice";

// Display names for agent harnesses. acpmux names a harness by its config id
// ("codex", "claude-sr"), which is not what the agent is called.

const KNOWN: Record<string, string> = {
  claude: "Claude Code",
  codex: "Codex",
  gemini: "Antigravity",
  antigravity: "Antigravity",
  muse: "Muse Code",
  opencode: "OpenCode",
  cursor: "Cursor",
  pi: "Pi",
  goose: "Goose",
  amp: "Amp",
  qwen: "Qwen Code",
  copilot: "GitHub Copilot",
  aider: "Aider",
  deepseek: "DeepSeek",
  openclaw: "OpenClaw",
  kiro: "Kiro",
  ollama: "Ollama",
  // acpmux's built-in Chief harness (`cmux chief acp`): the person's chat with their Chief.
  chief: "Chief",
};

const KNOWN_MAP = new Map<string, string>(Object.entries(KNOWN));
const CACHE_LIMIT = 256;
const knownNameCache = new Map<string, string | undefined>();
const displayNameCache = new Map<string, string>();

/// acpmux's harness id of the bridge a Cloud v2 chat runs on (cloudV2.ts `CLOUD_V2_HARNESS`): cmux's own wiring,
/// no agent the person picked, so nothing names it to them. Where only the harness is known it is the place, never
/// the profile's name ("Cloud V2").
const CLOUD_BRIDGE = "cloud-v2";
const CLOUD_BRIDGE_NAME = "Cloud"; // l10n-allow: the product's name for the place, as KNOWN's names are.
const CLOUD_V2_NAME_RE = /^cloud[ -]?v2$/i;
const WORD_SEP_RE = /[-_\s]+/;

function setBounded<V>(cache: Map<string, V>, key: string, value: V): void {
  if (cache.size >= CACHE_LIMIT) {
    const oldest = cache.keys().next().value;
    if (oldest !== undefined) cache.delete(oldest);
  }
  cache.set(key, value);
}

function isAsciiWordSep(code: number): boolean {
  return (
    code === 45 || // -
    code === 95 || // _
    code === 32 || // space
    code === 9 || // \t
    code === 10 || // \n
    code === 11 || // \v
    code === 12 || // \f
    code === 13 // \r
  );
}

function titleCaseUnicode(id: string): string {
  const parts = id.split(WORD_SEP_RE);
  let out = "";
  for (let i = 0; i < parts.length; i += 1) {
    const word = parts[i]!;
    if (!word) continue;
    const titled = word[0]!.toUpperCase() + word.slice(1);
    out = out ? `${out} ${titled}` : titled;
  }
  return out || id;
}

function titleCaseId(id: string): string {
  const len = id.length;
  let out = "";
  let i = 0;
  while (i < len) {
    while (i < len) {
      const c = id.charCodeAt(i);
      if (c >= 128) return titleCaseUnicode(id);
      if (!isAsciiWordSep(c)) break;
      i += 1;
    }
    if (i >= len) break;
    const start = i;
    while (i < len) {
      const c = id.charCodeAt(i);
      if (c >= 128) return titleCaseUnicode(id);
      if (isAsciiWordSep(c)) break;
      i += 1;
    }
    const first = id.charCodeAt(start);
    const head = first >= 97 && first <= 122 ? String.fromCharCode(first - 32) : id[start]!;
    const word = i - start === 1 ? head : head + id.slice(start + 1, i);
    out = out ? `${out} ${word}` : word;
  }
  return out || id;
}

/// The agent's name for a harness id. Variants share their agent's name ("claude-sr" is
/// Claude Code); an unknown id is title-cased ("my-agent" is "My Agent").
export function agentDisplayName(id: string): string {
  if (id === CLOUD_BRIDGE) return CLOUD_BRIDGE_NAME;
  const direct = KNOWN_MAP.get(id);
  if (direct !== undefined) return direct;
  const cached = displayNameCache.get(id);
  if (cached !== undefined) return cached;
  const known = knownAgentName(id);
  const result = known ?? titleCaseId(id);
  setBounded(displayNameCache, id, result);
  return result;
}

/// The name of the agent this app knows a harness id or program as ("claude-sr" is Claude Code), or
/// undefined for one it does not know ("cmux", "my-agent").
export function knownAgentName(id: string): string | undefined {
  if (!id) return undefined;
  const direct = KNOWN_MAP.get(id);
  if (direct !== undefined) return direct;
  if (knownNameCache.has(id)) return knownNameCache.get(id);
  const len = id.length;
  let i = 0;
  let hasUpper = false;
  while (i < len) {
    const c = id.charCodeAt(i);
    if (c >= 128) {
      const key = agentKey(id);
      const found = key ? KNOWN_MAP.get(key) : undefined;
      setBounded(knownNameCache, id, found);
      return found;
    }
    if (!isAsciiWordSep(c)) break;
    i += 1;
  }
  if (i >= len) {
    setBounded(knownNameCache, id, undefined);
    return undefined;
  }
  const start = i;
  while (i < len) {
    const c = id.charCodeAt(i);
    if (c >= 128) {
      const key = agentKey(id);
      const found = key ? KNOWN_MAP.get(key) : undefined;
      setBounded(knownNameCache, id, found);
      return found;
    }
    if (isAsciiWordSep(c)) break;
    if (c >= 65 && c <= 90) hasUpper = true;
    i += 1;
  }
  const raw = start === 0 && i === len ? id : id.slice(start, i);
  const key = hasUpper ? raw.toLowerCase() : raw;
  const found = KNOWN_MAP.get(key);
  setBounded(knownNameCache, id, found);
  return found;
}

/// The catalog's name when the daemon gave a real one, else the display name for the id.
export function agentName(id: string, name?: string): string {
  // The bridge's profile name ("Cloud V2") is never said: the place is. A name a picker gave its entry (the agent
  // the chat runs, or cmux for the plan's included models) is that entry's.
  if (id === CLOUD_BRIDGE && (!name || name === id || CLOUD_V2_NAME_RE.test(name))) return agentDisplayName(id);
  return name && name !== id ? name : agentDisplayName(id);
}

/// The agent a chat runs, by name: what a card, a failure line or the pane's title calls it. A Cloud v2 chat's
/// harness is the bridge, and its model names its agent (`claude/claude-opus-5-5` is Claude Code's): that agent,
/// else "Cloud" while it has said no model. Any other chat: its harness's name (`agentName`).
export function chatAgentName(chat: { harness: string; model?: string | undefined }, name?: string): string {
  if (chat.harness !== CLOUD_BRIDGE) return agentName(chat.harness, name);
  const model = chat.model;
  if (model) {
    const slash = model.indexOf("/");
    if (slash > 0) {
      const known = knownAgentName(model.slice(0, slash));
      if (known) return known;
    }
  }
  return CLOUD_BRIDGE_NAME;
}

function hasRealModel(models: readonly { id: string; name?: string }[]): boolean {
  for (let i = 0; i < models.length; i += 1) {
    if (!isDefaultChoice(models[i]!)) return true;
  }
  return false;
}

/// The model chip's label when the chat's harness offers no models at all (its catalog row and
/// its session list none, beyond acpmux's placeholder default): the harness's own name, so a chat on the Chief (which picks its own
/// engine) reads "Chief", not a "Model" chip with nothing to pick. Undefined while any model is
/// known: the chip then names the model as usual.
export function modelChipFallback(
  entry: { id: string; name?: string; models: readonly { id: string; name?: string }[] } | undefined,
  sessionModels: readonly { id: string; name?: string }[],
): string | undefined {
  // acpmux lists a harness that reports none with its agent's default only (`default (agent's
  // choice)`), which the picker never shows as a row: that is no model either.
  if (!entry || hasRealModel(entry.models) || hasRealModel(sessionModels)) return undefined;
  return agentName(entry.id, entry.name);
}

/// acpmux's family of its built-in Chief harness (`cmux chief acp`): the person's Chief, which
/// picks its own model, so its picker offers no model list, refresh or account.
export const CHIEF_FAMILY = "chief";

/// Whether a harness of `family` picks its own model (the Chief).
export function picksOwnModel(family: string | undefined): boolean {
  return family === CHIEF_FAMILY;
}
