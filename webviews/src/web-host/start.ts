// What the web host's page opens at its address (main.ts): one chat, or nothing and why. Apart from
// main.ts so it is read without mounting the pane (test/web-host-route.test.ts).
import { devHostParams } from "../dev-host/host";
import { parseWebRoute, type WebRoute } from "./route";

/// What the page does at `address` (its path and query) with the fragment `hash`: mount the pane on
/// one chat, or show why it opens nothing.
export type WebHostStart =
  | { open: "chat"; route: Extract<WebRoute, { kind: "agent" }> }
  | { open: "nothing"; reason: string };

// The address carries no machine to open (no usable `#endpoint=…&token=…`): a wrong address, not a link that is
// down, so it names what is missing rather than a connection state.
export const NO_MACHINE_REASON = "This address names no machine to open (its #endpoint and token are missing).";

export function webHostStart(address: string, hash: string): WebHostStart {
  const parsed = parseWebRoute(address);
  if (!parsed.ok) return { open: "nothing", reason: `This address names no chat (${parsed.error}).` };
  if (parsed.route.kind === "workspace") return { open: "nothing", reason: "Workspaces don't open on the web yet." };
  if (!devHostParams(hash)) return { open: "nothing", reason: NO_MACHINE_REASON };
  return { open: "chat", route: parsed.route };
}
