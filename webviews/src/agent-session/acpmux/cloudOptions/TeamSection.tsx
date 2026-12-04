import { MenuRadioGroup, MenuRadioItem } from "../../../ui/Menu";
import type { CloudTeamRow } from "../cloudMachines";
import type { CloudOptionsSectionProps } from "./types";

/// The team a Cloud start runs in: the account's teams (`cloudMachine.list` `teams`), the active one checked until
/// another is picked. Picking the active team clears the pick. One team or none: no section.
export function TeamSection({
  value,
  onChange,
  disabled,
  teams,
}: CloudOptionsSectionProps & { teams: readonly CloudTeamRow[] }) {
  if (teams.length < 2) return null;
  const active = teams.find((team) => team.active)?.id ?? "";
  const picked = value.team && teams.some((team) => team.id === value.team) ? value.team : active;
  return (
    <MenuRadioGroup
      value={picked}
      onValueChange={(id) => {
        if (disabled) return;
        const nextTeam = id === active ? undefined : id;
        onChange({
          team: nextTeam,
          ...(value.snapshot !== undefined && nextTeam !== value.team ? { snapshot: undefined } : {}),
        });
      }}
    >
      {teams.map((team) => (
        <MenuRadioItem key={team.id} value={team.id} disabled={disabled}>
          <span className="acpmux-menu-label" data-cloud-team={team.id}>
            {team.name}
          </span>
        </MenuRadioItem>
      ))}
    </MenuRadioGroup>
  );
}
