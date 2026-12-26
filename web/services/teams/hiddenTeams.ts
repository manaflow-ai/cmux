import { personalCloudHasPlan } from "../billing/personalCloudPlan";
import type { AuthedTeam } from "../vms/auth";

/** The teams behind personal Cloud accounts, except one with a running plan: not listed and not selectable. */
export async function hiddenTeamIds(teams: readonly AuthedTeam[]): Promise<ReadonlySet<string>> {
  const marked = teams.filter((team) => team.personalCloud);
  const plans = await Promise.all(marked.map((team) => personalCloudHasPlan(team.id)));
  return new Set(marked.filter((_team, index) => !plans[index]).map((team) => team.id));
}
