// Debug Settings "Simulate pending harness update" (`agentPane.debug.simulateHarnessUpdate`, DEV
// and NIGHTLY builds; the host sends it with the theme). On, a chat whose agent CLI is current
// still gets the update offer, built from the real changelog: acpmux's newest three versions
// (`_acpmux/harness/changelog {id, from: "0", limit: 3}`), the oldest of them as installed and the
// newest as latest. So the offer, its hover card, the inline changelog and the What's New submenu
// show real entries. Update then runs the real updater, which finds the CLI current and changes
// nothing. A harness acpmux knows no changelog for (or fewer than two versions) is left as it is.
import { useEffect, useState, useSyncExternalStore } from "react";
import type { HarnessHealth } from "./HarnessHealthNotice";
import { readChangelog } from "./harnessUpdates";

let current = false;
const listeners = new Set<() => void>();

/// The host pushed the theme.
export function configureSimulateHarnessUpdate(value: unknown): void {
  const next = value === true;
  if (next === current) return;
  current = next;
  for (const listener of listeners) listener();
}

const subscribe = (listener: () => void) => {
  listeners.add(listener);
  return () => void listeners.delete(listener);
};
const snapshot = () => current;

export const useSimulateHarnessUpdate = (): boolean => useSyncExternalStore(subscribe, snapshot, snapshot);

/// `health` outdated from the oldest of `versions` (newest first) to the newest; undefined for
/// fewer than two.
export function simulatedHealth(health: HarnessHealth, versions: readonly string[]): HarnessHealth | undefined {
  if (versions.length < 2) return undefined;
  const latest = versions[0]!;
  const installed = versions[versions.length - 1]!;
  return {
    ...health,
    version: installed,
    latest,
    outdated: true,
    update: health.update && !health.update.elevated ? health.update : { command: "update", elevated: false },
  };
}

/// `health` as the simulation shows it while the toggle is on, else unchanged. `read` asks acpmux
/// (`_acpmux/harness/changelog`).
export function useSimulatedHealth(
  health: HarnessHealth | undefined,
  read: (id: string, options: { from?: string; limit?: number }) => Promise<unknown>,
): HarnessHealth | undefined {
  const on = useSimulateHarnessUpdate();
  const id = on ? health?.id : undefined;
  const [versions, setVersions] = useState<{ id: string; versions: string[] }>();
  useEffect(() => {
    if (!id) return;
    let live = true;
    read(id, { from: "0", limit: 3 })
      .then((reply) => {
        if (live) setVersions({ id, versions: readChangelog(reply).entries.map((entry) => entry.version) });
      })
      .catch(() => undefined);
    return () => {
      live = false;
    };
  }, [id, read]);
  if (!on || !health || versions?.id !== health.id) return health;
  return simulatedHealth(health, versions.versions) ?? health;
}
