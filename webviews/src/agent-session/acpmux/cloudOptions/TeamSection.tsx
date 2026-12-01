import { MenuGroup, MenuRadioGroup, MenuRadioItem } from "../../../ui/Menu";
import type { CloudTeamRow } from "../cloudMachines";
import { useT } from "../i18n";
import type { CloudOptionsSectionProps } from "./types";

/// The team a Cloud start runs in: the account's teams (`cloudMachine.list` `teams`), the active one checked until
/// another is picked. Picking the active team clears the pick. One team or none: no section.
export function TeamSection({
  value,
  onChange,
  disabled,
  teams,
}: CloudOptionsSectionProps & { teams: readonly CloudTeamRow[] }) {
  const t = useT();
  if (teams.length < 2) return null;
  const active = teams.find((team) => team.active)?.id ?? "";
  const picked = value.team && teams.some((team) => team.id === value.team) ? value.team : active;
  return (
    <MenuGroup label={t("cloudOptions.team")}>
      <MenuRadioGroup
        value={picked}
        onValueChange={(id) => {
          if (disabled) return;
          onChange({ team: id === active ? undefined : id });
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
    </MenuGroup>
  );
}
