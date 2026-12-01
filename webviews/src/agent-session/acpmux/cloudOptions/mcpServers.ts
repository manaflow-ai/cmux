// The MCP servers a Cloud chat may get (the composer's Cloud options, McpSection.tsx): cmux's own hosted
// tools (`cmux-hosted`: GitHub through the cmux connectors, cmux Cloud's tools) and each remote MCP server
// the account connected (cmux platform `/v1/mcp-servers`).
//
//   cloudMachine.mcpServers  {}  -> { available, builtin: "cmux-hosted", servers: [{ id, name, title, owner?, tools? }] }
//
// (Swift AgentPaneCloudMcpServers.swift, from `cmux mcp-servers catalog --json`.) The choice is a list of ids:
// `undefined` means every server (no filter, as before); the start passes it to the chat as the session env
// `CMUX_HOSTED_MCP_SERVERS` (acpmux hosted_mcp_select.rs), which narrows the hosted tools the chat is offered.
import { postNative } from "../native";

/** cmux's own hosted tools' id in a choice (acpmux `hosted_mcp_select::BUILTIN`). */
export const BUILTIN_MCP_ID = "cmux-hosted";
/** The session env the chosen ids reach the chat as (acpmux `hosted_mcp_select::SESSION_SERVERS_ENV`). */
export const MCP_SERVERS_ENV = "CMUX_HOSTED_MCP_SERVERS";

export type CloudMcpServer = { id: string; name: string; title: string; owner?: "me" | "team"; tools?: number };
export type CloudMcpServers = { available: boolean; servers: CloudMcpServer[] };

const NONE: CloudMcpServers = { available: false, servers: [] };

/** The `cloudMachine.mcpServers` reply as the page keeps it; anything malformed lists none. */
export function mcpServersFromReply(reply: unknown): CloudMcpServers {
  if (!reply || typeof reply !== "object") return NONE;
  const { available, servers } = reply as { available?: unknown; servers?: unknown };
  if (!Array.isArray(servers)) return NONE;
  const rows: CloudMcpServer[] = [];
  const seen = new Set<string>();
  for (const row of servers) {
    if (!row || typeof row !== "object") continue;
    const { id, name, title, owner, tools } = row as Record<string, unknown>;
    if (typeof id !== "string" || !id || id === BUILTIN_MCP_ID || seen.has(id)) continue;
    if (typeof name !== "string" || !name) continue;
    seen.add(id);
    rows.push({
      id,
      name,
      title: typeof title === "string" && title ? title : name,
      ...(owner === "me" || owner === "team" ? { owner } : {}),
      ...(typeof tools === "number" && Number.isFinite(tools) && tools >= 0 ? { tools } : {}),
    });
  }
  return { available: available !== false, servers: rows };
}

type Call = (method: string, params?: Record<string, unknown>) => Promise<unknown>;

/** Reads the account's connected MCP servers; an older app, or a refusal, lists none. */
export function readCloudMcpServers(call: Call = postNative): Promise<CloudMcpServers> {
  return call("cloudMachine.mcpServers", {}).then(mcpServersFromReply, () => NONE);
}

/** Every id a chat could get now: cmux's own tools first, then each listed server. */
export function allMcpIds(listed: CloudMcpServers): string[] {
  return [BUILTIN_MCP_ID, ...listed.servers.map((s) => s.id)];
}

/** Whether `id` is on in `chosen` (`undefined`: everything is on). */
export function mcpOn(chosen: string[] | undefined, id: string): boolean {
  return chosen === undefined || chosen.includes(id);
}

/**
 * The choice after turning `id` on or off. Starting from "everything" (`undefined`), the result names every
 * listed id but the one turned off; a choice that names every listed id again goes back to `undefined`, so a
 * server connected later still reaches the chat the person never narrowed.
 */
export function toggleMcp(
  chosen: string[] | undefined,
  listed: CloudMcpServers,
  id: string,
  on: boolean,
): string[] | undefined {
  const all = allMcpIds(listed);
  const current = chosen ?? all;
  const next = on ? [...new Set([...current, id])] : current.filter((x) => x !== id);
  const ordered = all.filter((x) => next.includes(x));
  return ordered.length === all.length ? undefined : ordered;
}

/**
 * The session env a Cloud start adds for the choice: none for `undefined` (every server), else the ids
 * comma-separated (empty: no hosted MCP server at all).
 */
export function mcpSessionEnv(chosen: string[] | undefined): Record<string, string> {
  return chosen === undefined ? {} : { [MCP_SERVERS_ENV]: chosen.join(",") };
}
