/// A new Cloud chat's environments, listed in the composer's folder menu (FolderPopover `sources.environments`),
/// never in a chip of their own (Austin, 2026-12-04, cmux#74463: "Never show a separate environment/settings chip
/// like that in the composer. The folder picker must list ENVIRONMENTS for Cloud."). Environments are a team's:
/// `cloud.environment.list` with `team` answers that team's (the app mints the token for it,
/// AgentPaneCloudEnvironmentRequest `team`), so switching teams lists the other team's environments.

import { useEffect, useState } from "react";
import type { CloudEnvironment } from "../../pages/cloud/environmentModel";
import type { CloudTeamRow } from "./cloudMachines";
import { AUTO_ENVIRONMENT, autoEnvironment } from "./cloudEnvironmentChoice";
import { postNative } from "./native";

type Call = (method: string, params: Record<string, unknown>) => Promise<unknown>;

/// One environment row: `auto` marks the team's Default, which a pick names as Auto (cloudEnvironmentChoice.ts).
export type EnvironmentRow = { id: string; name: string; auto: boolean };

/// What the folder menu lists for Cloud: the team's environments, the pick, and (with more than one team) the teams.
export type CloudEnvironmentSource = {
  rows: readonly EnvironmentRow[];
  /// The chat's pick: an environment id, or `auto`.
  current: string;
  onPick(id: string): void;
  /// The account's teams, only when there is more than one to switch between.
  teams?: { rows: readonly CloudTeamRow[]; current: string; onPick(id: string): void };
};

/// The team's environments, Default first, then by name.
export function environmentRows(environments: readonly CloudEnvironment[]): EnvironmentRow[] {
  const auto = autoEnvironment(environments)?.id;
  return [...environments]
    .sort((a, b) => Number(b.id === auto) - Number(a.id === auto) || a.name.localeCompare(b.name))
    .map((environment) => ({ id: environment.id, name: environment.name, auto: environment.id === auto }));
}

/// Whether a row is the pick: the Default row is checked while the pick is Auto.
export function environmentRowPicked(row: EnvironmentRow, current: string): boolean {
  return current === AUTO_ENVIRONMENT ? row.auto : row.id === current;
}

/// What picking a row sends: the Default is Auto, any other its id.
export function environmentRowPick(row: EnvironmentRow): string {
  return row.auto ? AUTO_ENVIRONMENT : row.id;
}

/// The picked environment's name for the folder chip; none for Auto or an id the list does not hold.
export function pickedEnvironmentName(rows: readonly EnvironmentRow[], current: string): string | undefined {
  if (current === AUTO_ENVIRONMENT) return undefined;
  return rows.find((row) => row.id === current)?.name;
}

/// The team a pick lists for: the picked one while the account has it, else the active one.
export function listedTeam(teams: readonly CloudTeamRow[], picked: string | undefined): string | undefined {
  if (picked && teams.some((team) => team.id === picked)) return picked;
  return teams.find((team) => team.active)?.id;
}

const cache = new Map<string, readonly CloudEnvironment[]>();

/// `team`'s environments while `enabled` (Cloud picked for a new chat), read once per team and kept for the page;
/// none until the first answer, and none when the read fails.
export function useTeamEnvironments(
  team: string | undefined,
  enabled: boolean,
  call: Call = postNative,
): readonly CloudEnvironment[] {
  const key = team ?? "";
  const [listed, setListed] = useState<{ key: string; environments: readonly CloudEnvironment[] }>();
  useEffect(() => {
    if (!enabled) return;
    let live = true;
    call("cloud.environment.list", team ? { team } : {})
      .then((reply) => {
        const environments = Array.isArray(reply) ? (reply as CloudEnvironment[]) : [];
        cache.set(key, environments);
        if (live) setListed({ key, environments });
      })
      .catch(() => {
        if (live) setListed({ key, environments: [] });
      });
    return () => {
      live = false;
    };
  }, [enabled, key, team, call]);
  if (!enabled) return NONE;
  return listed?.key === key ? listed.environments : (cache.get(key) ?? NONE);
}

const NONE: readonly CloudEnvironment[] = [];

/// Tests: forget what earlier reads kept.
export function resetTeamEnvironmentsForTest(): void {
  cache.clear();
}
