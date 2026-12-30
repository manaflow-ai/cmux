// Cloud options > MCP servers: which MCP servers a Cloud chat gets. cmux's own hosted tools (GitHub through the
// cmux connectors, cmux Cloud's tools) and each remote MCP server the account connected, each with a switch;
// all are on until the person turns one off (mcpServers.ts `toggleMcp`). Adding a server is Settings >
// Integrations > Connections' job: the section links there when the composer wires an opener
// (`setMcpSettingsOpener`).
import { useEffect, useId, useState } from "react";
import { Button } from "../../../ui/Button";
import { Switch } from "../../../ui/Switch";
import { useT } from "../i18n";
import {
  BUILTIN_MCP_ID,
  mcpOn,
  readCloudMcpServers,
  toggleMcp,
  type CloudMcpServer,
  type CloudMcpServers,
} from "./mcpServers";
import { useMcpSettingsOpener } from "./mcpSettingsOpener";
import type { CloudOptionsSectionProps } from "./types";
import "./mcpSection.css";

const EMPTY_SERVERS: CloudMcpServer[] = [];
const UNAVAILABLE_SERVERS: CloudMcpServers = { available: false, servers: EMPTY_SERVERS };

export function McpSection({
  value,
  onChange,
  disabled,
  read = readCloudMcpServers,
  bare = false,
}: CloudOptionsSectionProps & {
  /** Tests and galleries: the list read. */
  read?: () => Promise<CloudMcpServers>;
  /** Omit the redundant section heading when rendered inside the MCP servers submenu. */
  bare?: boolean;
}) {
  const t = useT();
  const titleId = useId();
  const open = useMcpSettingsOpener();
  const [listed, setListed] = useState<CloudMcpServers | null>(null);
  useEffect(() => {
    let live = true;
    void read().then((answer) => {
      if (live) setListed(answer);
    });
    return () => {
      live = false;
    };
  }, [read]);
  const servers = listed?.servers ?? EMPTY_SERVERS;
  const teamLabel = servers.length > 0 ? t("cloudOptions.mcp.team") : "";
  const set = (id: string, on: boolean) =>
    onChange({ mcpServers: toggleMcp(value.mcpServers, listed ?? UNAVAILABLE_SERVERS, id, on) });
  return (
    <section
      className="cloud-options-mcp"
      aria-labelledby={bare ? undefined : titleId}
      aria-label={bare ? t("cloudOptions.mcp.title") : undefined}
      data-cloud-options-section="mcp"
    >
      {!bare && (
        <div className="cloud-options-mcp-title" id={titleId}>
          {t("cloudOptions.mcp.title")}
        </div>
      )}
      <Row
        id={BUILTIN_MCP_ID}
        title={t("cloudOptions.mcp.builtin")}
        detail={t("cloudOptions.mcp.builtinDetail")}
        on={mcpOn(value.mcpServers, BUILTIN_MCP_ID)}
        disabled={disabled}
        onToggle={set}
      />
      {servers.map((server) => (
        <Row
          key={server.id}
          id={server.id}
          title={server.title}
          detail={detailOf(server, teamLabel)}
          on={mcpOn(value.mcpServers, server.id)}
          disabled={disabled}
          onToggle={set}
        />
      ))}
      {listed && servers.length === 0 && (
        <div className="cloud-options-mcp-empty" data-mcp-empty="">
          {t("cloudOptions.mcp.none")}
        </div>
      )}
      {open && (
        <Button variant="ghost" size="sm" className="cloud-options-mcp-manage" onClick={open} disabled={disabled}>
          {t("cloudOptions.mcp.manage")}
        </Button>
      )}
    </section>
  );
}

/** The server's line under its title: its name when the title differs, and Team for a team's server. */
function detailOf(server: CloudMcpServer, team: string): string | undefined {
  const name = server.title !== server.name && server.name ? server.name : "";
  const owner = server.owner === "team" && team ? team : "";
  if (name && owner) return `${name} · ${owner}`;
  return name || owner || undefined;
}

function Row({
  id,
  title,
  detail,
  on,
  disabled,
  onToggle,
}: {
  id: string;
  title: string;
  detail?: string;
  on: boolean;
  disabled?: boolean;
  onToggle: (id: string, on: boolean) => void;
}) {
  const labelId = useId();
  return (
    <div className="cloud-options-mcp-row" data-mcp-server={id} data-mcp-on={on ? "" : undefined}>
      <div className="cloud-options-mcp-label">
        <div id={labelId}>{title}</div>
        {detail && <div className="cloud-options-mcp-detail">{detail}</div>}
      </div>
      <Switch
        size="sm"
        aria-labelledby={labelId}
        checked={on}
        disabled={disabled}
        onCheckedChange={(checked) => onToggle(id, checked)}
      />
    </div>
  );
}
