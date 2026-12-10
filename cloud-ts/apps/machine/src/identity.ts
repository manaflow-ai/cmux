// Who this machine is, for the extensions that call the control plane over HTTP (the chunk
// store of moves and folder starts). The agent's identity comes from its environment on a
// local machine, but from a boot file on a machine made from an image, where these variables
// are never set: main.ts keeps this current with whichever it has.

export type ControlIdentity = { machineId: string; token: string; controlUrl: string };

let current: ControlIdentity | null = null;

export function setControlIdentity(i: ControlIdentity | null) {
  current = i ? { machineId: i.machineId, token: i.token, controlUrl: i.controlUrl } : null;
}

/** The identity the agent holds now, else the environment's; throws when there is neither. */
export function controlIdentity(env: Record<string, string | undefined> = process.env): ControlIdentity {
  if (current) return current;
  const { CLOUD_TS_CONTROL: controlUrl, CLOUD_TS_MACHINE_ID: machineId, CLOUD_TS_MACHINE_TOKEN: token } = env;
  if (controlUrl && machineId && token) return { controlUrl, machineId, token };
  throw new Error("this machine does not know its control plane yet (no boot file)");
}

/**
 * The control plane's HTTP base this machine's socket address names: `wss://host/<mount>/v1/machine/<team>` gives
 * `https://host/<mount>`. A hosted control plane is mounted under a path of its host, so the host alone is not it.
 */
export function controlHttpBase(controlUrl: string): string {
  const u = new URL(controlUrl);
  const at = u.pathname.indexOf("/v1/machine");
  return `${u.protocol === "wss:" ? "https:" : "http:"}//${u.host}${at > 0 ? u.pathname.slice(0, at) : ""}`;
}
