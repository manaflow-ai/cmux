/**
 * Session Info's connector summary describes the harness inventory, not provider auth.
 * MCP rows come from the attached session's `mcpServers`; a connected row means the harness
 * loaded its server. It does not prove that the provider account or selected resource is usable.
 */
export type ConnectorStatus = "connected" | "pending" | "failed" | string;

export type ConnectorSummary =
  | { kind: "reconnect"; count: number }
  | { kind: "connecting"; count: number }
  | { kind: "loaded"; count: number };

/// `pendingShown`: a server still connecting has lasted the shared bound (lasting.ts `useConnectionQuiet`);
/// until then it counts as loaded, so a server that connects within it never says "connecting".
export function summarizeConnectors(
  servers: readonly { status?: ConnectorStatus }[],
  pendingShown = true,
): ConnectorSummary {
  let failed = 0;
  let pending = 0;
  for (let i = 0; i < servers.length; i += 1) {
    const status = servers[i]!.status;
    if (status === "failed") failed += 1;
    else if (status === "pending") pending += 1;
  }
  if (failed > 0) return { kind: "reconnect", count: failed };
  if (pending > 0 && pendingShown) return { kind: "connecting", count: pending };
  return { kind: "loaded", count: servers.length };
}
