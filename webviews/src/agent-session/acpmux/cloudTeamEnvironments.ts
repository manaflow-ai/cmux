import { useEffect, useState } from "react";
import type { CloudEnvironment } from "../../pages/cloud/environmentModel";
import { AUTO_ENVIRONMENT } from "./cloudEnvironmentChoice";
import type { CloudTeamRow } from "./cloudMachines";
import { refreshCloudEnvironments } from "./cloudOptions/envQuick";
import { postNative } from "./native";

export type CloudEnvironmentSource = {
  team: string;
  teams: readonly CloudTeamRow[];
  current: string;
  onPick(id: string): void;
  onPickTeam(id: string): void;
};

const EMPTY: readonly CloudEnvironment[] = [];

export function useTeamEnvironments(team: string | undefined, open: boolean) {
  const [list, setList] = useState<{ team: string; environments: readonly CloudEnvironment[] }>();
  useEffect(() => {
    if (!team || !open) return;
    let current = true;
    void refreshCloudEnvironments(postNative, 10_000, team).then((environments) => {
      if (current) setList({ team, environments });
    });
    return () => {
      current = false;
    };
  }, [team, open]);
  return list?.team === team ? (list?.environments ?? EMPTY) : EMPTY;
}

export function environmentRows(environments: readonly CloudEnvironment[], autoLabel: string) {
  return [
    { id: AUTO_ENVIRONMENT, name: autoLabel },
    ...environments.map(({ id, name }) => ({ id, name })).sort((a, b) => a.name.localeCompare(b.name)),
  ];
}
