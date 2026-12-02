// l10n-allow-file: gallery fixture team and snapshot names are sample data; UI labels use the pane catalog.
import { useEffect, useState } from "react";
import { componentEntry } from "../../../gallery/format";
import type { Play } from "../../../gallery/play";
import { setCloudDefaultSizeForTest, setCloudPlanForTest, setCloudTeamsForTest } from "../cloudMachines";
import type { CloudPlanView, CloudSize } from "../cloudPlans";
import type { CloudOptionsState } from "./types";

type Props = { plan: CloudPlanView; size?: CloudSize; defaultSize?: CloudSize };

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

const openSizeSubmenu: Play = async (ctx) => {
  await open(ctx);
  await ctx.click({ role: "menuitem", name: /Machine size/ });
  await ctx.waitFor(() => ctx.document.querySelector("[data-cloud-size='sm']") !== null);
};

export default componentEntry<Props>({
  id: "agent-pane.cloud-options",
  title: "Cloud options chip",
  area: "Agent pane",
  pane: true,
  height: 440,
  widths: { narrow: 360, normal: 560, wide: 680 },
  anchors: [{ selector: ".acpmux-cloud-options" }],
  covers: [
    "agent-session/acpmux/cloudOptions/CloudOptionsMenu.tsx#CloudOptionsMenu",
    "agent-session/acpmux/cloudOptions/MachineSizeSection.tsx#MachineSizeSection",
  ],
  load: async () => {
    const { CloudOptionsMenu } = await import("./CloudOptionsMenu");
    return function GalleryCloudOptionsMenu({ plan, size, defaultSize }: Props) {
      const [value, setValue] = useState<CloudOptionsState>(size ? { size } : {});
      useEffect(() => {
        setCloudTeamsForTest(teams);
        setCloudPlanForTest(plan);
        setCloudDefaultSizeForTest(defaultSize);
        return () => {
          setCloudTeamsForTest([]);
          setCloudPlanForTest();
          setCloudDefaultSizeForTest();
        };
      }, [plan, defaultSize]);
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
      note: "Plus plan: compact Capy-style cascading menu with Team, Machine size, Snapshot, Env vars, MCP servers.",
      props: { plan: { state: "active", id: "next_plus", maxSize: "md" } },
      play: open,
    },
    "size-submenu": {
      note: "Plus plan with Machine size submenu open: Default, 2/4 CPU unlocked, 8/16/32 CPU locked with tier pills.",
      props: { plan: { state: "active", id: "next_plus", maxSize: "md" } },
      play: openSizeSubmenu,
    },
    "size-picked": {
      note: "Every size unlocked, 8 CPU picked: the Default row names its size and the 2 CPU row keeps the Default tag.",
      props: { plan: { state: "active", id: "max", maxSize: "2xl" }, size: "lg" },
      play: openSizeSubmenu,
    },
    locked: {
      note: "No Cloud plan: lock on the trigger, Upgrade to cmux NEXT Plus at top, Team still pickable.",
      props: { plan: { state: "none", id: null, maxSize: null } },
      play: open,
    },
  },
});
