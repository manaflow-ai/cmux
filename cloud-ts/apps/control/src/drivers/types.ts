import type { MachineSize } from "@cloud-ts/protocol";

/** What the machine agent needs to dial home. Passed to the machine at boot. */
export type MachineBoot = {
  machineId: string;
  token: string;
  controlUrl: string; // ws(s)://…/v1/machine
  warm: string; // CLOUD_TS_WARM, e.g. "claude:1"
};

/**
 * A machine provider. The control plane owns machine state; a driver only turns provider
 * calls into "a machine agent will dial in". Every method is idempotent on the provider id.
 */
export interface MachineDriver {
  readonly name: string;
  create(opts: { size: MachineSize; boot: MachineBoot; snapshot?: string }): Promise<{ providerId: string }>;
  pause(providerId: string): Promise<void>;
  resume(providerId: string, boot: MachineBoot): Promise<void>;
  snapshot(providerId: string): Promise<{ snapshotId: string }>;
  destroy(providerId: string): Promise<void>;
}
