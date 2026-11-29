/**
 * The image's one boot unit, `cmux host run` (plans/cmux-next/vm-image.md 6.3, 11 step 2): the
 * bind agent, the session host supervisor and the Cloud agent role in the Rust binary. It replaces
 * the interim Bun agent (vm-agent.ts) and the shell supervisor (cmux-devbox-boot), with the same
 * file contracts (/var/lib/cmux/bind.json, bound.json, /run/cmux-vm-agent/agent.sock,
 * /etc/cmux/daemon-instance-id, /etc/cmux/bake-instance-id).
 *
 * The session host's remote entry comes only from /etc/cmux/host.json. Cloud machines use the
 * Freestyle edge with enrolled auth (`freestyle-edge-grant`); the file holds no secret. The edge
 * decides reachability and the daemon still requires an enrolled device or an owner-bound grant on
 * every link (remote-exposure.ts says why the trusted-carrier mode is never baked).
 */
import { CURRENT_BIN } from "./lock";

export const HOST_UNIT = "cmux-host.service";
export const HOST_CONFIG_PATH = "/etc/cmux/host.json";
/** The frozen unit command: `<current>/bin/cmux host run`; argv[0] named `cmux` selects the `host` verb. */
export const HOST_RUN = `${CURRENT_BIN}/cmux host run --mode system`;
export const HOST_CLI = `${CURRENT_BIN}/cmux host`;
/**
 * While this file exists the machine's updater role (cmux host update) changes nothing: the bake
 * writes it while the builder runs and removes it at park; the smoke writes it on its clones.
 */
export const SELF_UPDATE_OFF = "/etc/cmux/no-self-update";
/** The Cloud role's log lines (journal of the host unit). */
export const HOST_JOURNAL = `journalctl -m -u ${HOST_UNIT} --no-pager -o cat`;

/** The only API origin each environment may bind to (cmux-host cloud/wire.rs Env::api_origin). */
export const API_ORIGINS = {
  dev: "https://cmux-api-development.debussy.workers.dev",
  stg: "https://cloud-api-staging.cmux.dev",
  prod: "https://cloud-api.cmux.dev",
} as const;

/** ES256 over the UTF-8 message; WebCrypto returns raw r||s (64 bytes), sent base64url (test harness signing). */
export async function signMessage(privateKey: CryptoKey, message: string): Promise<string> {
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, privateKey, new TextEncoder().encode(message));
  return Buffer.from(sig).toString("base64url");
}

/**
 * host.json: edge reachability on the dual-stack wildcard, enrolled auth on every link. Never the
 * trusted-carrier `freestyle-edge`: no cmux Cloud client dials 1337 (they ride the relay carrier
 * with an owner-bound grant), and that mode hands the owner's full authority to any private peer
 * that reaches the port (cmux-host remote_entry.rs, remote-exposure.ts).
 */
/**
 * cmux-host sets this for a Cloud edge entry and cmux-tui bootstraps workspace-1 on it (cmux-host
 * daemon_spec.rs CLOUD_SESSION_BOOTSTRAP_ENV). A pinned build without it would run the enrolled
 * entry with no Cloud bootstrap, so the bake refuses it ({@link hostBuildCheckCommand}).
 */
export const CLOUD_SESSION_BOOTSTRAP_ENV = "CMUX_TUI_CLOUD_SESSION_BOOTSTRAP";

/** Exits nonzero, naming the binary, when the pinned cmux (host) or cmux-tui predates {@link CLOUD_SESSION_BOOTSTRAP_ENV}. */
export function hostBuildCheckCommand(): string {
  return ["cmux", "cmux-tui"].map((name) =>
    `{ grep -qF ${CLOUD_SESSION_BOOTSTRAP_ENV} "$(readlink -f ${CURRENT_BIN}/${name})" || { echo "${CURRENT_BIN}/${name} predates ${CLOUD_SESSION_BOOTSTRAP_ENV}: pin a cmux-tui build that has it (the enrolled entry needs it for the Cloud session bootstrap)" >&2; exit 1; }; }`,
  ).join(" && ");
}

export function hostConfig(): string {
  return `${JSON.stringify({ remoteWs: { bind: "[::]:1337", carrier: "freestyle-edge-grant" } }, null, 2)}\n`;
}

/** The host unit. `extraEnv` (agent tools) reaches the session host and every terminal it creates. */
export function hostUnit(envLines: readonly string[], storePath: string): string {
  return [
    "[Unit]",
    "Description=cmux host: bind agent, session host supervisor and Cloud agent (cmux host run)",
    "After=network.target",
    // Never give up (as acpmux.service): no start limit, 3 s backing off to 60 s.
    "StartLimitIntervalSec=0",
    "",
    "[Service]",
    "Type=simple",
    "User=root",
    // Each terminal host gets its own transient scope (cmux-tui host_scope.rs), so a stop or
    // restart of this unit (which takes the session host with it) keeps every terminal for
    // re-adoption by the next session host.
    "Environment=CMUX_TUI_HOST_SCOPES=systemd",
    // The browser host the session host supervises refuses metadata, link-local and
    // private ranges to every caller (cmux-browser-host egress_scope.rs); the image
    // marker also turns it on, this keeps it on without the marker.
    "Environment=CMUX_BROWSER_HOST_EGRESS=isolated",
    `Environment=PATH=${storePath}`,
    ...envLines,
    `ExecStart=${HOST_RUN}`,
    "Restart=always",
    "RestartSec=3",
    "RestartSteps=5",
    "RestartMaxDelaySec=60",
    "",
    "[Install]",
    "WantedBy=multi-user.target",
    "",
  ].join("\n");
}
