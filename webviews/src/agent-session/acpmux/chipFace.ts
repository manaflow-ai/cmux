// Lawrence 2026-11-10, on a composer chip that drew the OpenAI logo beside "Opus 5.5 Medium": "need to
// make this state impossible". The chip's logo, its model's name and its effort are one value, a
// ``ChipFace``, made only here and only from the model the chip names: the logo is that model's own
// provider, read off its id (never its display name, which a live list may shorten, and never the
// harness that runs it: a Codex harness behind a router runs Opus, and Opus is Claude's). Only a chip
// that names no model (a harness still starting, the bare harness name) draws its harness's mark.
// The person, 2026-12-13, on an OpenCode chat drawn with only Claude's logo: "this should show the model
// harness. if im using opencode it should show the opencode logo and then model picker please"; and
// 2026-12-14, on a Grok chat drawn with Grok's logo and Claude's: "there should not be two model pickers
// here please fix this". So the chip draws one logo: the harness that runs the model when another brand
// makes it (OpenCode, Grok on Opus), except Antigravity which uses pure per-model brand icons in the
// composer pill, else the model's own provider (Claude Code on Opus).
import { agentBrand } from "../shared/agentBrand";
import { providerMarkId } from "../shared/harnessIcons";

declare const chipFaceBrand: unique symbol;

/// What the model chip draws: its logo (an AgentMark key), its text and its effort level.
export type ChipFace = {
  readonly mark: string | undefined;
  readonly name: string;
  /// The model the face names, when it names one; its provider chose `mark`.
  readonly model?: string;
  /// The effort level the chip writes after the name ("Medium"), when there is one.
  readonly detail?: string;
  /// The detail's short form for a narrow row ("Med").
  readonly detailShort?: string;
  /// Set when `detail` is the person's own level the model does not offer: why, for the chip's title.
  readonly detailUnfit?: string;
  /// Only `modelFace` and `harnessFace` make a face, so no caller sets a logo by hand.
  readonly [chipFaceBrand]: true;
};

type Detail = { detail?: string; detailShort?: string; detailUnfit?: string };

/// The AgentMark key of the provider whose model `id` is, from the id alone; undefined for a model
/// no known provider makes (a custom harness's own model, "default"). A router prefix
/// ("openrouter/anthropic/claude-opus-5-5", "opencode/gpt-6") is read through to the model's part.
export function providerMark(id: string | undefined): string | undefined {
  if (!id) return undefined;
  const parts = id.toLowerCase().split("/");
  for (let index = parts.length - 1; index >= 0; index -= 1) {
    const mark = markOf(parts[index]!);
    if (mark) return mark;
  }
  return undefined;
}

function markOf(raw: string): string | undefined {
  // "claude-opus-5-5[1m]", "opus[1m]": the bracket names a context size, not a model.
  const id = raw.replace(/\[[^\]]*\]$/, "");
  if (/^(?:anthropic|claude)(?:$|-)/.test(id) || /^(?:opus|sonnet|haiku|fable)(?:$|plan$|[-.\d])/.test(id))
    return "claude";
  if (/^(?:openai|gpt|chatgpt|codex)(?:$|-)/.test(id) || /^o\d+(?:$|-)/.test(id)) return "openai";
  if (/^(?:google|gemini|gemma)(?:$|-)/.test(id)) return "gemini";
  if (/^deepseek(?:$|-)/.test(id)) return "deepseek";
  if (/^(?:mistral|devstral|codestral|magistral|ministral)(?:$|-)/.test(id)) return "mistral";
  if (/^(?:qwen|qwq|alibaba)/.test(id)) return "qwen";
  if (/^(?:meta|meta-llama|llama|muse)(?:$|-)/.test(id)) return "meta";
  if (/^(?:xai|x-ai|grok)(?:$|-)/.test(id)) return "grok";
  if (/^(?:moonshotai|moonshot|kimi)(?:$|-)/.test(id)) return "kimi";
  // The model cmux includes with a plan draws cmux's mark, as its picker entry does (cloudV2Inference.ts
  // INCLUDED_MARK). Never a bare id: a person's own harness may carry it (shared/harnessIcons.ts providerMarkId).
  if (/^particle(?:$|-)/.test(id)) return providerMarkId("cmux");
  return undefined;
}

/// Falls back to a model's display name when its wire id is opaque (e.g. a placeholder id whose
/// display name is "Gemini 3.1 Pro").
function providerMarkFromName(name: string | undefined): string | undefined {
  if (!name) return undefined;
  const first = name.trim().toLowerCase().split(/\s+/)[0];
  return first ? markOf(first) : undefined;
}

/// The face of a chip that names `model` as `name`. Its one logo is `harnessMark` when another brand
/// makes the model (e.g. OpenCode or Grok), except harnesses that show pure per-model brand icons in
/// the composer pill (Antigravity) and same-brand harnesses (Claude Code, Codex); a model no known
/// provider makes takes `harnessMark`.
export function modelFace(model: string, name: string, harnessMark: string | undefined, detail: Detail = {}): ChipFace {
  const provider = providerMark(model) ?? providerMarkFromName(name);
  const useProvider =
    !!provider && (!harnessMark || sameBrand(provider, harnessMark) || usesModelProviderMark(harnessMark));
  return {
    mark: useProvider ? provider : harnessMark,
    name,
    model,
    ...(detail.detail ? { detail: detail.detail } : {}),
    ...(detail.detailShort && detail.detailShort !== detail.detail ? { detailShort: detail.detailShort } : {}),
    ...(detail.detail && detail.detailUnfit ? { detailUnfit: detail.detailUnfit } : {}),
  } as ChipFace;
}

/// Whether two marks draw one logo: Codex's mark is OpenAI's, and a router profile's mark is its family's.
function sameBrand(a: string, b: string): boolean {
  return (agentBrand(a) ?? a) === (agentBrand(b) ?? b);
}

/// Antigravity runs models across providers (Gemini, Claude, GPT/Codex, etc.); in the composer pill,
/// any recognized model draws its own pure model brand icon while harness-only faces and pickers keep
/// the Antigravity icon.
function usesModelProviderMark(harnessMark: string | undefined): boolean {
  return !!harnessMark && (agentBrand(harnessMark) ?? harnessMark) === "antigravity";
}

/// The face of a chip that names no model, only a harness (or a step of its setup): its mark.
export function harnessFace(harnessMark: string | undefined, name: string, detail: Detail = {}): ChipFace {
  return {
    mark: harnessMark,
    name,
    ...(detail.detail ? { detail: detail.detail } : {}),
    ...(detail.detailShort && detail.detailShort !== detail.detail ? { detailShort: detail.detailShort } : {}),
    ...(detail.detail && detail.detailUnfit ? { detailUnfit: detail.detailUnfit } : {}),
  } as ChipFace;
}

/// The face of a chip that names `model` when it knows one, else only its harness.
export function chipFace(
  model: string | undefined,
  name: string,
  harnessMark: string | undefined,
  detail: Detail = {},
): ChipFace {
  return model ? modelFace(model, name, harnessMark, detail) : harnessFace(harnessMark, name, detail);
}
