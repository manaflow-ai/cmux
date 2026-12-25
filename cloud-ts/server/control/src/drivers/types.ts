import type { MachineSize } from "@cloud-ts/protocol";

/** What the machine agent needs to dial home. Passed to the machine at boot (env on a VM). */
export type MachineBoot = {
  machineId: string;
  token: string;
  controlUrl: string; // ws(s)://…/v1/machine
  warm: string; // CLOUD_TS_WARM, e.g. "claude:1"
  env?: Record<string, string>; // extra machine env from features (machineEnv hook), e.g. the model route
};

/**
 * Whose machine a call is about, from the machine's stored record. A driver that makes machines on behalf of a
 * person (a hosted platform that bills and limits per account) reads it instead of remembering it: a call made
 * with no request behind it (an idle sweep after a memory drop) still names the owner.
 */
export type MachineOwner = { machineId: string; teamId: string | null; ownerId: string | null };

/** See `MachineDriver.resume`. */
export type ResumeHooks = { started?: (startMs: number) => void };

export type DriverCapabilities = {
  pause: boolean; // keeps memory (resume skips boot)
  snapshot: boolean;
  resize: boolean;
  exec: boolean; // provider-side exec (rescue when the machine agent is down)
  /** Its machines can show a folder of the person's computer as it is read (Linux, with NFSv4 or 9p to mount). */
  linksFolders?: boolean;
  /**
   * The provider pauses a machine by itself when it looks idle, and does not say so: the machine's socket stays
   * open and nothing answers on it. A link that has been quiet is asked before the control plane relies on it,
   * and a machine that does not answer is woken (`resume`).
   */
  pausesIdle?: boolean;
};

/** Where a provider has a machine, and why it failed. */
export type ProviderState = { readonly state: string; readonly error?: { readonly code: string; readonly message: string } };

/**
 * A machine provider. The control plane owns machine state; a driver only turns provider
 * calls into "a machine agent will dial in". Every method is idempotent on the provider id.
 * Optional methods are absent when `capabilities` says so.
 */
export interface MachineDriver {
  readonly name: string;
  readonly capabilities: DriverCapabilities;
  create(opts: { size: MachineSize; boot: MachineBoot; snapshot?: string; owner?: MachineOwner }): Promise<{ providerId: string }>;
  pause(providerId: string, owner?: MachineOwner): Promise<void>;
  /**
   * Wakes the machine and makes sure its agent will dial in. `started`, when the driver can say it, is called the
   * moment the provider has answered the wake (the VM runs), with how long that took: the caller waits for the
   * agent's link from then on, beside whatever else the resume still does (a boot write), not after it.
   */
  resume(providerId: string, boot: MachineBoot, owner?: MachineOwner, o?: ResumeHooks): Promise<void>;
  snapshot(providerId: string, owner?: MachineOwner): Promise<{ snapshotId: string }>;
  deleteSnapshot?(snapshotId: string): Promise<void>;
  resize?(providerId: string, size: MachineSize, owner?: MachineOwner): Promise<void>;
  /**
   * Where the provider has the machine now ("running", "paused", "failed", "gone", ...), without waking it. Undefined
   * when that could not be read. "gone" only for a machine that no longer exists: it is deleted here too. Asked for a
   * machine whose wake or pause a restart of the control plane interrupted.
   */
  state?(providerId: string): Promise<ProviderState | undefined>;
  exec?(providerId: string, cmd: string[], owner?: MachineOwner): Promise<{ code: number | null; stdout: string; stderr: string }>;
  destroy(providerId: string, owner?: MachineOwner): Promise<void>;
  shutdown?(): void;
}
