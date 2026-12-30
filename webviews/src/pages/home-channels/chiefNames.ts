// A Chief's backend as people say it, never by its raw id: a model by the name its harness's catalog
// gives it (`cmux.chief.backend.list` + bundled model catalog), else a name read off the id as the
// composer reads one ("claude-opus-5-5" is "Opus 5.5"), else the id itself; an effort by the
// composer's level names ("xhigh" is "Extra High").
import { agentName } from "../../agent-session/acpmux/agents";
import { modelIdName } from "../../agent-session/acpmux/defaultChoice";
import type { HomeChiefBackend } from "./types";

type Text = { t: (key: string) => string; format: (key: string, ...args: string[]) => string };

const CATALOG_EFFORTS = new Set(["low", "medium", "high", "xhigh", "max"]);
const EXTRA_EFFORTS: Record<string, string> = {
  none: "None",
  minimal: "Minimal",
  ultra: "Ultra",
};
// Exact harness id -> display name map from web/data/model-catalog/snapshot.json. Tested verbatim
// against snapshot.json in test/home-channels-model-catalog-lazy.test.ts so home-channels avoids
// statically bundling the 251 kB catalog snapshot on startup.
export const BUNDLED_HARNESS_NAMES: Readonly<Record<string, string>> = {
  claude: "Claude Code",
  codex: "Codex",
  opencode: "OpenCode",
  pi: "Pi",
  "vercel-ai-gateway": "Vercel AI Gateway",
  gemini: "Gemini CLI",
  prime: "Prime Intellect",
  omp: "oh-my-pi",
  grok: "Grok",
  cursor: "Cursor",
  hermes: "Hermes Agent",
  deepseek: "DeepSeek",
  openclaw: "OpenClaw",
  kiro: "Kiro",
};

const KNOWN_BACKEND_NAMES: Record<string, string> = {
  unii: "UniiChat",
  antigravity: "Antigravity",
  openrouter: "OpenRouter",
  ollama: "Ollama",
  "github-copilot": "GitHub Copilot",
};

/** Properly capitalized display name for a Chief backend harness id. */
export function chiefBackendDisplayName(id: string, givenName?: string): string {
  const trimmed = givenName?.trim();
  const normalized = id.trim().toLowerCase();
  if (trimmed && trimmed.toLowerCase() !== normalized) return trimmed;
  if (Object.hasOwn(BUNDLED_HARNESS_NAMES, normalized)) return BUNDLED_HARNESS_NAMES[normalized]!;
  if (Object.hasOwn(KNOWN_BACKEND_NAMES, normalized)) return KNOWN_BACKEND_NAMES[normalized]!;
  return agentName(id, trimmed);
}

const MODEL_PROVIDER_PREFIX =
  /^(?:claude(?:\s+code)?|anthropic|codex|openai|gemini(?:\s+cli)?|google|opencode|grok(?:\s+build)?)\s+/i;
const REGEX_ESCAPE_RE = /[.*+?^${}()|[\]\\]/g;
const LEADING_WS_RE = /^\s+/;
const HARNESS_PREFIX_CACHE_LIMIT = 64;
const HARNESS_PREFIX_PATTERNS = new Map<string, RegExp>();

function harnessPrefixPattern(harness: string): RegExp {
  const existing = HARNESS_PREFIX_PATTERNS.get(harness);
  if (existing !== undefined) {
    HARNESS_PREFIX_PATTERNS.delete(harness);
    HARNESS_PREFIX_PATTERNS.set(harness, existing);
    return existing;
  }
  const escaped = harness.replace(REGEX_ESCAPE_RE, "\\$&");
  const pattern = new RegExp(`^${escaped}\\s+`, "i");
  if (HARNESS_PREFIX_PATTERNS.size >= HARNESS_PREFIX_CACHE_LIMIT) {
    const oldest = HARNESS_PREFIX_PATTERNS.keys().next().value;
    if (oldest !== undefined) HARNESS_PREFIX_PATTERNS.delete(oldest);
  }
  HARNESS_PREFIX_PATTERNS.set(harness, pattern);
  return pattern;
}

function stripAsciiHarnessPrefix(trimmed: string, harness: string): string | undefined {
  const hLen = harness.length;
  if (trimmed.length <= hLen) return "";
  for (let i = 0; i < hLen; i += 1) {
    const hc = harness.charCodeAt(i);
    if (hc >= 128) return undefined;
    const tc = trimmed.charCodeAt(i);
    if (tc >= 128) return undefined;
    const hl = hc >= 65 && hc <= 90 ? hc + 32 : hc;
    const tl = tc >= 65 && tc <= 90 ? tc + 32 : tc;
    if (hl !== tl) return "";
  }
  const next = trimmed.charCodeAt(hLen);
  if (next === 32 || (next >= 9 && next <= 13)) {
    return trimmed.slice(hLen + 1).trim();
  }
  if (next >= 128) {
    const rest = trimmed.slice(hLen);
    if (LEADING_WS_RE.test(rest)) return rest.replace(LEADING_WS_RE, "").trim();
  }
  return "";
}

/** Strips redundant provider/harness prefixes from a model display name ("Claude Opus 5.5" -> "Opus 5.5"). */
export function chiefShortModelName(name: string, harnessName?: string): string {
  const trimmed = name.trim();
  if (!trimmed) return trimmed;
  const harness = harnessName?.trim();
  if (harness) {
    const asciiStripped = stripAsciiHarnessPrefix(trimmed, harness);
    const stripped =
      asciiStripped !== undefined ? asciiStripped : trimmed.replace(harnessPrefixPattern(harness), "").trim();
    if (stripped && stripped !== trimmed) return stripped;
  }
  const stripped = trimmed.replace(MODEL_PROVIDER_PREFIX, "").trim();
  return stripped || trimmed;
}

/** The model's name: the catalog's short name (when it is more than the id), else one read off the id. */
export function chiefModelName(id: string, models: HomeChiefBackend["models"] | undefined, text: Text): string {
  const listed = models?.find((model) => model.id === id)?.name;
  if (listed && listed !== id) return chiefShortModelName(listed);
  return modelIdName(id, (_key, values) => text.format("chief.model.wideContext", String(values?.name ?? id)));
}

/** The effort's name: the level's own for a level the composer names, else title-cased. */
export function chiefEffortName(effort: string, text: Pick<Text, "t">): string {
  if (CATALOG_EFFORTS.has(effort)) return text.t(`chief.effort.${effort}`);
  if (Object.hasOwn(EXTRA_EFFORTS, effort)) return EXTRA_EFFORTS[effort]!;
  return effort ? effort[0]!.toUpperCase() + effort.slice(1) : effort;
}
