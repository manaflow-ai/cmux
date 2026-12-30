/**
 * Where a machine is in the mesh hub's list (GET /v1/mesh/sessions), the list a computer reads to tell a paused machine
 * from a deleted one: `daemons` holds the live ones, `asleep` the caller's own that are paused or off. A deleted machine
 * is in neither, so a client may drop it with its chats. The journey pauses and deletes its own machine and reads it here.
 */
export type MeshPlace = "awake" | "asleep" | "gone" | "untold";

/** The list is read on staging only: production's journey makes no call it did not make before. */
export const readsMachineList = (backend: string): boolean => backend === "staging";

type MeshRow = { daemonId?: unknown; host?: unknown };
const rows = (value: unknown): MeshRow[] => (Array.isArray(value) ? value : []);

/** The live daemon of the machine that calls itself `host`, or null. */
export function meshDaemonOf(list: any, host: string): string | null {
  const row = rows(list?.daemons).find((d) => d.host === host);
  return typeof row?.daemonId === "string" ? row.daemonId : null;
}

/** `untold`: not live, and the hub sent no `asleep` list, so nothing says whether the machine sleeps or is deleted. */
export function meshPlace(list: any, daemon: string): MeshPlace {
  if (rows(list?.daemons).some((d) => d.daemonId === daemon)) return "awake";
  if (!Array.isArray(list?.asleep)) return "untold";
  return rows(list.asleep).some((d) => d.daemonId === daemon) ? "asleep" : "gone";
}

export type MeshWait = { place: MeshPlace; ms: number; reads: number };

/**
 * Reads the list until the daemon is in `want`, or throws with every place it was seen in. `never`: a place that may not
 * show on the way (a paused machine that is gone for one read is dropped from a list with its chats).
 */
export async function waitMeshPlace(
  read: () => Promise<unknown>,
  daemon: string,
  want: MeshPlace,
  budgetMs: number,
  opts: { never?: MeshPlace; pollMs?: number; sleep?: (ms: number) => Promise<unknown>; now?: () => number } = {},
): Promise<MeshWait> {
  const now = opts.now ?? Date.now;
  const sleep = opts.sleep ?? ((ms: number) => new Promise((done) => setTimeout(done, ms)));
  const t0 = now();
  const seen: MeshPlace[] = [];
  for (let reads = 1; ; reads++) {
    const place = meshPlace(await read(), daemon);
    if (seen.at(-1) !== place) seen.push(place);
    if (place === want) return { place, ms: now() - t0, reads };
    if (place === opts.never) throw new Error(`the machine was ${place} in the hub's list while it had to become ${want} (seen: ${seen.join(", ")})`);
    if (now() - t0 >= budgetMs) throw new Error(`the machine is not ${want} in the hub's list after ${Math.round((now() - t0) / 1000)} s (seen: ${seen.join(", ")})`);
    await sleep(opts.pollMs ?? 3_000);
  }
}
