// Session Info's Connectors, drawn by the App (ConnectorsSection.tsx): one row per MCP server the
// chat's harness loaded with its state; a failed one has Reconnect where acpmux reconnects one.
import type { AcpmuxSnapshot } from "../../model";
import type { Translate } from "../../i18n";
import type { NativeInfoActions, NativeInfoRow, NativeInfoSection, NativeInfoTone } from "./model";
import { summarizeConnectors } from "../connectorState";
import { imessageError, type IMessageView } from "../imessage";

type McpServer = NonNullable<NonNullable<AcpmuxSnapshot["summary"]>["mcpServers"]>[number];

export const CONNECTORS_SYMBOL = "puzzlepiece.extension";

const TONES: Record<McpServer["status"], NativeInfoTone> = {
  failed: "failed",
  connected: "done",
  pending: "waiting",
};

export type ConnectorsInput = {
  /// `summary.mcpServers`.
  servers: readonly McpServer[];
  /// `_acpmux/mcp/reconnect` of the server by its name.
  onReconnect?: (server: string) => Promise<unknown>;
  /// The section is unfolded (`sections.connectors`).
  open: boolean;
  /// A Reconnect under way or failed, by server (ReconnectButton's own state, held by the caller).
  reconnecting?: Readonly<Record<string, "reconnecting" | "failed">>;
  imessage?: IMessageView;
  /// A pending server has lasted the shared bound (lasting.ts `useConnectionQuiet`, held by the caller):
  /// until then its row says nothing and the section counts it loaded.
  pendingShown?: boolean;
};

export function connectorsSection(
  input: ConnectorsInput,
  actions: NativeInfoActions,
  t: Translate,
): NativeInfoSection | undefined {
  const { servers, onReconnect } = input;
  if (servers.length === 0 && !input.imessage) return undefined;
  const pendingShown = input.pendingShown ?? true;
  const summary = summarizeConnectors(servers, pendingShown);
  const serverLen = servers.length;
  const reconnecting = input.reconnecting;
  let pendingLabel: string | undefined;
  let connectedLabel: string | undefined;
  let needsReconnectLabel: string | undefined;
  const serverRows: NativeInfoRow[] = [];
  for (let i = 0; i < serverLen; i += 1) {
    const server = servers[i]!;
    const status = server.status;
    if (status === "failed" && onReconnect) {
      const state = reconnecting?.[server.name];
      const busy = state === "reconnecting";
      serverRows.push({
        id: server.name,
        symbol: CONNECTORS_SYMBOL,
        title: server.name,
        tone: TONES.failed,
        buttons: [
          {
            // retry-prompt-ok: reconnecting restarts the MCP server's process or opens its sign-in
            // (OAuth); after a failure it stays Reconnect, never "Try again" (ConnectorsSection.tsx).
            label: t(busy ? "sessionInfo.connectors.reconnecting" : "sessionInfo.connectors.reconnectAction"),
            disabled: busy,
            action: actions.add(`connectors.reconnect:${server.name}`, () => onReconnect(server.name)),
          },
        ],
      });
    } else if (status === "pending") {
      if (pendingShown) {
        if (pendingLabel === undefined) pendingLabel = t("rail.connectorPending");
        serverRows.push({
          id: server.name,
          symbol: CONNECTORS_SYMBOL,
          title: server.name,
          tone: TONES.pending,
          trailing: pendingLabel,
        });
      } else {
        serverRows.push({
          id: server.name,
          symbol: CONNECTORS_SYMBOL,
          title: server.name,
          tone: TONES.pending,
        });
      }
    } else if (status === "failed") {
      if (needsReconnectLabel === undefined) needsReconnectLabel = t("sessionInfo.connectors.needsReconnect");
      serverRows.push({
        id: server.name,
        symbol: CONNECTORS_SYMBOL,
        title: server.name,
        tone: TONES.failed,
        trailing: needsReconnectLabel,
      });
    } else {
      if (connectedLabel === undefined) connectedLabel = t("composer.envConnected");
      serverRows.push({
        id: server.name,
        symbol: CONNECTORS_SYMBOL,
        title: server.name,
        tone: TONES.connected,
        trailing: connectedLabel,
      });
    }
  }
  const imessage = input.imessage;
  let rows: NativeInfoRow[];
  if (imessage) {
    const { data, busy, expanded, perform, toggle } = imessage;
    const button = (action: Parameters<typeof perform>[0], label: string) => ({
      label,
      disabled: busy,
      action: actions.add(`imessage:${action}`, () => perform(action)),
    });
    const connected = data.status === "connected";
    rows = [
      {
        id: "imessage",
        symbol: "message",
        title: "iMessage", // l10n-allow: Apple's invariant product name.
        trailing: connected
          ? (connectedLabel ?? t("composer.envConnected"))
          : data.status !== "not_connected"
            ? t("imessage.setup")
            : undefined,
        action: connected ? actions.add("imessage:toggle", toggle) : undefined,
        buttons: data.status === "not_connected" ? [button("connect", t("imessage.connect"))] : undefined,
      },
    ];
    // A read that keeps failing is asked again on its own (imessage.ts): one quiet line past the
    // deadline, no button. An error the person can act on (open Messages, Connect again) shows at once.
    if (data.error)
      rows.push({
        id: "imessage:error",
        title: imessageError(data.error, t),
        tone: "failed",
        indent: 1,
      });
    else if (imessage.stillTrying)
      rows.push({ id: "imessage:stillTrying", title: t("imessage.stillTrying"), indent: 1, tone: "muted" });
    if (data.status === "needs_full_disk_access")
      rows.push({
        id: "imessage:disk",
        title: t("imessage.diskHelp"),
        indent: 1,
        buttons: [
          button("full_disk_access", t("imessage.grantDisk")),
          button("disconnect", t("permission.feedbackCancel")),
        ],
      });
    if (data.status === "needs_automation")
      rows.push({
        id: "imessage:automation",
        title: t("imessage.automationHelp"),
        indent: 1,
        buttons: [
          button("automation", t("imessage.allowMessages")),
          button("skip_automation", t("question.skip")),
          button("disconnect", t("permission.feedbackCancel")),
        ],
      });
    if (connected && expanded) {
      rows.push({
        id: "imessage:consent",
        title: t("imessage.sendClick"),
        indent: 1,
        tone: "muted",
      });
      rows.push({ id: "imessage:threads", title: t("imessage.contactsGroups"), indent: 1 });
      const threads = data.threads;
      for (let i = 0; i < threads.length; i += 1) {
        const thread = threads[i]!;
        rows.push({
          id: `imessage:thread:${thread.chat_id}`,
          title: thread.title || thread.participants.join(", "),
          symbol: thread.is_group ? "person.2" : "person",
          indent: 1,
        });
      }
      if (!busy && !data.error && threads.length === 0)
        rows.push({
          id: "imessage:empty",
          title: t("imessage.noThreads"),
          indent: 1,
          tone: "muted",
        });
      const disconnectButtons = !data.sends_enabled
        ? [button("automation", t("imessage.allowMessages")), button("disconnect", t("imessage.disconnect"))]
        : [button("disconnect", t("imessage.disconnect"))];
      rows.push({
        id: "imessage:disconnect",
        title: "",
        indent: 1,
        buttons: disconnectButtons,
      });
    }
    for (let i = 0; i < serverLen; i += 1) rows.push(serverRows[i]!);
  } else {
    rows = serverRows;
  }
  return {
    id: "connectors",
    group: "about",
    title: t("rail.connectors"),
    symbol: CONNECTORS_SYMBOL,
    // The harness inventory, not provider auth: a loaded MCP server is not proof its account is
    // usable, so it never reads as a green connected count (connectorState.ts).
    meta:
      servers.length === 0 && imessage
        ? imessage.data.status === "connected"
          ? t("rail.connected", { count: 1 })
          : t("imessage.connect")
        : summary.kind === "reconnect"
          ? t("sessionInfo.connectors.reconnect", { count: summary.count })
          : summary.kind === "connecting"
            ? t("sessionInfo.connectors.connecting", { count: summary.count })
            : t("sessionInfo.connectors.loaded", { count: summary.count }),
    open: input.open,
    foldable: true,
    reorderable: true,
    rows,
  };
}
