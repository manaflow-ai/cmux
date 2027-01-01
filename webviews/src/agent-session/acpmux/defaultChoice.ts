// An agent's "default" model or reasoning level, as the composer names it. Agents name these
// "Default (Claude Code's choice)", "Default (model's choice)" or "default (agent's choice)";
// the composer never shows that phrasing. A default model draws as the model it resolves to,
// once known, else as "Default"; a default reasoning level draws as "Default" inside the menu
// and not at all on the model chip. Menus mark the default choice with a small hint instead.
import type { Translate } from "./i18n";
import type { AcpmuxSnapshot } from "./model";

type Summary = NonNullable<AcpmuxSnapshot["summary"]>;

const DEFAULT_ID = "default";
const DEFAULT_NAME = /^default\b/i;

/// Whether a model or effort choice's name is the agent's own default.
export function isDefaultChoiceName(name: string | undefined): boolean {
  if (name === undefined || name.length < 7) return false;
  const first = name.charCodeAt(0);
  if (first !== 100 && first !== 68) return false;
  return DEFAULT_NAME.test(name);
}

/// Whether a model or effort choice is the agent's own default.
export function isDefaultChoice(choice: { id: string; name?: string }): boolean {
  return choice.id.toLowerCase() === DEFAULT_ID || isDefaultChoiceName(choice.name);
}

/// The agent a Cloud v2 model id names first (cloudV2.ts `CLOUD_V2_AGENTS`), as a prefix to read past.
const CLOUD_V2_AGENT = /^(?:claude|codex)\//i;
const CLAUDE_MODEL_RE = /^claude-([a-z]+)-(\d+)(?:-(\d{1,2}))?(?:-\d{8})?(\[1m\])?$/i;

/// A readable name for a Claude model id the catalog does not list: "claude-opus-5-5" is
/// "Opus 5.5", "claude-haiku-4-5-20251001" is "Haiku 4.5", a `[1m]` suffix adds "1M context".
/// A Cloud v2 chat's id names its agent first (`claude/claude-opus-5-5`, cloudV2.ts): the name is the model's.
/// Any other id is returned as it is.
export function modelIdName(id: string, t: Translate): string {
  if (CLOUD_V2_AGENT.test(id)) return modelIdName(id.replace(CLOUD_V2_AGENT, ""), t);
  const cleaned = id.includes("[") ? id.replace(VARIANT, "") : id;
  const claude = CLAUDE_MODEL_RE.exec(cleaned);
  if (!claude) return id;
  const [, family, major, minor, wide] = claude;
  const name = `${family![0]!.toUpperCase()}${family!.slice(1).toLowerCase()} ${major}${minor ? `.${minor}` : ""}`;
  return wide ? t("model.wideContext", { name }) : name;
}

/// The session's own name for model `id`, unless it is only the id, or the id less a variant
/// bracket (Cursor names `claude-opus-5-5[context=300k,…]` "claude-opus-5-5"): no name of its own.
export function ownModelName(id: string, name: string | undefined): string | undefined {
  if (!name || name === id) return undefined;
  if (id.includes("[") && name === id.replace(VARIANT, "")) return undefined;
  return name;
}

/// A variant bracket an agent's model id ends with (Cursor's `[context=300k,effort=medium]`),
/// never the `[1m]` context size `modelIdName` names.
const VARIANT = /\[(?!1m\])[^\]]*\]$/i;

/// The model the session actually runs when it asked for the default: the agent reports it as
/// its model option's current value once it starts (Claude Code's `init`), while the session's
/// own model stays the "default" it asked for. Only once the default is what the agent runs: while
/// a pick of it is unconfirmed (`confirmedModel` another model), the option still names that one.
export function resolvedModel(
  summary: Pick<Summary, "model" | "confirmedModel" | "configOptions"> | undefined,
): string | undefined {
  if (!summary?.model || summary.model.toLowerCase() !== DEFAULT_ID) return undefined;
  if (summary.confirmedModel && summary.confirmedModel.toLowerCase() !== DEFAULT_ID) return undefined;
  const option = summary.configOptions?.find((candidate) => candidate.category === "model" || candidate.id === "model");
  const current = option?.currentValue;
  return typeof current === "string" && current && current.toLowerCase() !== DEFAULT_ID ? current : undefined;
}

const STORAGE_KEY = "cmux.acpmux.resolvedDefaults";
const EMPTY_RECORD: Record<string, string> = {};

let cachedDefaults: { raw: string | null; parsed: Record<string, string> } | undefined;

function readResolvedDefaults(): Record<string, string> {
  try {
    const raw = globalThis.localStorage?.getItem(STORAGE_KEY) ?? null;
    if (cachedDefaults && cachedDefaults.raw === raw) return cachedDefaults.parsed;
    if (raw === null) {
      cachedDefaults = { raw: null, parsed: EMPTY_RECORD };
      return EMPTY_RECORD;
    }
    let parsed: Record<string, string> = EMPTY_RECORD;
    try {
      const value: unknown = JSON.parse(raw);
      if (value && typeof value === "object" && !Array.isArray(value)) {
        parsed = value as Record<string, string>;
      }
    } catch {
      parsed = EMPTY_RECORD;
    }
    cachedDefaults = { raw, parsed };
    return parsed;
  } catch {
    return EMPTY_RECORD;
  }
}

/// The model each harness's default last resolved to, so a new chat that has not started yet
/// names it. Per viewer; a missing or blocked store only means "Default" until the chat starts.
export function loadResolvedDefaults(): Record<string, string> {
  return { ...readResolvedDefaults() };
}

export function rememberResolvedDefault(harness: string, model: string): void {
  try {
    const all = readResolvedDefaults();
    if (Object.hasOwn(all, harness) && all[harness] === model) return;
    const next = { ...all, [harness]: model };
    const storage = globalThis.localStorage;
    if (!storage) return;
    const raw = JSON.stringify(next);
    storage.setItem(STORAGE_KEY, raw);
    cachedDefaults = { raw, parsed: next };
  } catch {
    // Storage unavailable: the next new chat says "Default" until it starts.
  }
}

const ALIAS_STORAGE_KEY = "cmux.acpmux.resolvedAliases";

let cachedAliases: { raw: string | null; parsed: Record<string, unknown> } | undefined;

function readResolvedAliases(): Record<string, unknown> {
  try {
    const raw = globalThis.localStorage?.getItem(ALIAS_STORAGE_KEY) ?? null;
    if (cachedAliases && cachedAliases.raw === raw) return cachedAliases.parsed;
    if (raw === null) {
      cachedAliases = { raw: null, parsed: EMPTY_RECORD };
      return EMPTY_RECORD;
    }
    let parsed: Record<string, unknown> = EMPTY_RECORD;
    try {
      const value: unknown = JSON.parse(raw);
      if (value && typeof value === "object" && !Array.isArray(value)) {
        parsed = value as Record<string, unknown>;
      }
    } catch {
      parsed = EMPTY_RECORD;
    }
    cachedAliases = { raw, parsed };
    return parsed;
  } catch {
    return EMPTY_RECORD;
  }
}

/// The release a harness's alias ("opus") last ran here ("claude-opus-5-5"), so a chat on the alias
/// is named by its version before its session reports what it runs. Per viewer; a missing or blocked
/// store only means the alias's own name until then.
export function loadResolvedAlias(harness: string, alias: string): string | undefined {
  const all = readResolvedAliases();
  const key = `${harness}\u0000${alias}`;
  const value = Object.hasOwn(all, key) ? all[key] : undefined;
  return typeof value === "string" && value ? value : undefined;
}

export function rememberResolvedAlias(harness: string, alias: string, release: string): void {
  try {
    const key = `${harness}\u0000${alias}`;
    const all = readResolvedAliases();
    if (Object.hasOwn(all, key) && all[key] === release) return;
    const next = { ...all, [key]: release };
    const storage = globalThis.localStorage;
    if (!storage) return;
    const raw = JSON.stringify(next);
    storage.setItem(ALIAS_STORAGE_KEY, raw);
    cachedAliases = { raw, parsed: next };
  } catch {
    // Storage unavailable: the alias keeps its own name until its session reports the release.
  }
}
