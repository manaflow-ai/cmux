// Settings > Agents > Claude Code & Codex (Labs: labs.agentCustomization, off by default). Leo,
// 2026-11-19: "Claude Code, Codex and Rex customization visible in cmux". The card is a shell: each
// part of the agents' own customization is its own section (MCP Servers, Settings, then Hooks; others
// add theirs beside them). Off, it draws nothing, asks the app for nothing, and the page is as before.
//
// MCP Servers come first, right under the cmux Tools group they sit beside. They live here, not on
// Settings > MCP Servers: the Phase 1 overhaul (#71825, 2026-12-01) hid that category, and with it the
// only place the agents' own servers showed, so Labs on drew them nowhere.
import { AGENT_CUSTOMIZATION_LAB } from "../agentConfig";
import { useSettingsSelector } from "../context";
import { valueOf } from "../store";
import { t } from "../strings";
import { AgentHooksSection } from "./AgentHooksSection";
import { AgentMcpServers } from "./AgentMcpServers";
import { AgentSettingsSection } from "./AgentSettingsSection";

/** The Labs switch (schemas/settings/source/labs.json); off, the card draws nothing. */
export { AGENT_CUSTOMIZATION_LAB };

export function AgentCustomizationCard() {
  const on = useSettingsSelector((state) => valueOf(state, AGENT_CUSTOMIZATION_LAB) === true);
  if (!on) return null;
  return (
    <section className="group" data-card="agentCustomization">
      <h3 className="group-title">{t("settingsWindow.agentCustomization.title")}</h3>
      <div className="row-help">{t("settingsWindow.agentConfig.help")}</div>
      <div data-agent-customization-section="mcp">
        <h4 className="group-title">{t("settingsWindow.mcpServers.title")}</h4>
        <AgentMcpServers />
      </div>
      <AgentSettingsSection />
      <AgentHooksSection />
    </section>
  );
}
