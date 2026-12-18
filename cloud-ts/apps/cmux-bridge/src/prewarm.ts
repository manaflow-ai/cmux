import type { MachineSize } from "@cloud-ts/protocol";
import type { Capabilities } from "@cloud-ts/protocol/ext/capabilities";

// Prewarm: a standby machine made while the person still writes, so the start that follows takes it and answers
// in seconds (`POST /v1/prewarm {size?, agent?}` on a backend whose capabilities say `features.prewarm`).
//
// A hint and nothing more. A backend without the route, a plan that refuses, a network that fails: none is said
// to anyone, because the start itself says what is wrong when it comes. The backend keeps a standby ten minutes
// and a repeat renews it, so one target is asked at most every PREWARM_EVERY_MS however often a draft says so.

export const PREWARM_EVERY_MS = 5 * 60_000;
/** How long "this backend has no prewarm" (or could not say) is believed before it is asked again. */
export const PREWARM_OFF_MS = 5 * 60_000;

/** How long a draft's ask waits for the backend to have it before it is answered anyway. */
export const PREWARM_ASK_WAIT_MS = 8_000;

export type PrewarmTarget = { size?: MachineSize; agent?: string };
export type PrewarmState = "made" | "starting" | "ready" | "off" | "refused" | "failed" | "recent";
export type PrewarmAnswer = { state: PrewarmState; code?: string; machineId?: string };

type Caller = { call<T>(method: string, path: string, body?: unknown): Promise<T> };

const SIZES = new Set(["sm", "md", "lg", "xl", "2xl"]);

/** `<size>:<agent>`, either part empty (`cloud_prewarm`'s value): only a size and an agent name, nothing else. */
export function prewarmTarget(value: string): PrewarmTarget {
  const [size = "", agent = ""] = value.trim().split(":");
  return {
    ...(SIZES.has(size) ? { size: size as MachineSize } : {}),
    ...(/^[a-z][a-z0-9-]{0,31}$/.test(agent) ? { agent } : {}),
  };
}

export class Prewarmer {
  private offered?: { at: number; on: Promise<boolean> };
  private readonly asked = new Map<string, number>();

  constructor(
    private readonly client: Caller,
    private readonly log: (line: string) => void = () => {},
    private readonly now: () => number = Date.now,
  ) {}

  /** Whether the backend makes standbys, read once and kept; a "no" or a failed read is asked again after PREWARM_OFF_MS. */
  private supported(): Promise<boolean> {
    const at = this.now();
    if (this.offered && at - this.offered.at < PREWARM_OFF_MS) return this.offered.on;
    const on = this.client.call<Capabilities>("GET", "/v1/capabilities").then(
      (caps) => caps?.features?.prewarm === true,
      () => false,
    );
    const kept = { at, on };
    this.offered = kept;
    // A "yes" is kept for the life of the process.
    void on.then((yes) => {
      if (yes && this.offered === kept) kept.at = Number.POSITIVE_INFINITY;
    });
    return on;
  }

  /** Ask for a standby for `target`. Never throws: the answer's `state` says what happened. `force`: ask even if just asked. */
  async warm(target: PrewarmTarget, force = false): Promise<PrewarmAnswer> {
    const key = `${target.size ?? ""}:${target.agent ?? ""}`;
    const at = this.now();
    const last = this.asked.get(key);
    if (!force && last !== undefined && at - last < PREWARM_EVERY_MS) return { state: "recent" };
    if (!(await this.supported())) return { state: "off" };
    this.asked.set(key, at);
    try {
      const said = await this.client.call<{ state?: string; machineId?: string; machine?: { id?: string } }>("POST", "/v1/prewarm", target);
      const state = said?.state === "made" || said?.state === "starting" || said?.state === "ready" ? said.state : "starting";
      const machineId = said?.machineId ?? said?.machine?.id;
      this.log(`prewarm ${key}: ${state}`);
      return { state, ...(machineId ? { machineId } : {}) };
    } catch (e) {
      // Refused or failed: the next intent may ask again at once, and the start says what is wrong.
      this.asked.delete(key);
      const code = (e as { refusal?: { code?: unknown } }).refusal?.code;
      const status = (e as { status?: unknown }).status;
      this.log(`prewarm ${key}: not made (${typeof code === "string" ? code : (e as Error).message})`);
      return typeof status === "number" && status >= 400 && status < 500
        ? { state: "refused", ...(typeof code === "string" ? { code } : {}) }
        : { state: "failed" };
    }
  }
}
