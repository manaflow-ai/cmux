import { hasAgentMark, knownMark } from "../../shared/AgentMark";
import { agentBrand } from "../../shared/agentBrands.generated";
import { harnessLabel, runModel } from "../subagents/agentRuns";

/// The harness whose mark a sender draws: the listed chat's, else the one the message names (acpmux's
/// bound `fromHarness`), the first of them with a mark today, else that harness id itself, so a
/// profile icon that arrives later still replaces the fallback. Never one guessed from the sender's
/// name: a Codex lane called `claude-…` drew Claude's mark (cmux#30247). With neither, undefined,
/// and the line draws the neutral agent glyph.
export function senderHarness(listed: string | undefined, named: string | undefined): string | undefined {
  return knownMark(listed, named, listed ?? named);
}

/// Model names whose maker the brand catalog does not read from the id's first word.
const MODEL_MAKERS: readonly (readonly [RegExp, string])[] = [
  [/^(opus|sonnet|haiku|fable)\b/, "claude-model"],
  [/^(gpt|o\d|chatgpt|codex)\b/, "openai"],
];

/// A model draws its maker's mark, not an agent's: an id the catalog reads as Claude Code
/// ("claude-opus-5-5") is a Claude model, drawn as `claude-model` (the spark), because the id `claude`
/// is the agent, which draws Claude Code's mark while official agent icons are on. A Codex id
/// ("codex-mini") already reads as OpenAI's.
const MAKER_OF_AGENT_MARK: Readonly<Record<string, string>> = { claude: "claude-model" };

/// The mark of the model a sender runs (the listed chat's, else the one the message names), for a
/// sender whose harness has no mark: a model id ("claude-opus-5-5", "gpt-6.1-sol",
/// "openrouter/x-ai/grok-5") names its maker. Undefined when no model is known or its maker has no
/// mark (Leo, 2026-11-30, on received lines drawing the generic sparkle: "we might want to just show
/// the model logo icon instead").
export function modelMark(model: string | undefined): string | undefined {
  const id = model?.trim().toLowerCase();
  if (!id) return undefined;
  const last = id.split("/").filter(Boolean).at(-1) ?? id;
  for (const candidate of [id, last]) {
    const brand = agentBrand(candidate);
    if (brand) return MAKER_OF_AGENT_MARK[brand] ?? brand;
  }
  const word = last.split(/[\s:]/)[0] ?? last;
  for (const [pattern, maker] of MODEL_MAKERS) if (pattern.test(word)) return maker;
  return undefined;
}

/// The mark a sender's line draws: its harness's when that has one, else its model's maker's, else
/// the harness id (the neutral glyph unless a profile icon arrives later).
export function senderMarkHarness(harness: string | undefined, model: string | undefined): string | undefined {
  if (hasAgentMark(harness)) return harness;
  return modelMark(model) ?? harness;
}

/// What a sender runs on, for its line's hover: "Codex · gpt-6.1-sol high", its harness's name, then
/// its model and effort (a listed chat's, else the ones the message names), each only when known
/// (Leo, 2026-10-28: "when you hover over the button, it should be able to tell you, like, a bit
/// more metadata. Like, at the very least tell you what model did it, what effort level").
export function senderAbout(
  harness: string | undefined,
  listed: { model?: string; effort?: string } | undefined,
  named: { model?: string; effort?: string },
): string | undefined {
  const model = runModel({ model: listed?.model ?? named.model, effort: listed?.effort ?? named.effort });
  return [harness && harnessLabel(harness), model].filter(Boolean).join(" · ") || undefined;
}

/// A sender's name as its line shows it beside its machine: a peer's chat comes named
/// `<machine>/<name>` (acpmux hub/peers.rs), and the line names the machine after the name already,
/// so the name drops that prefix: "merge-timeout · lane-vm-01", never "lane-vm-01/merge-timeout ·
/// lane-vm-01" (Leo, 2026-11-02, on that line: "these tool call spacing things are still weird").
export function senderLabel(name: string, host: string | undefined): string {
  const prefix = host ? `${host}/` : "";
  return prefix && name.toLowerCase().startsWith(prefix.toLowerCase()) && name.length > prefix.length
    ? name.slice(prefix.length)
    : name;
}
