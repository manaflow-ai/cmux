// The model picker's model layer: which provider and family each catalog model
// belongs to, which model a provider or family lands on, and the order a level lists them in.
// Pure functions over the current harness's catalog and the viewer's recents; no React.
import type { Combo } from "./composerPickerModel";

export type CatalogModel = { id: string; name?: string };

export type TaxModel = {
  id: string;
  name: string;
  provider: string;
  family: string;
  /// Version numbers read from the name (else the id), compared newest first.
  version: number[];
  /// Position in the catalog, the tiebreak after the version.
  order: number;
};
export type TaxFamily = { key: string; name: string; provider: string; models: TaxModel[] };
export type TaxProvider = { name: string; families: TaxFamily[]; models: TaxModel[] };
/// The model and effort a pick lands on. No effort means keep whatever the agent runs.
export type Landing = { model: string; effort?: string };
/// What the session runs now; it counts as the most recent use.
export type Current = { model?: string; effort?: string };

const ANTHROPIC = "Anthropic";
const OPENAI = "OpenAI";
const ANTHROPIC_NAME_RE = /^(?:claude\s+)?(opus|sonnet|haiku|fable)\b/i;

const capitalize = (word: string) => (word ? word[0]!.toUpperCase() + word.slice(1) : word);

function isDigit(code: number): boolean {
  return code >= 48 && code <= 57;
}

function isLowerAlpha(code: number): boolean {
  return code >= 97 && code <= 122;
}

function isWordChar(code: number): boolean {
  return (code >= 48 && code <= 57) || (code >= 65 && code <= 90) || (code >= 97 && code <= 122) || code === 95;
}

function isAsciiWs(code: number): boolean {
  return code === 32 || code === 9 || code === 10 || code === 13 || code === 11 || code === 12;
}

function stripRouterPrefix(lowerId: string): string {
  const slash = lowerId.indexOf("/");
  if (slash <= 0) return lowerId;
  for (let i = 0; i < slash; i += 1) {
    const c = lowerId.charCodeAt(i);
    if (!((c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c === 46 || c === 45)) {
      return lowerId;
    }
  }
  return lowerId.slice(slash + 1);
}

function firstToken(text: string): string {
  const len = text.length;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c === 45 || c === 95 || c === 58 || c === 47 || isAsciiWs(c)) {
      return text.slice(0, i);
    }
    if (c >= 128 && /\s/.test(text[i]!)) {
      return text.slice(0, i);
    }
  }
  return text;
}

function matchClaudeFamily(id: string): string | undefined {
  if (!id.startsWith("claude-")) return undefined;
  const len = id.length;
  let pos = 7;
  if (pos >= len) return undefined;
  if (!isLowerAlpha(id.charCodeAt(pos))) {
    while (pos < len) {
      const c = id.charCodeAt(pos);
      if (isDigit(c) || c === 45) pos += 1;
      else break;
    }
    if (pos === 7 || id.charCodeAt(pos - 1) !== 45 || pos >= len || !isLowerAlpha(id.charCodeAt(pos))) {
      return undefined;
    }
  }
  const start = pos;
  pos += 1;
  while (pos < len && isLowerAlpha(id.charCodeAt(pos))) pos += 1;
  return id.slice(start, pos);
}

function matchAnthropicName(name: string): string | undefined {
  if (name.length < 4) return undefined;
  const c0 = name.charCodeAt(0) | 32;
  if (c0 !== 99 && c0 !== 111 && c0 !== 115 && c0 !== 104 && c0 !== 102) return undefined;
  let pos = 0;
  const len = name.length;
  if (
    c0 === 99 &&
    len > 6 &&
    (name.charCodeAt(1) | 32) === 108 &&
    (name.charCodeAt(2) | 32) === 97 &&
    (name.charCodeAt(3) | 32) === 117 &&
    (name.charCodeAt(4) | 32) === 100 &&
    (name.charCodeAt(5) | 32) === 101
  ) {
    const ws = name.charCodeAt(6);
    if (isAsciiWs(ws)) {
      pos = 7;
      while (pos < len && isAsciiWs(name.charCodeAt(pos))) pos += 1;
    } else if (ws >= 128) {
      const fallback = ANTHROPIC_NAME_RE.exec(name);
      return fallback ? capitalize(fallback[1]!.toLowerCase()) : undefined;
    }
  }
  const rem = len - pos;
  if (rem < 4) return undefined;
  const f = name.charCodeAt(pos) | 32;
  if (
    f === 111 &&
    (name.charCodeAt(pos + 1) | 32) === 112 &&
    (name.charCodeAt(pos + 2) | 32) === 117 &&
    (name.charCodeAt(pos + 3) | 32) === 115 &&
    (pos + 4 === len || !isWordChar(name.charCodeAt(pos + 4)))
  ) {
    return "Opus";
  }
  if (
    f === 115 &&
    rem >= 6 &&
    (name.charCodeAt(pos + 1) | 32) === 111 &&
    (name.charCodeAt(pos + 2) | 32) === 110 &&
    (name.charCodeAt(pos + 3) | 32) === 110 &&
    (name.charCodeAt(pos + 4) | 32) === 101 &&
    (name.charCodeAt(pos + 5) | 32) === 116 &&
    (pos + 6 === len || !isWordChar(name.charCodeAt(pos + 6)))
  ) {
    return "Sonnet";
  }
  if (
    f === 104 &&
    rem >= 5 &&
    (name.charCodeAt(pos + 1) | 32) === 97 &&
    (name.charCodeAt(pos + 2) | 32) === 105 &&
    (name.charCodeAt(pos + 3) | 32) === 107 &&
    (name.charCodeAt(pos + 4) | 32) === 117 &&
    (pos + 5 === len || !isWordChar(name.charCodeAt(pos + 5)))
  ) {
    return "Haiku";
  }
  if (
    f === 102 &&
    rem >= 5 &&
    (name.charCodeAt(pos + 1) | 32) === 97 &&
    (name.charCodeAt(pos + 2) | 32) === 98 &&
    (name.charCodeAt(pos + 3) | 32) === 108 &&
    (name.charCodeAt(pos + 4) | 32) === 101 &&
    (pos + 5 === len || !isWordChar(name.charCodeAt(pos + 5)))
  ) {
    return "Fable";
  }
  return undefined;
}

function leadingDigits(text: string, start: number): string | undefined {
  let pos = start;
  while (pos < text.length && isDigit(text.charCodeAt(pos))) pos += 1;
  return pos > start ? text.slice(start, pos) : undefined;
}

/// The provider and family of one model. Known id shapes first (claude-opus-*, gpt-6-*, o3),
/// then the name; anything unknown is the harness's own, in a family named for its first word.
export function classify(model: CatalogModel, harnessName: string): { provider: string; family: string } {
  // Router ids name the vendor first ("z-ai/glm-5.3", "qwen/qwen3.7-flash"): the model part decides.
  const id = stripRouterPrefix(model.id.toLowerCase());
  const name = (model.name || model.id).trim();
  const claude = matchClaudeFamily(id);
  if (claude !== undefined) return { provider: ANTHROPIC, family: capitalize(claude) };
  const anthropicName = matchAnthropicName(name);
  if (anthropicName !== undefined) return { provider: ANTHROPIC, family: anthropicName };

  const c0 = id.length > 0 ? id.charCodeAt(0) : 0;
  if (c0 === 103) {
    // 'g': gpt-oss, gpt-\d+, gemini-\d+, glm
    if (id.startsWith("gpt-oss")) return { provider: OPENAI, family: "gpt-oss" };
    if (id.startsWith("gpt-")) {
      const digits = leadingDigits(id, 4);
      if (digits !== undefined) return { provider: OPENAI, family: `GPT-${digits}` };
    }
    if (id.startsWith("gemini-")) {
      const digits = leadingDigits(id, 7);
      if (digits !== undefined) return { provider: "Google", family: `Gemini ${digits}` };
    }
    if (id.startsWith("glm")) return { provider: "Z.ai", family: "GLM" };
  } else if (c0 === 111) {
    // 'o': o\d+(?:-|$)
    const digits = leadingDigits(id, 1);
    if (digits !== undefined) {
      const after = 1 + digits.length;
      if (after === id.length || id.charCodeAt(after) === 45) {
        return { provider: OPENAI, family: `o${digits}` };
      }
    }
  } else if (c0 === 109) {
    // 'm': mistral, magistral, meta-llama, minimax
    if (id.startsWith("mistral") || id.startsWith("magistral")) {
      return { provider: "Mistral", family: capitalize(firstToken(id)) };
    }
    if (id.startsWith("meta-llama")) return { provider: "Meta", family: "Llama" };
    if (id.startsWith("minimax")) return { provider: "MiniMax", family: "MiniMax" };
  } else if (c0 === 100) {
    // 'd': devstral, deepseek
    if (id.startsWith("devstral")) return { provider: "Mistral", family: capitalize(firstToken(id)) };
    if (id.startsWith("deepseek")) {
      return { provider: "DeepSeek", family: `DeepSeek${firstToken(id).slice(8)}` };
    }
  } else if (c0 === 99) {
    // 'c': codestral
    if (id.startsWith("codestral")) return { provider: "Mistral", family: capitalize(firstToken(id)) };
  } else if (c0 === 113) {
    // 'q': qwen
    if (id.startsWith("qwen")) return { provider: "Qwen", family: capitalize(firstToken(id)) };
  } else if (c0 === 108) {
    // 'l': llama
    if (id.startsWith("llama")) return { provider: "Meta", family: "Llama" };
  } else if (c0 === 107) {
    // 'k': kimi
    if (id.startsWith("kimi")) return { provider: "Moonshot", family: "Kimi" };
  }
  return { provider: harnessName, family: capitalize(firstToken(name)) };
}

function parseIntRun(text: string, start: number, end: number): number {
  if (end - start <= 15) {
    let acc = 0;
    for (let i = start; i < end; i += 1) acc = acc * 10 + (text.charCodeAt(i) - 48);
    return acc;
  }
  return Number(text.slice(start, end));
}

/// The version numbers in a model's name (else its id): "Opus 5.5" is [5, 5], "claude-opus-4-1" [4, 1].
export function versionOf(model: CatalogModel): number[] {
  const name = model.name;
  if (name) {
    const len = name.length;
    for (let i = 0; i < len; i += 1) {
      if (!isDigit(name.charCodeAt(i))) continue;
      const out: number[] = [];
      let pos = i;
      while (true) {
        const start = pos;
        while (pos < len && isDigit(name.charCodeAt(pos))) pos += 1;
        out.push(parseIntRun(name, start, pos));
        if (pos + 1 < len && name.charCodeAt(pos) === 46 && isDigit(name.charCodeAt(pos + 1))) {
          pos += 1;
        } else {
          break;
        }
      }
      return out;
    }
  }
  const id = model.id;
  const out: number[] = [];
  let pos = 0;
  const len = id.length;
  while (pos < len) {
    if (!isDigit(id.charCodeAt(pos))) {
      pos += 1;
      continue;
    }
    const start = pos;
    pos += 1;
    while (pos < len && isDigit(id.charCodeAt(pos))) pos += 1;
    out.push(parseIntRun(id, start, pos));
  }
  return out;
}

/// Newest first: the higher version, then the earlier catalog entry.
export function newestFirst(a: TaxModel, b: TaxModel): number {
  const av = a.version;
  const bv = b.version;
  const length = av.length > bv.length ? av.length : bv.length;
  for (let index = 0; index < length; index += 1) {
    const difference = (bv[index] ?? -1) - (av[index] ?? -1);
    if (difference !== 0) return difference;
  }
  return a.order - b.order;
}

/// The one model of `models` a pick lands on: the current model, else the last used, else the newest.
export function defaultModel(models: TaxModel[], recents: Combo[], current: Current = {}): TaxModel | undefined {
  const count = models.length;
  if (count === 0) return undefined;

  const currentId = current.model;
  if (currentId !== undefined) {
    for (let i = 0; i < count; i += 1) {
      if (models[i]!.id === currentId) return models[i]!;
    }
  }

  const recentCount = recents.length;
  if (recentCount > 0) {
    if (count * recentCount > 64) {
      const byId = new Map<string, TaxModel>();
      for (let i = 0; i < count; i += 1) {
        const model = models[i]!;
        if (!byId.has(model.id)) byId.set(model.id, model);
      }
      for (let i = 0; i < recentCount; i += 1) {
        const id = recents[i]!.model;
        if (id !== undefined) {
          const hit = byId.get(id);
          if (hit) return hit;
        }
      }
    } else {
      for (let i = 0; i < recentCount; i += 1) {
        const id = recents[i]!.model;
        if (id === undefined) continue;
        for (let j = 0; j < count; j += 1) {
          if (models[j]!.id === id) return models[j]!;
        }
      }
    }
  }

  let best = models[0]!;
  for (let i = 1; i < count; i += 1) {
    const candidate = models[i]!;
    if (newestFirst(candidate, best) < 0) best = candidate;
  }
  return best;
}

/// A family's default: the current or last-used model in it, else its newest.
export function familyDefault(family: TaxFamily, recents: Combo[], current: Current = {}): TaxModel | undefined {
  return defaultModel(family.models, recents, current);
}

/// The effort a model lands with: its own current effort, else the one last used with it, else
/// the session's current effort, so a switch keeps the reasoning the viewer runs.
export function effortFor(model: string, recents: Combo[], current: Current = {}): string | undefined {
  if (model === current.model) return current.effort;
  for (let i = 0; i < recents.length; i += 1) {
    const combo = recents[i]!;
    if (combo.model === model && combo.effort) return combo.effort;
  }
  return current.effort;
}

/// The rows a level shows before "More…": the first `shown`, unless only one would be left folded.
export function fold<T>(ranked: T[], shown: number, expanded: boolean): { visible: T[]; hidden: number } {
  if (expanded || ranked.length <= shown + 1) return { visible: ranked, hidden: 0 };
  return { visible: ranked.slice(0, shown), hidden: ranked.length - shown };
}
