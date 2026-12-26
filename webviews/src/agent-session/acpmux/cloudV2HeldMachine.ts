/// New Cloud Workspace (the app's `newCloudWorkspace`): the Cloud v2 machine its first chat starts on. The app hands it
/// with the handshake (`pickCloudMachine`, beside `pickCloud`); it is held here until the page takes its Cloud pick
/// (App.tsx `takeCloudPick`), then becomes the machine list's pick (cloudV2Machines.ts `setCloudV2MachinePick`), as a
/// pick of that machine in the composer's machine list would be.
import { setCloudV2MachinePick, type CloudV2MachinePick } from "./cloudV2Machines";

let held: CloudV2MachinePick | undefined;

/// Holds the handshake's `pickCloudMachine` when it names a machine (`{id, name}`, both non-empty); anything else
/// holds nothing. True when one is held.
export function holdCloudV2Machine(value: unknown): boolean {
  const { id, name } = (value ?? {}) as Record<string, unknown>;
  if (typeof id !== "string" || !id || typeof name !== "string" || !name) return false;
  held = { id, name };
  return true;
}

/// The held machine becomes the next Cloud v2 start's machine, once; nothing when none is held.
export function takeHeldCloudV2Machine(): void {
  if (!held) return;
  setCloudV2MachinePick(held);
  held = undefined;
}

/// Drops the held machine: the page's Cloud pick was dropped (its chat had already started).
export function dropHeldCloudV2Machine(): void {
  held = undefined;
}
