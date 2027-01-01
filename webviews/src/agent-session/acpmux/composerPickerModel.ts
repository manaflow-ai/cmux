import type React from "react";
import type { StringKey } from "./i18n";
import { CLAUDE_STDIO_KIND } from "./modelPickerModel";

/// Picker copy. English defaults until the host passes localized labels, as the rest of the pane does today.
export const PICKER_LABELS = {
  model: "picker.model",
  mode: "picker.mode",
  /// The access chip's tooltip: what the control is (a tester asked what the shield chip does).
  modeHelp: "picker.modeHelp",
  /// A mode the agent or the organization's managed settings refused.
  modeRefused: "picker.modeRefused",
  effort: "picker.effort",
  plan: "picker.plan",
  build: "picker.build",
  fullAccessWarning: "picker.fullAccessWarning",
  /// A full-access row while MDM or a team policy keeps full access off (#23322).
  fullAccessManaged: "picker.fullAccessManaged",
  /// The one cmux name for every harness's full-access mode (Claude Code's Bypass permissions, Codex's Full access).
  fullAccess: "picker.fullAccess",
  /// The chip of a chat whose acpmux policy answers every prompt (approve-all) in a mode that asks:
  /// not "Full access", which names the harness modes that never ask.
  approvesAll: "picker.approvesAll",
  approvesAllDetail: "picker.approvesAllDetail",
  /// `{percent}` is the share of the context window used.
  context: "picker.context",
} as const satisfies Record<string, StringKey>;

/// A model and effort the viewer used, kept per viewer so the menu can offer it as one click.
export type Combo = { harness: string; model: string; effort?: string; effortName?: string };
/// A combo counts as used once it has held this long: model and effort land in separate updates.
export const RECENT_SETTLE_MS = 1500;
const RECENTS_KEY = "cmux.acpmux.recentModels";

let cachedRecents: { raw: string | null; list: readonly Combo[] } | undefined;

/// The viewer's recent combos, newest first. Storage can be missing or blocked; then there are none.
export function loadRecents(): Combo[] {
  try {
    const raw = localStorage.getItem(RECENTS_KEY);
    if (cachedRecents && cachedRecents.raw === raw) return cachedRecents.list.slice();
    if (raw === null) {
      cachedRecents = { raw: null, list: [] };
      return [];
    }
    const value: unknown = JSON.parse(raw);
    const list = Array.isArray(value)
      ? value.filter(
          (combo): combo is Combo =>
            typeof combo?.harness === "string" &&
            typeof combo.model === "string" &&
            (combo.effort === undefined || typeof combo.effort === "string") &&
            (combo.effortName === undefined || typeof combo.effortName === "string"),
        )
      : [];
    cachedRecents = { raw, list };
    return list.slice();
  } catch {
    return [];
  }
}

/// Puts `combo` first, once, and keeps the list short. Saving is best effort.
/// It builds on what is stored now, so another pane's newer combos aren't written over.
const comboKey = (other: Combo): string => `${other.harness}\u0000${other.model}\u0000${other.effort ?? ""}`;

export function rememberCombo(recents: Combo[], combo: Combo): Combo[] {
  const targetKey = comboKey(combo);
  const stored = loadRecents();
  const known = new Set<string>();
  const merged: Combo[] = [];
  for (let i = 0; i < stored.length; i += 1) {
    const other = stored[i]!;
    const k = comboKey(other);
    if (known.has(k)) continue;
    known.add(k);
    merged.push(other);
  }
  for (let i = 0; i < recents.length; i += 1) {
    const other = recents[i]!;
    const k = comboKey(other);
    if (known.has(k)) continue;
    known.add(k);
    merged.push(other);
  }
  if (merged[0] && comboKey(merged[0]) === targetKey) return merged;
  const next: Combo[] = [combo];
  for (let i = 0; i < merged.length && next.length < 12; i += 1) {
    const other = merged[i]!;
    if (comboKey(other) !== targetKey) next.push(other);
  }
  cachedRecents = undefined;
  try {
    const raw = JSON.stringify(next);
    if (localStorage.getItem(RECENTS_KEY) !== raw) localStorage.setItem(RECENTS_KEY, raw);
    cachedRecents = { raw, list: next };
  } catch {
    // Private windows and blocked storage keep the list for this page only.
  }
  return next;
}

export type Choice = {
  id: string;
  name: string;
  description?: string;
  icon?: React.ReactNode;
  hint?: string;
  /// The verb Return carries out on this row, drawn beside the Return keycap when the row is
  /// highlighted in a Picker with `returnHint` (the composer's +).
  verb?: string;
  /// The level the model recommends (its catalog default): the effort slider marks it.
  recommended?: boolean;
};

/// A menu row's trailing hint is a key ("⌃⌥⌘P", "@", "/"), drawn as the one key hint (ui/KeyHint), or an
/// argument placeholder ("<harness>", "[session-id]"), drawn as text, never as a key.
const MODIFIER_KEY_HINT_RE = /^[⌃⌥⇧⌘]+\S/u;

export function hintIsKey(hint: string): boolean {
  if (hint.length === 1) return true;
  if (hint.length === 2 && (hint.codePointAt(0) ?? 0) > 0xffff) return true;
  return MODIFIER_KEY_HINT_RE.test(hint);
}

/// Plan modes (an id ending in "plan") read and propose without editing; the toggle sits apart from the permission chip.
const PLAN_MODE_RE = /(^|[-_])plan$/i;
const MODE_SEP_RE = /[-_ ]/g;
const WS_SPLIT_RE = /\s+/;
const LEADING_LETTER_RE = /^\p{L}/u;
const CLAUDE_PREFIX_CI_RE = /^claude\s+/i;
const CLAUDE_PREFIX_RE = /^claude\s+/;
const THREE_LETTERS_RE = /\p{L}{3,}/u;

export function isPlan(modeId: string): boolean {
  return PLAN_MODE_RE.test(modeId);
}

// The markers of cmux-tui/spec/full-access-modes.json, the rule acpmux and the app enforce.
const FULL_ACCESS_MARKERS = ["bypass", "fullaccess", "yolo", "dangerous", "autoapprove", "skippermissions", "allowall"];

/// Modes that skip approvals (such as "Full access") draw in the theme's warning color: lowercased,
/// without `-`, `_` or spaces, the id contains a full-access marker.
export function unrestricted(modeId: string): boolean {
  const folded = modeId.toLowerCase().replace(MODE_SEP_RE, "");
  return FULL_ACCESS_MARKERS.some((marker) => folded.includes(marker));
}

/** Send's return glyph (↵) in Claude's look, drawn in Claude Code desktop's proportions: a wider
 *  bar, a taller stem and a fuller arrowhead with a tight corner (Leo 2026-11-02: "our send button i
 *  think can be nicer lokoing ... compared to claude code"). At the composer's 18 px trailing glyph
 *  its ink is about 13 × 12 px, Claude Code's. */
export const RETURN_GLYPH_PATH = "M13.1 3.45v4.1a1.2 1.2 0 0 1-1.2 1.2H2.9M6.7 4.95 2.9 8.75l3.8 3.8";
export const LEVEL_KEYS: Record<string, StringKey> = {
  off: "effort.level.off",
  false: "effort.level.off",
  none: "effort.level.none",
  thinking: "effort.level.thinking",
  true: "effort.level.thinking",
  minimal: "effort.level.minimal",
  low: "effort.level.low",
  medium: "effort.level.medium",
  high: "effort.level.high",
  xhigh: "effort.level.xhigh",
  "extra-high": "effort.level.xhigh",
  max: "effort.level.max",
  ultra: "effort.level.ultra",
  // A new chat that starts on Ultracode (its saved pick); never a level row (reasoningChoices).
  ultracode: "effort.level.ultracode",
};
/// A model's name without its vendor, for the controls row: `short`, the catalog's own short
/// name, when the name ends with it ("Claude Opus 5.5" -> "Opus 5.5"), else the name less a first
/// word its harness's name starts with ("Claude" of "Claude Code"). Undefined when there is
/// nothing to drop, or when what is left would not name the model: a version alone ("4 Neon" of
/// "Gemini 4 Neon", cmux#68790; "4" of "Grok 4") keeps the vendor, whose word is the model's name.
export function shortModelName(name: string, short?: string, harnessName?: string): string | undefined {
  const trimmed = short?.trim();
  if (trimmed && trimmed.length < name.length && name.endsWith(` ${trimmed}`) && namesModel(trimmed)) return trimmed;
  const vendor = harnessName?.trim().split(WS_SPLIT_RE)[0];
  const space = name.indexOf(" ");
  if (!vendor || space <= 0) return undefined;
  const rest = name.slice(space + 1).trim();
  return rest && namesModel(rest) && name.slice(0, space).toLowerCase() === vendor.toLowerCase() ? rest : undefined;
}

/// A shortened model name still names the model when it starts with a letter ("Opus 5.5", "o3"),
/// not a version number.
function namesModel(short: string): boolean {
  return LEADING_LETTER_RE.test(short);
}

/// A catalog short name that still reads as a model's name, else undefined. The catalog strips a
/// harness's vendor word from every name (`shortNamePrefix`), which for Claude leaves "Opus 5.5" but
/// for Gemini leaves a bare number: "Gemini 4 Neon" became "4 Neon" in the picker and the chip
/// (cmux#68789, "where did the Gemini 4 Neon stuff go.. its now 4 Neon, bad"). One that starts with
/// a version number is not a name (`namesModel`): the full name stays.
export function readableShortName(short: string | undefined): string | undefined {
  const trimmed = short?.trim();
  return trimmed && namesModel(trimmed) ? trimmed : undefined;
}

/// The name an alias draws once the release it runs is known: the release's (`release`, "Opus 5.5")
/// when the alias's own name (`name`) is only that release's family ("Opus"), or the family and a
/// variant ("Opus · 1M context" while it runs "Opus 5.5 · 1M context"). The alias's variant stays when
/// the release's name has none ("Opus · 1M context" running "Opus 5.5" is "Opus 5.5 · 1M context").
/// Any other name stays: it says more than the family ("Opus plan · Sonnet execute").
export function aliasNamedAsRelease(name: string, release: string): string {
  const family = modelFamily(release.replace(CLAUDE_PREFIX_CI_RE, ""))?.toLowerCase();
  const variant = name.indexOf("·");
  const head = (variant < 0 ? name : name.slice(0, variant)).trim().toLowerCase().replace(CLAUDE_PREFIX_RE, "");
  if (!family || head !== family) return name;
  return variant > 0 && !release.includes("·") ? `${release} ${name.slice(variant).trim()}` : release;
}

/// A model's family for a narrow controls row: its name's first word ("Opus" of "Opus 5.5") when
/// that word is a name of at least 3 letters and not the whole name. Undefined otherwise.
export function modelFamily(name: string): string | undefined {
  const trimmed = name.trim();
  const first = trimmed.split(WS_SPLIT_RE)[0] ?? "";
  return first !== trimmed && THREE_LETTERS_RE.test(first) ? first : undefined;
}

/// The plain levels a catalog row can list (`PickerModel.efforts`).
const PLAIN_LEVELS = new Set(["off", "none", "thinking", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"]);

/// The Reasoning section's rows: the agent's levels, named by the pane, narrowed to what the
/// running model supports when its catalog row says. The agent-owned default sentinel is omitted,
/// and so are an older acpmux's Ultracode (now its own switch) and Ultrathink (a prompt keyword,
/// not a level).
export function reasoningChoices(
  options: { value: string; name?: string; description?: string }[],
  model: { efforts?: readonly string[]; defaultEffort?: string; own?: { efforts?: true }; noEffort?: true } | undefined,
  t: (key: StringKey) => string,
): Choice[] {
  if (model?.noEffort || (model?.own?.efforts && (model.efforts ?? []).length === 0)) return [];
  const levels = model?.efforts && model.efforts.length > 0 ? new Set<string>(model.efforts) : undefined;
  const offered = options.filter((option) => {
    if (["default", "ultracode", "ultrathink"].includes(option.value)) return false;
    if (!levels) return true;
    return !PLAIN_LEVELS.has(option.value) || levels.has(option.value);
  });
  return offered.map((option) => {
    const key = LEVEL_KEYS[option.value];
    const base: Choice = { id: option.value, name: key ? t(key) : option.name || option.value };
    if (option.value === model?.defaultEffort) base.recommended = true;
    return base;
  });
}

/// Whether a chat takes `effort` once it runs the picked model: a level its effort option offers, or
/// Claude Code's Ultracode, which is no level of that option but rides Extra High through it where the
/// chat offers its switch (`ultracode`, the configOption ComposerPickers draws as its own row).
export function effortTakes(effort: string, offered: readonly string[], ultracode: boolean): boolean {
  return offered.includes(effort) || (effort === "ultracode" && ultracode && offered.includes("xhigh"));
}

/// The reasoning ladder, lowest first: how far apart two levels are when a model lacks one.
/// Off and None are one rung (no reasoning), and so are Thinking (reasoning on, no level) and Low.
const LEVEL_LADDER: readonly (readonly string[])[] = [
  ["off", "none"],
  ["minimal"],
  ["low", "thinking"],
  ["medium"],
  ["high"],
  ["xhigh"],
  ["max"],
  ["ultra"],
];
const rungOf = (level: string) => LEVEL_LADDER.findIndex((rung) => rung.includes(level));

/// The level another model keeps when it lacks the chat's (#48444: model, reasoning and Fast are
/// independent): `now` itself where `levels` has it, else the closest one up or down the ladder. On a
/// tie (Medium onto Low or High) the model's recommended level wins, else the lower one. Ultracode
/// keeps Extra High, the level it rides. Undefined with no `now`, no levels, or a level off the ladder
/// (a harness's own name), where the caller falls back to the model's recommended one.
export function nearestLevel(now: string | undefined, levels: readonly Choice[]): string | undefined {
  if (!now || levels.length === 0) return undefined;
  const wanted = now === "ultracode" ? "xhigh" : now;
  if (levels.some((choice) => choice.id === wanted)) return wanted;
  const at = rungOf(wanted);
  if (at < 0) return undefined;
  let best: { choice: Choice; distance: number; rank: number } | undefined;
  for (const choice of levels) {
    const rank = rungOf(choice.id);
    if (rank < 0) continue;
    const distance = Math.abs(rank - at);
    const better =
      !best ||
      distance < best.distance ||
      (distance === best.distance &&
        (!!choice.recommended === !!best.choice.recommended ? rank < best.rank : !!choice.recommended));
    if (better) best = { choice, distance, rank };
  }
  return best?.choice.id;
}

/// The reasoning/thinking level to carry when selecting `model`: `now` if `model` offers it, else
/// the nearest level on the ladder, else `model.defaultEffort` (e.g. switching from a model with
/// no thinking levels or an off-ladder level). Undefined when `model` has no effort levels.
export function carriedEffortForModel(
  now: string | undefined,
  model: { efforts?: readonly string[]; defaultEffort?: string } | undefined,
): string | undefined {
  if (!model?.efforts?.length) return undefined;
  const efforts = model.efforts;
  const choices: Choice[] = [];
  let recommendedId: string | undefined;
  for (let i = 0; i < efforts.length; i += 1) {
    const id = efforts[i]!;
    if (id === model.defaultEffort) {
      choices.push({ id, name: id, recommended: true });
      if (recommendedId === undefined) recommendedId = id;
    } else {
      choices.push({ id, name: id });
    }
  }
  const current = now && now !== "default" ? now : undefined;
  return nearestLevel(current, choices) ?? model.defaultEffort ?? recommendedId;
}

/// Whether a live session's `model` configOption explicitly lists models and no longer includes
/// `modelId` (e.g. `agy acp` dropped `gemini-4-neon` mid-session after a background model refresh).
/// Switching in place would fail with `Unknown model ID`; holding a same-harness fork lets the
/// next message spawn a fresh process on that model with the transcript carried over.
///
/// `kind` is the harness's (`_acpmux/harnesses`). acpmux's own Claude adapter (`claude-stdio`) starts
/// Claude Code on any model id, and its option lists only aliases and the releases its build knew: a
/// newer release the menu offers (Opus 5.6) is missing there though the chat runs it. A pick of it
/// forked the chat instead of switching it back, so its list never means a model was dropped.
export function sessionDroppedModel(
  modelId: string | undefined,
  configOptions:
    | readonly {
        id: string;
        category?: string | null;
        currentValue?: unknown;
        options?: readonly { value: string }[];
      }[]
    | undefined,
  kind?: string,
): boolean {
  if (!modelId || !configOptions || kind === CLAUDE_STDIO_KIND) return false;
  const option = configOptions.find((candidate) => candidate.category === "model" || candidate.id === "model");
  // The model the session runs was not dropped, listed or not.
  if (!option?.options?.length || option.currentValue === modelId) return false;
  return !option.options.some((choice) => choice.value === modelId);
}
