import type { EffortValue, HarnessModel, SearchWords } from "./types";

// cmux's layer over the public model feed: which harnesses the composer lists, which feed models
// each one offers, and what the feed does not say (display names, harness ids, fast mode, effort).
// Edit this file to change the catalog; GET /api/models/v1 applies it to every feed refresh. Then run
// bun tools/refresh-model-catalog-snapshot.ts so the bundled copies follow.

/** Feed models a catalog harness lists. `include`/`exclude` are id prefixes or `*suffix` globs.
 *  A model the feed marks as having no tool calling is never listed (an agent needs tools). */
export interface HarnessSource {
  provider: string;
  include?: string[];
  exclude?: string[];
  /** Feed models released before this date ("2026-04-01") are left out (old generations). */
  minReleaseDate?: string;
}

/** Per-model fields cmux sets over the feed; `hidden` removes the model from the harness. */
export type ModelOverride = Partial<Omit<HarnessModel, "id" | "ref">> & { hidden?: boolean };

export interface HarnessOverride {
  id: string;
  name: string;
  brand: string;
  families: string[];
  modelSource: "catalog" | "probe";
  /** Install and sign-in docs (https, on schema.ts DOCS_URL_HOSTS). */
  docsUrl?: string;
  /** Feed models for a "catalog" harness. */
  sources?: HarnessSource[];
  /** The harness runs any model id its provider serves: a picker offers catalog models its own
   *  menu lacks. Gemini CLI's ACP menu is a list fixed in each release (0.69.0 names no Gemini 4
   *  model) while `--model`/`set_model` take any Gemini API id. */
  runsAnyModel?: boolean;
  /** The harness id of a feed model: its feed id ("claude-opus-4-8"). Always the feed id today. */
  defaultModel?: string;
  /** Effort a model starts on when it offers it. */
  defaultEffort?: EffortValue;
  /** Effort values the harness never takes (the feed lists API values the harness lacks). */
  dropEfforts?: EffortValue[];
  /** Text removed from the start of a model name for the composer chip ("Claude "). */
  shortNamePrefix?: string;
  /** Group labels by feed family id ("claude-opus" -> "Opus"), in display order; unknown families
   *  keep the feed id and follow, newest first. */
  familyNames?: Record<string, string>;
  /** Group by the model's provider (multi-provider harnesses) instead of its family. */
  groupByProvider?: boolean;
  /** Short alias ids the harness accepts for the newest model of a family ("opus"). */
  familyAliases?: Record<string, string>;
  models?: Record<string, ModelOverride>;
}

/** Feed providers whose models are described in `models` (catalog metadata for probed ids). */
export const METADATA_PROVIDERS = [
  "anthropic",
  "openai",
  "google",
  "xai",
  "deepseek",
  "mistral",
  "moonshotai",
  "zai",
  "alibaba",
  "opencode",
  "opencode-go",
  "vercel",
] as const;

/** Dated snapshot ids ("claude-opus-4-5-20251101") duplicate their undated alias. */
const DATED = "*-20[0-9][0-9][0-9][0-9][0-9][0-9]";

/** Gateway ids that are a mode, a media model or a variant of a listed model, not a chat model. */
const GATEWAY_VARIANTS = [
  "*-fast", "*-highspeed", "*-flashx", "*-exp", "*-pro", "*-nano", "*-chat-latest",
  "*-tts", "*-image", "*-image-preview", "*-live", "*-live-extended-thinking", "*-transcribe",
];

/** The catalog's `searchWords`: spellings the app's model search reads besides model names. A word added
 *  here reaches every app at its next catalog refresh (about an hour), with no app release. The app
 *  keeps its own copy of these as a fallback and never lets a word here change one it already knows.
 *  A level or mode spelling is never a model word: pick one no model name uses ("pro", "mini" would
 *  hide those models from search). */
export const SEARCH_WORDS: SearchWords = {
  efforts: {
    medium: ["med", "mid"],
    low: ["lo"],
    high: ["hi"],
    xhigh: ["xh", "x-high", "extrahigh", "extra-high"],
    max: ["maximum"],
  },
  modes: { ultracode: ["ultracode", "uc"] },
};

export const HARNESS_OVERRIDES: HarnessOverride[] = [
  {
    id: "claude", docsUrl: "https://docs.claude.com/en/docs/claude-code/setup",
    name: "Claude Code",
    brand: "claude",
    families: ["claude"],
    modelSource: "catalog",
    sources: [{ provider: "anthropic", include: ["claude-"], exclude: [DATED, "claude-3"] }],
    // New Claude chats start on the latest Opus at medium effort (Lawrence 2026-10-13).
    defaultModel: "claude-opus-5-5",
    defaultEffort: "medium",
    shortNamePrefix: "Claude ",
    familyNames: { "claude-fable": "Fable", "claude-opus": "Opus", "claude-sonnet": "Sonnet", "claude-haiku": "Haiku" },
    familyAliases: { "claude-fable": "fable", "claude-opus": "opus", "claude-sonnet": "sonnet", "claude-haiku": "haiku" },
  },
  {
    id: "codex", docsUrl: "https://developers.openai.com/codex/cli",
    name: "Codex",
    brand: "openai",
    families: ["codex"],
    modelSource: "catalog",
    sources: [
      { provider: "openai", include: ["gpt-"], exclude: ["gpt-oss", "gpt-realtime", "gpt-image", "gpt-audio", "*-latest", "*-nano", "*-pro"], minReleaseDate: "2026-04-01" },
    ],
    // New Codex chats start on GPT-6.2 Sol at high effort, what `codex` in a terminal runs
    // (cmux#48354, 2026-11-20); other Codex models still start at medium.
    defaultModel: "gpt-6.2-sol",
    defaultEffort: "medium",
    models: { "gpt-6.2-sol": { defaultEffort: "high" } },
    dropEfforts: ["none"],
    familyNames: {
      "gpt-sol": "Sol",
      "gpt-astra": "Astra",
      "gpt-luna": "Luna",
      "gpt-terra": "Terra",
      gpt: "GPT",
      "gpt-codex": "GPT Codex",
      "gpt-mini": "GPT mini",
    },
  },
  { id: "opencode", docsUrl: "https://opencode.ai/docs", name: "OpenCode", brand: "opencode", families: ["opencode"], modelSource: "probe" },
  { id: "pi", docsUrl: "https://github.com/earendil-works/pi", name: "Pi", brand: "pi", families: ["pi"], modelSource: "probe" },
  {
    id: "vercel-ai-gateway", docsUrl: "https://vercel.com/docs/ai-gateway",
    name: "Vercel AI Gateway",
    brand: "vercel",
    families: ["vercel-ai-gateway"],
    modelSource: "catalog",
    sources: [
      {
        provider: "vercel",
        include: ["anthropic/claude-", "openai/gpt-", "google/gemini-", "xai/grok-", "deepseek/", "moonshotai/", "zai/", "alibaba/qwen3-coder"],
        exclude: [DATED, "*-[0-9][0-9][0-9][0-9]", "openai/gpt-oss", "openai/gpt-realtime", "openai/gpt-live", "openai/gpt-image", "openai/gpt-audio", "google/gemini-embedding", ...GATEWAY_VARIANTS],
        minReleaseDate: "2026-01-01",
      },
    ],
    defaultModel: "anthropic/claude-sonnet-5",
    groupByProvider: true,
  },
  {
    // Gemini CLI takes a Gemini API model id (`--model`). Last in the list so a database seeded
    // before it keeps every other harness's position (cx-miuo, migration 20261013040000_model_catalog_gemini_fable).
    id: "gemini", docsUrl: "https://github.com/google-gemini/gemini-cli",
    name: "Gemini CLI",
    brand: "gemini",
    families: ["gemini"],
    modelSource: "catalog",
    sources: [
      {
        provider: "google",
        include: ["gemini-"],
        exclude: ["gemini-embedding", "gemini-omni", "gemini-2.5-computer-use", "*-latest", "*-customtools", "*-live-preview", "*-translate-preview", "*-tts", "*-tts-preview", "*-image", "*-image-preview"],
        minReleaseDate: "2025-06-01",
      },
    ],
    defaultModel: "gemini-3.1-pro-preview",
    runsAnyModel: true,
    // Gemini CLI has no effort setting.
    dropEfforts: ["none", "minimal", "low", "medium", "high", "xhigh", "max"],
    shortNamePrefix: "Gemini ",
    familyNames: { gemini: "Gemini", "gemini-pro": "Pro", "gemini-flash": "Flash", "gemini-flash-lite": "Flash Lite" },
  },
  // Every other harness acpmux runs (discover.rs), so the picker lists them installed or not (Leo
  // 2026-10-26: "show all harnesses, all models (pi, opencode, prime intellect, etc…)").
  { id: "prime", docsUrl: "https://github.com/PrimeIntellect-ai/prime-agent", name: "Prime Intellect", brand: "prime", families: ["prime"], modelSource: "probe" },
  { id: "omp", docsUrl: "https://github.com/can1357/oh-my-pi", name: "oh-my-pi", brand: "omp", families: ["omp"], modelSource: "probe" },
  { id: "grok", name: "Grok", brand: "grok", families: ["grok"], modelSource: "probe" },
  { id: "cursor", name: "Cursor", brand: "cursor", families: ["cursor"], modelSource: "probe" },
  { id: "hermes", docsUrl: "https://github.com/NousResearch/hermes-agent", name: "Hermes Agent", brand: "hermes", families: ["hermes"], modelSource: "probe" },
  { id: "deepseek", name: "DeepSeek", brand: "deepseek", families: ["deepseek"], modelSource: "probe" },
  { id: "openclaw", docsUrl: "https://github.com/openclaw/openclaw", name: "OpenClaw", brand: "openclaw", families: ["openclaw"], modelSource: "probe" },
  { id: "kiro", docsUrl: "https://kiro.dev/docs/cli/acp/", name: "Kiro", brand: "kiro", families: ["kiro"], modelSource: "probe" },
];
