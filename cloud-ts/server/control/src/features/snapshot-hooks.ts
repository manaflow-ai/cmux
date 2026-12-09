import type { FeatureCtx } from "./types.ts";

// Features that keep something on a machine which must not end up in a snapshot (the person's
// synced GitHub accounts) take it off first. A hook runs before the snapshot and may return
// what to put back after it; a hook that throws refuses the snapshot.

export type SnapshotHook = (machineId: string, ctx: FeatureCtx) => Promise<(() => void) | void>;

/** A feature pushes its hook in `init` (and takes it out in `shutdown`). */
export const snapshotHooks: SnapshotHook[] = [];

/** `control.snapshotMachine` with every hook around it. Every feature that snapshots a machine calls this. */
export async function snapshotMachine(ctx: FeatureCtx, machineId: string): Promise<{ snapshotId: string }> {
  const after: (() => void)[] = [];
  try {
    for (const h of snapshotHooks) {
      const a = await h(machineId, ctx);
      if (a) after.push(a);
    }
    return await ctx.control.snapshotMachine(machineId);
  } finally {
    for (const a of after) a();
  }
}
