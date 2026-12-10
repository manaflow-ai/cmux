import { useEffect, useState } from "react";
import type { CloudEnvironment } from "../../pages/cloud/environmentModel";
import { AUTO_ENVIRONMENT, autoEnvironment } from "./cloudEnvironmentChoice";
import type { CloudTeamRow } from "./cloudMachines";
import { publishCloudEnvironments } from "./cloudOptions/envQuick";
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
    void postNative("cloud.environment.list", { team }).then(
      (result) => {
        if (!current) return;
        const environments = Array.isArray(result) ? (result as CloudEnvironment[]) : EMPTY;
        publishCloudEnvironments(environments, team);
        setList({ team, environments });
      },
      () => {
        if (!current) return;
        publishCloudEnvironments(EMPTY, team);
        setList({ team, environments: EMPTY });
      },
    );
    return () => {
      current = false;
    };
  }, [team, open]);
  return list?.team === team ? (list?.environments ?? EMPTY) : EMPTY;
}

export function environmentRows(environments: readonly CloudEnvironment[], autoLabel: string) {
  const defaultEnvironment = autoEnvironment(environments);
  return [
    { id: AUTO_ENVIRONMENT, name: defaultEnvironment?.name ?? autoLabel },
    ...environments
      .filter((environment) => environment.id !== defaultEnvironment?.id)
      .sort((a, b) => a.name.localeCompare(b.name))
      .map(({ id, name }) => ({ id, name })),
  ];
}
