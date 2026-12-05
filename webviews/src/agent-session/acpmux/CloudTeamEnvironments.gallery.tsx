// l10n-allow-file: gallery fixture names (environments, teams, folder), not shipped UI.
//
// cmux#74463 (Austin, 2026-12-04): a new Cloud chat picks its environment in the folder menu, from its team's, and
// picking another team lists that team's environments; no chip of its own. The menu opens on its Environment and
// Team sections over the folders.
import { useState, type ComponentProps } from "react";
import { componentEntry } from "../../gallery/format";
import type { Play } from "../../gallery/play";
import type { CloudTeamRow } from "./cloudMachines";
import type { EnvironmentRow } from "./cloudTeamEnvironments";
import { FolderPopover } from "./FolderPopover";
import { MenuFolderIcon } from "./ComposerPickers";

/// `before`: the menu as it was, with no environments or teams (they were in a chip beside Cloud).
type Props = { current: string; team: string; teams: readonly CloudTeamRow[]; before?: boolean };

const TEAMS: readonly CloudTeamRow[] = [
  { id: "team_me", name: "Personal", personal: true, active: true },
  { id: "team_acme", name: "Acme", personal: false, active: false },
];

const ENVIRONMENTS: Record<string, readonly EnvironmentRow[]> = {
  team_me: [
    { id: "env_me_default", name: "Default", auto: true },
    { id: "env_me_web", name: "web", auto: false },
  ],
  team_acme: [
    { id: "env_acme_default", name: "Default", auto: true },
    { id: "env_acme_api", name: "api", auto: false },
    { id: "env_acme_ml", name: "ml-training", auto: false },
  ],
};

function GalleryCloudFolderMenu(props: Props) {
  const [current, setCurrent] = useState(props.current);
  const [team, setTeam] = useState(props.team);
  const rows = ENVIRONMENTS[team] ?? [];
  const picked = rows.find((row) => row.id === current)?.name;
  const sources: ComponentProps<typeof FolderPopover>["sources"] = props.before
    ? { cloudFolders: [] }
    : {
        cloudFolders: [],
        environments: {
          rows,
          current,
          onPick: setCurrent,
          ...(props.teams.length > 1
            ? {
                teams: {
                  rows: props.teams,
                  current: team,
                  onPick: (id: string) => {
                    setTeam(id);
                    setCurrent("auto");
                  },
                },
              }
            : {}),
        },
      };
  return (
    <div className="acpmux-composer-context" data-environment={current} data-team={team}>
      <FolderPopover
        label="Folder"
        menu="Location"
        face={
          <span className="acpmux-location-face">
            <MenuFolderIcon /> {picked ?? "No folder"}
          </span>
        }
        folders={[{ id: "/Users/me/projects/cmux", label: "cmux" }]}
        onPick={() => undefined}
        onNoProject={() => undefined}
        sources={sources}
      />
    </div>
  );
}

const open: Play = async (ctx) => {
  await ctx.click({ selector: ".acpmux-location-button" });
  await ctx.waitFor(() => ctx.document.querySelector("[data-cloud-environment]") !== null);
};

const openBefore: Play = async (ctx) => {
  await ctx.click({ selector: ".acpmux-location-button" });
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-folder-popover") !== null);
};

const otherTeam: Play = async (ctx) => {
  await open(ctx);
  await ctx.click({ selector: "[data-cloud-team='team_acme']" });
  await ctx.waitFor(() => ctx.document.querySelector("[data-cloud-environment='env_acme_api']") !== null);
};

const props: Props = { current: "auto", team: "team_me", teams: TEAMS };

export default componentEntry<Props>({
  id: "agent-pane.cloud-team-environments",
  title: "Cloud environments in the folder menu",
  area: "Agent pane",
  pane: true,
  height: 420,
  widths: { narrow: 400, normal: 620, wide: 760 },
  anchors: [{ selector: ".acpmux-composer-context" }],
  covers: ["agent-session/acpmux/FolderPopover.tsx#FolderPopover"],
  styles: () => Promise.all([import("./styles.css"), import("./composerLocation.css")]),
  load: async () => GalleryCloudFolderMenu,
  variants: {
    before: {
      note: "Before: Cloud picked, the folder menu listed folders only; the environment had no place in it.",
      props: { ...props, before: true },
      play: openBefore,
    },
    open: {
      note: "Cloud picked: the team's environments, Default checked while Auto, then the teams, over the folders.",
      props,
      play: open,
    },
    "other-team": {
      note: "Picking another team lists its environments in place, with the pick back on its Default.",
      props,
      play: otherTeam,
    },
    "one-team": {
      note: "One team: environments only, no Team section.",
      props: { ...props, current: "env_me_web", teams: TEAMS.slice(0, 1) },
      play: open,
    },
  },
});
