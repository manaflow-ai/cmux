/**
 * What a cmux Cloud machine exposes off loopback, and whether each exposed endpoint authenticates.
 *
 * The provider firewall is created with no inbound rule, but it is one layer: the session host must
 * still authenticate every link that reaches it. In the trusted-carrier compatibility mode
 * (`--remote-ws-trusted-carrier`, host.json carrier `freestyle-edge`) any peer on a private address
 * that reaches [::]:1337 gets the owner's full authority (terminals, exec, the desktop socket) with no
 * enrollment and no pinned daemon key. A cmux Cloud client never dials 1337 (desktop, terminals and
 * chats ride the relay carrier with an owner-bound grant), so that mode buys nothing and exposes
 * everything to whoever shares the network. The image therefore bakes the enrolled entry
 * (`freestyle-edge-grant`), and this check fails a machine that runs anything else.
 *
 * Rules, each one a problem line when broken:
 * - host.json's remote entry is `{"bind": "[::]:1337", "carrier": "freestyle-edge-grant"}`.
 * - No running session host has `--remote-ws-trusted-carrier` on its command line or
 *   `CMUX_TUI_REMOTE_WS_TRUSTED_CARRIER` truthy in its environment.
 * - Off loopback, TCP listeners are only the session host on 1337 and the processes in
 *   {@link AUTHENTICATED_LISTENERS} (sshd, the git cache, the desktop socket and every other helper
 *   stay on loopback or Unix sockets).
 */
import { HOST_CONFIG_PATH } from "./host-agent";

export const REMOTE_ENTRY_PORT = 1337;
export const EDGE_GRANT_CARRIER = "freestyle-edge-grant";

/**
 * Processes allowed to listen off loopback because every connection must pass their own
 * cryptographic handshake before anything is served. acpmux: the hub carrier's direct and punch
 * listener (cmux-tui acpmux hub_carrier_direct.rs, hub_carrier_punch.rs) runs Noise XX and admits
 * only the node keys the hub's Register ticket names, the same keys the relay admits.
 */
export const AUTHENTICATED_LISTENERS: Readonly<Record<string, string>> = {
  acpmux: "hub carrier direct listener: Noise XX, only the hub's admitted node keys",
};

const SECTION = (name: string) => `echo '--- ${name}'`;

/**
 * Prints the listeners, host.json and each session host's flags, in sections
 * {@link remoteExposureProblems} reads. Runs as root (it reads other users' /proc environ).
 */
export const REMOTE_EXPOSURE_PROBE = [
  SECTION("listen"),
  "ss -Hltnp",
  SECTION("host.json"),
  `cat ${HOST_CONFIG_PATH} 2>/dev/null`,
  SECTION("session-hosts"),
  // One line per remote session host: "<pid> trusted-flag=<0|1> trusted-env=<0|1>".
  `for p in $(pgrep -f 'cmux-tui server start' 2>/dev/null); do ` +
    `tr '\\0' '\\n' 2>/dev/null < /proc/$p/cmdline | grep -qx -- --remote-ws || continue; ` +
    `f=0; tr '\\0' '\\n' 2>/dev/null < /proc/$p/cmdline | grep -qx -- --remote-ws-trusted-carrier && f=1; ` +
    // cmux-tui's own rule (main.rs remote_ws_trusted_carrier_from_env): the trimmed value is 1, true or yes.
    `e=0; tr '\\0' '\\n' 2>/dev/null < /proc/$p/environ | grep -qE '^CMUX_TUI_REMOTE_WS_TRUSTED_CARRIER=[[:space:]]*(1|true|yes)[[:space:]]*$' && e=1; ` +
    `echo "$p trusted-flag=$f trusted-env=$e"; done`,
  SECTION("end"),
].join("; ");

function sections(output: string): Map<string, string[]> {
  const out = new Map<string, string[]>();
  let current: string[] | undefined;
  for (const line of output.split("\n")) {
    const header = /^--- (.+)$/.exec(line.trim());
    if (header) {
      current = [];
      out.set(header[1], current);
      continue;
    }
    if (current && line.trim()) current.push(line);
  }
  return out;
}

/** The local address of one `ss -Hltn[p]` line (`127.0.0.1:22`, `[::1]:22`, `*:1337`, `127.0.0.53%lo:53`). */
function localAddress(line: string): string | undefined {
  const fields = line.trim().split(/\s+/);
  // State Recv-Q Send-Q Local Peer [Process]; ss -H with -l on a single protocol drops nothing else.
  return fields[0] === "LISTEN" ? fields[3] : fields[2];
}

function splitHostPort(address: string): { host: string; port: number } | undefined {
  const at = address.lastIndexOf(":");
  if (at <= 0) return undefined;
  const port = Number(address.slice(at + 1));
  if (!Number.isInteger(port)) return undefined;
  let host = address.slice(0, at);
  if (host.startsWith("[") && host.endsWith("]")) host = host.slice(1, -1);
  host = host.replace(/%.*$/, "");
  return { host, port };
}

function isLoopback(host: string): boolean {
  return host === "::1" || /^127\./.test(host) || host === "::ffff:127.0.0.1";
}

/** The problems in {@link REMOTE_EXPOSURE_PROBE}'s output; empty when the machine exposes only the enrolled entry. */
export function remoteExposureProblems(output: string): string[] {
  const parts = sections(output);
  const problems: string[] = [];
  if (!parts.has("end")) return ["the exposure probe did not finish"];

  const listen = parts.get("listen") ?? [];
  let entryListening = false;
  const allowedPorts = new Map<string, Set<number>>();
  for (const line of listen) {
    const address = localAddress(line);
    const parsed = address ? splitHostPort(address) : undefined;
    if (!parsed) {
      problems.push(`unreadable listener line: ${line.trim()}`);
      continue;
    }
    if (isLoopback(parsed.host)) continue;
    const process = /users:\(\("([^"]+)"/.exec(line)?.[1];
    if (parsed.port === REMOTE_ENTRY_PORT && (process === undefined || process === "cmux-tui")) {
      entryListening = true;
      continue;
    }
    if (process !== undefined && Object.hasOwn(AUTHENTICATED_LISTENERS, process)) {
      // One port each: the hub carrier listener. A second off-loopback port from the same process
      // is another listener (acpmux's WebSocket server with --insecure-network-listen, say).
      const ports = allowedPorts.get(process) ?? new Set<number>();
      ports.add(parsed.port);
      allowedPorts.set(process, ports);
      if (ports.size === 1) continue;
    }
    problems.push(`port ${parsed.port} listens off loopback on ${address}${process ? ` (${process})` : ""}`);
  }

  const hostJson = (parts.get("host.json") ?? []).join("\n").trim();
  let carrier: unknown;
  let bind: unknown;
  try {
    const remoteWs = (JSON.parse(hostJson) as { remoteWs?: { carrier?: unknown; bind?: unknown } }).remoteWs;
    carrier = remoteWs?.carrier;
    bind = remoteWs?.bind;
  } catch {
    problems.push(`${HOST_CONFIG_PATH} is missing or not JSON`);
  }
  if (hostJson && carrier !== EDGE_GRANT_CARRIER) {
    problems.push(`${HOST_CONFIG_PATH} carrier is ${JSON.stringify(carrier)}, want "${EDGE_GRANT_CARRIER}" (trusted carrier grants any private peer full authority)`);
  }
  if (hostJson && bind !== `[::]:${REMOTE_ENTRY_PORT}`) {
    problems.push(`${HOST_CONFIG_PATH} bind is ${JSON.stringify(bind)}, want "[::]:${REMOTE_ENTRY_PORT}"`);
  }

  const hosts = parts.get("session-hosts") ?? [];
  for (const line of hosts) {
    const match = /^(\d+) trusted-flag=([01]) trusted-env=([01])$/.exec(line.trim());
    if (!match) {
      problems.push(`unreadable session host line: ${line.trim()}`);
      continue;
    }
    if (match[2] === "1") problems.push(`session host ${match[1]} runs with --remote-ws-trusted-carrier`);
    if (match[3] === "1") problems.push(`session host ${match[1]} has CMUX_TUI_REMOTE_WS_TRUSTED_CARRIER set`);
  }
  if (entryListening && hosts.length === 0) {
    problems.push(`port ${REMOTE_ENTRY_PORT} listens off loopback but no remote session host was found to check its auth`);
  }
  return problems;
}
