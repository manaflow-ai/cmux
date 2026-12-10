import { useEffect, useState } from "react";
import type { CloudEnvironment } from "../../pages/cloud/environmentModel";
import { currentCloudAccountGeneration, refreshCloudMachines, useCloudTeams } from "./cloudMachines";
import { useT } from "./i18n";
import { postNative } from "./native";
import { matchesSourceQuery } from "./sourcePickerModel";
import type { FolderEnvironmentPick } from "./cloudOptions/types";

type Row = { label: string; heading?: string; checked?: boolean; select?(): void };
const EMPTY: ReadonlyMap<string, Row> = new Map();

export function useFolderCloudEnvironments(pick: FolderEnvironmentPick | undefined, open: boolean, query: string) {
  const t = useT();
  const teams = useCloudTeams();
  const active = teams.find((team) => team.active);
  const generation = currentCloudAccountGeneration();
  const [attempt, setAttempt] = useState(0);
  const [switching, setSwitching] = useState<string>();
  const [switchFailed, setSwitchFailed] = useState(false);
  const [result, setResult] = useState<{
    generation: number;
    team: string;
    environments?: readonly CloudEnvironment[];
  }>();
  const teamId = active?.id;
  const read = !!pick && open && !switching;
  useEffect(() => {
    if (!read) return;
    void refreshCloudMachines();
  }, [read]);
  useEffect(() => {
    if (!read || !teamId) return;
    let live = true;
    const finish = (environments?: readonly CloudEnvironment[]) => {
      if (live && generation === currentCloudAccountGeneration()) setResult({ generation, team: teamId, environments });
    };
    void postNative<CloudEnvironment[]>("cloud.environment.list", { team: teamId }).then(finish, () => finish());
    return () => {
      live = false;
    };
  }, [attempt, generation, read, teamId]);

  if (!pick || !open || (!teamId && !switching)) return EMPTY;
  const rows = new Map<string, Row>();
  const key = (kind: string, id = "") => `\u0000folder-cloud:${kind}:${id}`;
  const retry = () => {
    setResult(undefined);
    setAttempt((value) => value + 1);
  };
  const switchTo = (id: string) => {
    if (switching || generation !== currentCloudAccountGeneration()) return;
    setSwitching(id);
    setSwitchFailed(false);
    void postNative("cloud.environment.selectTeam", { team: id })
      .then(() => refreshCloudMachines())
      .catch(() => setSwitchFailed(true))
      .finally(() => setSwitching(undefined));
  };

  for (const team of teams) {
    if (!matchesSourceQuery(team.name, query)) continue;
    rows.set(key("team", team.id), {
      label: team.name,
      heading: rows.size === 0 ? t("cloudOptions.team") : undefined,
      checked: team.active,
      select: team.active || switching ? undefined : () => switchTo(team.id),
    });
  }
  if (switchFailed && !query) rows.set(key("switch-failed"), { label: t("switch.retry"), select: () => setSwitchFailed(false) });

  const current = result?.generation === generation && result.team === teamId ? result : undefined;
  const first = rows.size;
  const environmentRow = (id: string, row: Row) => {
    rows.set(id, { ...row, heading: rows.size === first ? t("composer.environment") : undefined });
  };
  if (switching || !current) {
    if (!query) environmentRow(key("loading"), { label: t("ledger.loading") });
    return rows;
  }
  if (!current.environments) {
    if (!query) environmentRow(key("retry"), { label: t("cloudOptions.envQuick.unavailable"), select: retry });
  } else {
    if (!query) environmentRow(key("auto"), {
      label: t("composer.auto"),
      checked: pick.current === undefined,
      select: () => pick.onPick(undefined, current.team),
    });
    for (const item of current.environments) {
      if (!matchesSourceQuery(item.name, query)) continue;
      environmentRow(key("environment", item.id), {
        label: item.name,
        checked: pick.current === item.id,
        select: () => pick.onPick(item.id, current.team),
      });
    }
  }
  if (!query) rows.set(key("setup"), {
    label: t("cloudOptions.envQuick.openSetup"),
    select: () => {
      if (generation !== currentCloudAccountGeneration()) return;
      void postNative("action.run", { id: "openSettings", section: "projects" }).catch(() => undefined);
    },
  });
  return rows;
}
