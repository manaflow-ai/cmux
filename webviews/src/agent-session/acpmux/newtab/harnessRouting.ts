// Which agent a new prompt goes to, learned from the person's own picks (Lawrence 2026-12-05: "if
// you wrote a prompt and manually changed it to Claude because you like Claude for these types of
// prompt ... predict that"). A small online logistic model per agent over a prompt's first words,
// its length, whether it holds a link, its folder, the hour and the last pick. Kept in this origin's
// localStorage only: never sent anywhere, bounded in size.
//
// Replay on 3,695 first prompts of the person's Claude and Codex chats (time order, predict then
// learn): the last pick alone was right 81.7%, this model 86.9% (plans/cmux-next/new-tab-prediction.md).

/// What the model reads off a prompt besides its text.
export type RoutingContext = {
  /// The folder the chat starts in.
  cwd?: string;
  /// The agent picked last (the page's default before a prediction).
  last?: string;
  /// Local time of the prompt, ms since 1970.
  now: number;
};

/// The learned weights, by agent then feature, and how many picks were learned.
export type RoutingModel = { version: 1; picks: number; weights: Record<string, Record<string, number>> };

export const EMPTY_ROUTING: RoutingModel = { version: 1, picks: 0, weights: {} };

/// The model leads only after this many picks: before, the last pick stands.
export const MIN_PICKS = 12;
/// The predicted agent needs this probability to replace the last pick.
export const MIN_CONFIDENCE = 0.6;
/// The most weights kept across agents; the smallest go first.
export const MAX_WEIGHTS = 3000;
const LEARNING_RATE = 0.1;
const L2 = 1e-4;

/// The features a prompt has: up to three first words by place and as a set, a length band, link,
/// pull request, folder name, a 4-hour band and the last pick. Pure.
export function routingFeatures(text: string, context: RoutingContext): string[] {
  const words =
    text
      .toLowerCase()
      .match(/[\p{L}\p{N}_./:-]+/gu)
      ?.slice(0, 3) ?? [];
  const features = ["bias"];
  words.forEach((word, index) => features.push(`w${index}:${word}`, `w:${word}`));
  const length = text.length;
  features.push(`len:${length < 40 ? "s" : length < 200 ? "m" : length < 1000 ? "l" : "xl"}`);
  if (/https?:\/\/|\b[\w-]+\.(com|ai|dev|io|net|org|app)\b/i.test(text)) features.push("url");
  if (/github\.com\/[^\s]+\/pull\/\d+/i.test(text)) features.push("pr");
  const folder = context.cwd?.replace(/\/+$/, "").split("/").pop();
  if (folder) features.push(`cwd:${folder.toLowerCase()}`);
  features.push(`h:${Math.floor(new Date(context.now).getHours() / 4)}`);
  if (context.last) features.push(`last:${context.last}`);
  return features;
}

function scores(model: RoutingModel, agents: readonly string[], features: readonly string[]): Map<string, number> {
  const out = new Map<string, number>();
  for (const agent of agents) {
    const weights = model.weights[agent] ?? {};
    let z = 0;
    for (const feature of features) z += weights[feature] ?? 0;
    out.set(agent, z);
  }
  return out;
}

function probabilities(model: RoutingModel, agents: readonly string[], features: readonly string[]) {
  const z = scores(model, agents, features);
  const top = Math.max(...z.values());
  let sum = 0;
  const exp = new Map<string, number>();
  for (const [agent, value] of z) {
    const e = Math.exp(value - top);
    exp.set(agent, e);
    sum += e;
  }
  return new Map([...exp].map(([agent, e]) => [agent, e / sum]));
}

/// Why the model leans to an agent: the feature that adds most to it over the others.
export type RoutingReason =
  | { kind: "word"; word: string }
  | { kind: "folder"; folder: string }
  | { kind: "link" }
  | { kind: "length"; long: boolean }
  | { kind: "habit" };

/// The model's pick for a prompt: an installed agent other than `context.last`, with its
/// probability and reason, when it is sure enough (MIN_CONFIDENCE, MIN_PICKS). Undefined keeps the
/// last pick. Pure.
// perf-hot: 1ms new-tab-omnibar-keystroke
export function predictHarness(
  model: RoutingModel,
  text: string,
  agents: readonly string[],
  context: RoutingContext,
): { harness: string; confidence: number; reason: RoutingReason } | undefined {
  const prompt = text.trim();
  // Only agents the person has sent prompts to: one never picked has no weights to judge it by.
  const known = agents.filter((agent) => model.weights[agent] !== undefined);
  if (!prompt || model.picks < MIN_PICKS || known.length < 2) return undefined;
  const features = routingFeatures(prompt, context);
  const p = probabilities(model, known, features);
  let harness: string | undefined;
  let confidence = 0;
  for (const [agent, value] of p) {
    if (value > confidence) {
      confidence = value;
      harness = agent;
    }
  }
  if (!harness || harness === context.last || confidence < MIN_CONFIDENCE) return undefined;
  return { harness, confidence, reason: strongest(model, harness, known, features) };
}

function strongest(model: RoutingModel, harness: string, agents: readonly string[], features: readonly string[]) {
  const own = model.weights[harness] ?? {};
  let best: string | undefined;
  let lead = 0;
  for (const feature of features) {
    if (feature === "bias" || feature.startsWith("last:") || feature.startsWith("h:")) continue;
    let other = 0;
    for (const agent of agents) if (agent !== harness) other = Math.max(other, model.weights[agent]?.[feature] ?? 0);
    const margin = (own[feature] ?? 0) - other;
    if (margin > lead) {
      lead = margin;
      best = feature;
    }
  }
  const first = features.find((feature) => feature.startsWith("w0:"))?.slice(3);
  return reasonOf(best, first);
}

/// The hover's reason for `feature`. A word reason says the prompt starts with it, so only the first word
/// gives one; another word that led reads as "prompts like this".
function reasonOf(feature: string | undefined, first: string | undefined): RoutingReason {
  if (!feature) return { kind: "habit" };
  if (feature.startsWith("w")) {
    const word = feature.slice(feature.indexOf(":") + 1);
    return feature.startsWith("w0:") || (feature.startsWith("w:") && word === first)
      ? { kind: "word", word }
      : { kind: "habit" };
  }
  if (feature.startsWith("cwd:")) return { kind: "folder", folder: feature.slice(4) };
  if (feature === "url" || feature === "pr") return { kind: "link" };
  if (feature.startsWith("len:")) return { kind: "length", long: feature === "len:l" || feature === "len:xl" };
  return { kind: "habit" };
}

/// The model after the person sent `text` to `harness`: one gradient step per installed agent,
/// then the smallest weights dropped past MAX_WEIGHTS. Pure: returns a new model.
export function learnHarness(
  model: RoutingModel,
  text: string,
  harness: string,
  agents: readonly string[],
  context: RoutingContext,
): RoutingModel {
  const prompt = text.trim();
  if (!prompt || !harness) return model;
  const known = agents.includes(harness) ? agents : [...agents, harness];
  const features = routingFeatures(prompt, context);
  const p = probabilities(model, known, features);
  const weights: RoutingModel["weights"] = { ...model.weights };
  for (const agent of known) {
    const gradient = (agent === harness ? 1 : 0) - (p.get(agent) ?? 0);
    const row = { ...weights[agent] };
    for (const feature of features) {
      const w = row[feature] ?? 0;
      row[feature] = w + LEARNING_RATE * (gradient - L2 * w);
    }
    weights[agent] = row;
  }
  return { version: 1, picks: model.picks + 1, weights: pruned(weights) };
}

function pruned(weights: RoutingModel["weights"]): RoutingModel["weights"] {
  const all: [string, string, number][] = [];
  for (const [agent, row] of Object.entries(weights))
    for (const [feature, w] of Object.entries(row)) all.push([agent, feature, w]);
  if (all.length <= MAX_WEIGHTS) return weights;
  all.sort((a, b) => Math.abs(b[2]) - Math.abs(a[2]));
  const kept: RoutingModel["weights"] = {};
  for (const [agent, feature, w] of all.slice(0, MAX_WEIGHTS)) (kept[agent] ??= {})[feature] = w;
  return kept;
}

const KEY = "cmux.agentPane.harnessRouting";

type Store = { getItem(name: string): string | null; setItem(name: string, value: string): void };

function pageStore(): Store | undefined {
  try {
    return typeof localStorage === "undefined" ? undefined : localStorage;
  } catch {
    return undefined;
  }
}

/// The model kept on this Mac, or an empty one (none yet, no storage, another build's shape).
export function readRouting(store: Store | undefined = pageStore()): RoutingModel {
  try {
    const value = JSON.parse(store?.getItem(KEY) ?? "null") as Partial<RoutingModel> | null;
    if (!value || value.version !== 1 || typeof value.picks !== "number" || typeof value.weights !== "object")
      return EMPTY_ROUTING;
    const weights: RoutingModel["weights"] = {};
    for (const [agent, row] of Object.entries(value.weights ?? {})) {
      if (!row || typeof row !== "object") continue;
      const clean: Record<string, number> = {};
      for (const [feature, w] of Object.entries(row))
        if (typeof w === "number" && Number.isFinite(w)) clean[feature] = w;
      weights[agent] = clean;
    }
    return { version: 1, picks: value.picks, weights: pruned(weights) };
  } catch {
    return EMPTY_ROUTING;
  }
}

export function writeRouting(model: RoutingModel, store: Store | undefined = pageStore()): void {
  try {
    store?.setItem(KEY, JSON.stringify(model));
  } catch {
    // A full or refused store: this page keeps the model, the next starts from the last one kept.
  }
}
