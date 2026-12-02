import type { MachineSize } from "@cloud-ts/protocol";

/** What the machine agent needs to dial home. Passed to the machine at boot (env on a VM). */
export type MachineBoot = {
  machineId: string;
  token: string;
  controlUrl: string; // ws(s)://…/v1/machine
  warm: string; // CLOUD_TS_WARM, e.g. "claude:1"
  env?: Record<string, string>; // extra machine env from features (machineEnv hook), e.g. the model route
};

export type DriverCapabilities = {
  pause: boolean; // keeps memory (resume skips boot)
  snapshot: boolean;
  resize: boolean;
  exec: boolean; // provider-side exec (rescue when the machine agent is down)
};

/**
 * A machine provider. The control plane owns machine state; a driver only turns provider
 * calls into "a machine agent will dial in". Every method is idempotent on the provider id.
 * Optional methods are absent when `capabilities` says so.
 */
export interface MachineDriver {
  readonly name: string;
  readonly capabilities: DriverCapabilities;
  create(opts: { size: MachineSize; boot: MachineBoot; snapshot?: string }): Promise<{ providerId: string }>;
  pause(providerId: string): Promise<void>;
  resume(providerId: string, boot: MachineBoot): Promise<void>;
  snapshot(providerId: string): Promise<{ snapshotId: string }>;
  deleteSnapshot?(snapshotId: string): Promise<void>;
  resize?(providerId: string, size: MachineSize): Promise<void>;
  exec?(providerId: string, cmd: string[]): Promise<{ code: number | null; stdout: string; stderr: string }>;
  destroy(providerId: string): Promise<void>;
  shutdown?(): void;
}
