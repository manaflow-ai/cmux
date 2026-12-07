// l10n-allow-file: gallery fixture team and snapshot names are sample data; UI labels use the pane catalog.
import { useEffect, useState } from "react";
import { componentEntry } from "../../../gallery/format";
import type { Play } from "../../../gallery/play";
import { setCloudPlanForTest, setCloudTeamsForTest } from "../cloudMachines";
import type { CloudPlanView, CloudSize } from "../cloudPlans";
import type { CloudEnvironment } from "../../../pages/cloud/environmentModel";
import type { CloudOptionsState } from "./types";

type Props = { plan: CloudPlanView; initial?: CloudOptionsState; hostDefault?: CloudSize };

const teams = [
  { id: "team_personal", name: "Personal", personal: true, active: true },
  { id: "team_acme", name: "Acme", personal: false, active: false },
];

const snapshots = [
  { id: "snap_1", name: "Node 22 + Postgres", status: "ready", created_at: "2026-12-01T09:00:00Z" },
  { id: "snap_2", name: "Clean Ubuntu", status: "ready", created_at: "2026-11-30T18:00:00Z" },
];

/// The account's Cloud environments as the mock app keeps them: the Environment variables panel reads and saves
/// these (`cloud.environment.list`, `cloud.environment.update`), so a paste lists its rows on the stage.
const environments = (): CloudEnvironment[] => [
  {
    id: "env_gallery_default",
    scope: "personal",
    name: "Default",
    is_default: true,
    setup_script: null,
    env_vars: [
      { name: "NODE_ENV", value: "development" },
      { name: "DATABASE_URL", value: "postgres://app:app@localhost:5432/app" },
    ],
    secrets: [{ name: "OPENAI_API_KEY", updated_at: "2026-12-01T00:00:00Z", hosts: ["api.openai.com"] }],
    network: { mode: "full", package_managers: true, domains: [] },
    created_at: "2026-12-01T00:00:00Z",
    updated_at: "2026-12-01T00:00:00Z",
    updated_by: "user_example",
  },
];

const open: Play = async (ctx) => {
  await ctx.click({ role: "button", name: "Cloud options" });
  await ctx.waitFor(() => ctx.document.querySelector('[role="menu"]') !== null);
};

const openEnvSubmenu: Play = async (ctx) => {
  await open(ctx);
  await ctx.click({ role: "menuitem", name: /Environment variables/ });
  await ctx.waitFor(() => ctx.document.querySelector("[data-envq-row]") !== null);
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
    "agent-session/acpmux/cloudOptions/EnvQuickSection.tsx#EnvQuickSection",
  ],
  load: async () => {
    const { CloudOptionsMenu } = await import("./CloudOptionsMenu");
    const { publishHostDefaultSize, resetCloudDefaultSizeForTest } = await import("./defaultSize");
    return function GalleryCloudOptionsMenu({ plan, initial = {}, hostDefault }: Props) {
      const [value, setValue] = useState<CloudOptionsState>(initial);
      const [store] = useState(() => new Map(environments().map((row) => [row.id, row])));
      useEffect(() => {
        setCloudTeamsForTest(teams);
        setCloudPlanForTest(plan);
        publishHostDefaultSize(hostDefault);
        return () => {
          setCloudTeamsForTest([]);
          setCloudPlanForTest();
          resetCloudDefaultSizeForTest();
        };
      }, [plan, hostDefault]);
      return (
        <CloudOptionsMenu
          value={value}
          onChange={(patch) => setValue((current) => ({ ...current, ...patch }))}
          call={async (method, params) => {
            if (method === "cloud.snapshot.list") return { snapshots };
            if (method === "cloud.environment.list") return [...store.values()];
            if (method === "cloud.environment.update") {
              const row = store.get(params.id as string);
              if (!row) throw Object.assign(new Error("missing"), { code: "cloud_environment.not_found" });
              const patch = params.patch as Pick<CloudEnvironment, "env_vars">;
              const next = { ...row, env_vars: patch.env_vars, updated_at: new Date(0).toISOString() };
              store.set(next.id, next);
              return next;
            }
            return {};
          }}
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
    "env-vars": {
      note: "Environment variables: the Default's variables masked, a network secret by name, the Vault label, the paste field and Open Projects & Setup.",
      props: { plan: { state: "active", id: "next_plus", maxSize: "md" } },
      play: openEnvSubmenu,
    },
    "size-submenu": {
      note: "Plus plan with Machine size submenu open: 2/4 CPU unlocked (2 CPU tagged Default), 8/16/32 CPU locked with tier pills.",
      props: { plan: { state: "active", id: "next_plus", maxSize: "md" } },
      play: openSizeSubmenu,
    },
    "size-picked": {
      note: "A size picked that is not the default: its row checked, 2 CPU still tagged Default, Change default size… under the rows.",
      props: { plan: { state: "active", id: "next_plus", maxSize: "md" }, initial: { size: "md" } },
      play: openSizeSubmenu,
    },
    "size-settings-default": {
      note: "Max plan with Settings' Default Machine Size at 8 CPU / 16 GB: that row tagged Default and checked, the Machine size row names it.",
      props: { plan: { state: "active", id: "next_max", maxSize: "2xl" }, hostDefault: "lg" },
      play: openSizeSubmenu,
    },
    locked: {
      note: "No Cloud plan: lock on the trigger, Upgrade to cmux NEXT Plus at top, Team still pickable.",
      props: { plan: { state: "none", id: null, maxSize: null } },
      play: open,
    },
  },
});
