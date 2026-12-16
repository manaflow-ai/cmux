// Official agent icons (Settings > Appearance, `appearance.officialAgentIcons`, off by default): Codex
// draws the Codex app's mark and Claude Code its pixel mascot, in place of the OpenAI logo and the
// Claude spark (Austin, 2026-12-15: the Mac keeps the old marks unless a person opts in). The host's
// web theme sets `data-agent-icons="official"` on `<html>` while it is on (WebTheme.swift), so every
// cmux page reads it live; AgentMark redraws when it changes. Only an agent's own ids switch
// (agentBrands.generated.ts AGENT_BRAND_OFFICIAL_LOOKUP): a model's maker (`claude-model`, `openai`)
// keeps its mark either way.

/// The `<html>` attribute the host sets while official agent icons are on.
export const OFFICIAL_AGENT_ICONS_ATTRIBUTE = "data-agent-icons";
/// Its value while on; absent (or anything else) is off.
export const OFFICIAL_AGENT_ICONS_VALUE = "official";

/// Whether this page draws agents' official marks now.
export function officialAgentIcons(): boolean {
  if (typeof document === "undefined") return false;
  return document.documentElement.getAttribute(OFFICIAL_AGENT_ICONS_ATTRIBUTE) === OFFICIAL_AGENT_ICONS_VALUE;
}
