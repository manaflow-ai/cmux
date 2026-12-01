// l10n-allow-file: gallery fixture team and snapshot names are sample data; UI labels use the pane catalog.
import { useEffect, useState } from "react";
import { componentEntry } from "../../../gallery/format";
import type { Play } from "../../../gallery/play";
import { setCloudPlanForTest, setCloudTeamsForTest } from "../cloudMachines";
import type { CloudPlanView } from "../cloudPlans";
import type { CloudOptionsState } from "./types";

type Props = { plan: CloudPlanView };

const teams = [
  { id: "team_personal", name: "Personal", personal: true, active: true },
  { id: "team_acme", name: "Acme", personal: false, active: false },
];

const snapshots = [
  { id: "snap_1", name: "Node 22 + Postgres", status: "ready", created_at: "2026-12-01T09:00:00Z" },
  { id: "snap_2", name: "Clean Ubuntu", status: "ready", created_at: "2026-11-30T18:00:00Z" },
];

const open: Play = async (ctx) => {
  await ctx.click({ role: "button", name: "Cloud options" });
  await ctx.waitFor(() => ctx.document.querySelector('[role="menu"]') !== null);
};
/** Opens the menu, then one group's submenu (team, size, snapshot, environment, mcp). */
const openGroup =
  (group: string): Play =>
  async (ctx) => {
    await open(ctx);
    await ctx.click({ selector: `.acpmux-cloud-options-${group}` });
    await ctx.waitFor(() => ctx.document.querySelectorAll('[role="menu"]').length > 1);
  };

export default componentEntry<Props>({
  id: "agent-pane.cloud-options",
  title: "Cloud options chip",
  area: "Agent pane",
  pane: true,
  height: 520,
  widths: { narrow: 320, normal: 440, wide: 560 },
  anchors: [{ selector: ".acpmux-cloud-options" }],
  covers: [
    "agent-session/acpmux/cloudOptions/CloudOptionsMenu.tsx#CloudOptionsMenu",
    "agent-session/acpmux/cloudOptions/MachineSizeSection.tsx#MachineSizeSection",
    "agent-session/acpmux/cloudOptions/EnvVarsSection.tsx#EnvVarsSection",
  ],
  load: async () => {
    const { CloudOptionsMenu } = await import("./CloudOptionsMenu");
    return function GalleryCloudOptionsMenu({ plan }: Props) {
      const [value, setValue] = useState<CloudOptionsState>({});
      useEffect(() => {
        setCloudTeamsForTest(teams);
        setCloudPlanForTest(plan);
        return () => {
          setCloudTeamsForTest([]);
          setCloudPlanForTest();
        };
      }, [plan]);
      return (
        <CloudOptionsMenu
          value={value}
          onChange={(patch) => setValue((current) => ({ ...current, ...patch }))}
          call={async (method) => (method === "cloud.snapshot.list" ? { snapshots } : {})}
        />
      );
    };
  },
  styles: () =>
    Promise.all([import("../styles.css"), import("../composerControls.css"), import("../composerLocation.css")]),
  variants: {
    open: {
      note: "Plus plan: Small and Medium selectable, Large/XL/2XL locked with plan upgrade hints.",
      props: { plan: { state: "active", id: "next_plus", maxSize: "md" } },
      play: open,
    },
    "open-size": {
      note: "The Machine size submenu: Default and the ladder, locked sizes with their plan, then the Upgrade.",
      props: { plan: { state: "active", id: "next_plus", maxSize: "md" } },
      play: openGroup("size"),
    },
    "open-environment": {
      note: "The Environment variables panel in its own submenu, its headings in the menu's group-label style.",
      props: { plan: { state: "active", id: "next_plus", maxSize: "md" } },
      play: openGroup("environment"),
    },
    locked: {
      note: "No Cloud plan: lock on the chip, every size locked, and cmux NEXT Plus upgrade at top.",
      props: { plan: { state: "none", id: null, maxSize: null } },
      play: open,
    },
  },
});
