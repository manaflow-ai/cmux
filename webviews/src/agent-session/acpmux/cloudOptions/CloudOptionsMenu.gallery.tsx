// l10n-allow-file: gallery fixture team and snapshot names are sample data; UI labels use the pane catalog.
import { useEffect, useState } from "react";
import { componentEntry } from "../../../gallery/format";
import type { Play } from "../../../gallery/play";
import { setCloudPlanForTest, setCloudTeamsForTest } from "../cloudMachines";
import type { CloudPlanView, CloudSize } from "../cloudPlans";
import type { CloudOptionsState } from "./types";

type Props = { plan: CloudPlanView; initial?: CloudOptionsState; teamDefault?: CloudSize };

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
    const { resetCloudDefaultSizesForTest, saveTeamDefaultSize } = await import("./defaultSize");
    return function GalleryCloudOptionsMenu({ plan, initial = {}, teamDefault }: Props) {
      const [value, setValue] = useState<CloudOptionsState>(initial);
      useEffect(() => {
        setCloudTeamsForTest(teams);
        setCloudPlanForTest(plan);
        resetCloudDefaultSizesForTest();
        if (teamDefault) saveTeamDefaultSize("team_personal", teamDefault);
        return () => {
          setCloudTeamsForTest([]);
          setCloudPlanForTest();
          resetCloudDefaultSizesForTest();
        };
      }, [plan, teamDefault]);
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
      note: "Plus plan with Machine size submenu open: 2/4 CPU unlocked (2 CPU tagged Default), 8/16/32 CPU locked with tier pills.",
      props: { plan: { state: "active", id: "next_plus", maxSize: "md" } },
      play: openSizeSubmenu,
    },
    "size-picked": {
      note: "A size picked that is not the default: its row checked, 2 CPU still tagged Default, and Make 4 CPU / 8 GB the default for Personal under the rows.",
      props: { plan: { state: "active", id: "next_plus", maxSize: "md" }, initial: { size: "md" } },
      play: openSizeSubmenu,
    },
    "size-team-default": {
      note: "Max plan whose team saved 8 CPU / 16 GB as its default: that row tagged Default and checked, the Machine size row names it.",
      props: { plan: { state: "active", id: "next_max", maxSize: "2xl" }, teamDefault: "lg" },
      play: openSizeSubmenu,
    },
    locked: {
      note: "No Cloud plan: lock on the trigger, Upgrade to cmux NEXT Plus at top, Team still pickable.",
      props: { plan: { state: "none", id: null, maxSize: null } },
      play: open,
    },
  },
});
