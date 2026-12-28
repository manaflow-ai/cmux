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

/// acpmux's harness id of the bridge a Cloud v2 chat runs on (cloudV2.ts `CLOUD_V2_HARNESS`): cmux's own wiring,
/// no agent the person picked, so nothing names it to them. Where only the harness is known it is the place, never
/// the profile's name ("Cloud V2").
const CLOUD_BRIDGE = "cloud-v2";
const CLOUD_BRIDGE_NAME = "Cloud"; // l10n-allow: the product's name for the place, as KNOWN's names are.

/// The agent's name for a harness id. Variants share their agent's name ("claude-sr" is
/// Claude Code); an unknown id is title-cased ("my-agent" is "My Agent").
export function agentDisplayName(id: string): string {
  if (id === CLOUD_BRIDGE) return CLOUD_BRIDGE_NAME;
  const words = id.split(/[-_\s]+/).filter(Boolean);
  const known = knownAgentName(id);
  if (known) return known;
  return words.map((word) => word[0]!.toUpperCase() + word.slice(1)).join(" ") || id;
}

/// The name of the agent this app knows a harness id or program as ("claude-sr" is Claude Code), or
/// undefined for one it does not know ("cmux", "my-agent").
export function knownAgentName(id: string): string | undefined {
  const key = agentKey(id);
  return key && Object.hasOwn(KNOWN, key) ? KNOWN[key] : undefined;
}

/// The catalog's name when the daemon gave a real one, else the display name for the id.
export function agentName(id: string, name?: string): string {
  // The bridge's profile name ("Cloud V2") is never said: the place is. A name a picker gave its entry (the agent
  // the chat runs, or cmux for the plan's included models) is that entry's.
  if (id === CLOUD_BRIDGE && (!name || name === id || /^cloud[ -]?v2$/i.test(name))) return agentDisplayName(id);
  // cmux is a product name and intentionally stays lowercase in picker copy, even when the endpoint id and
  // catalog name are both `cmux`. Generic unknown ids are title-cased below, but that would turn this brand into
  // "Cmux" and make the local included-inference tab disagree with the Cloud picker.
  if (id === "cmux" && name === id) return name;
  return name && name !== id ? name : agentDisplayName(id);
}

/// The agent a chat runs, by name: what a card, a failure line or the pane's title calls it. A Cloud v2 chat's
/// harness is the bridge, and its model names its agent (`claude/claude-opus-5-5` is Claude Code's): that agent,
/// else "Cloud" while it has said no model. Any other chat: its harness's name (`agentName`).
export function chatAgentName(chat: { harness: string; model?: string | undefined }, name?: string): string {
  if (chat.harness !== CLOUD_BRIDGE) return agentName(chat.harness, name);
  const head = chat.model?.split("/")[0];
  return (head && head !== chat.model ? knownAgentName(head) : undefined) ?? agentDisplayName(CLOUD_BRIDGE);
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
  const real = (models: readonly { id: string; name?: string }[]) => models.some((m) => !isDefaultChoice(m));
  if (!entry || real(entry.models) || real(sessionModels)) return undefined;
  return agentName(entry.id, entry.name);
}

/// acpmux's family of its built-in Chief harness (`cmux chief acp`): the person's Chief, which
/// picks its own model, so its picker offers no model list, refresh or account.
export const CHIEF_FAMILY = "chief";

/// Whether a harness of `family` picks its own model (the Chief).
export function picksOwnModel(family: string | undefined): boolean {
  return family === CHIEF_FAMILY;
}
