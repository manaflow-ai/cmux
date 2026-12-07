import { useContext, useEffect, useRef, useState } from "react";
import { Menu, MenuButton, MenuItem, MenuPopup, MenuSeparator, Submenu } from "../../../ui/Menu";
import { cloudMachinesHost, refreshCloudMachines, useCloudPlan, useCloudTeams } from "../cloudMachines";
import { openCloudEnvironment } from "../cloudEnvironment";
import { environmentForStart } from "../cloudEnvironmentChoice";
import { cloudCatalogHost } from "../cloudV2Catalog";
import { CLOUD_PLAN_IDS, CLOUD_PLANS, cloudPlanHoldsSend, isCloudSize, type CloudPlanId } from "../cloudPlans";
import { LockIcon } from "../GitHubIcons";
import { useT } from "../i18n";
import { openAppLink, settingsLink } from "../links";
import { Icon } from "../icons/Icon";
import { postNative } from "../native";
import { OnNewTab } from "../newTabComposer";
import { cloudOptionsFace, cloudSizeCompact, type CloudSnapshotRow } from "./cloudOptionsModel";
import { useDefaultCloudSize } from "./defaultSize";
import { MachineSizeSection } from "./MachineSizeSection";
import { EnvQuickSection } from "./EnvQuickSection";
import { McpSection } from "./McpSection";
import { setMcpSettingsOpener } from "./mcpSettingsOpener";
import { SnapshotSection } from "./SnapshotSection";
import { TeamSection } from "./TeamSection";
import type { CloudOptionsPick, CloudOptionsState } from "./types";
import "./cloudOptionsLock.css";

type Call = (method: string, params: Record<string, unknown>) => Promise<unknown>;
/// Temporarily hidden until Settings exposes adding/managing MCP servers; keep McpSection and plumbing intact.
const SHOW_MCP_SERVERS_SUBMENU: boolean = false;
/// The Settings pages the app opens for the page by name (AgentPaneModel `settingsSections`), each with the
/// `<scheme>://settings/<path>` the menu falls back to with no app.
const SETTINGS_PATHS = {
  cloud: "cloud",
  projects: "projects",
  connections: "connections",
  machineSize: "machines/cloud.defaultMachineSize",
} as const;
type SettingsSection = keyof typeof SETTINGS_PATHS;

function SubmenuRowLabel({ icon, label, value }: { icon: string; label: string; value?: string }) {
  return (
    <>
      <span className="acpmux-cloud-options-icon" aria-hidden="true">
        <Icon name={icon} size={14} row fit />
      </span>
      <span className="acpmux-cloud-options-row-label">{label}</span>
      {value && <span className="acpmux-cloud-options-row-value">{value}</span>}
    </>
  );
}

/// The composer's Cloud options trigger, right beside the Cloud picker while a new chat runs on Cloud (or Auto,
/// which may land there): a compact sliders icon that opens a cascading submenu for team, machine size, snapshot,
/// environment variables, and MCP servers (`cloud.startChat`). Icon only, in every state: no team, size or
/// snapshot is ever drawn beside it (Austin, cmux#75258: "make sure there are never text that go alongside this
/// icon"). An overridden option ("Acme · M") is in its accessible name and hover tooltip only.
export function CloudOptionsMenu({
  value,
  onChange,
  disabled = false,
  call = postNative,
}: CloudOptionsPick & { disabled?: boolean; cwd?: string; call?: Call }) {
  const t = useT();
  const newTab = useContext(OnNewTab);
  const [open, setOpen] = useState(false);
  const teams = useCloudTeams();
  const plan = useCloudPlan();
  const [snapshots, setSnapshots] = useState<CloudSnapshotRow[]>([]);
  const label = t("cloudOptions.label");
  const snapshotName = snapshots.find((row) => row.id === value.snapshot)?.name;
  const pickedFace = cloudOptionsFace(value, teams, snapshotName);
  const name = pickedFace ? `${label}: ${pickedFace}` : label;
  // No Cloud plan (`plan.state` `none`; `unknown` never locks): Cloud itself is locked, so the trigger shows a lock,
  // snapshot/env/MCP submenus are read-only, the menu leads with cmux NEXT Plus's Upgrade, and Team stays pickable
  // so someone with a paid team can switch to it directly.
  const locked = cloudPlanHoldsSend(plan);
  const entryPlan = CLOUD_PLAN_IDS[0];
  const handleChange = (patch: Partial<CloudOptionsState>) => {
    onChange(patch);
    if (isCloudSize(patch.size)) void call("cloud.spare.warm", { size: patch.size }).catch(() => undefined);
  };
  const section = { value, onChange: handleChange, disabled: disabled || locked };
  const currentTeam =
    (value.team ? teams.find((team) => team.id === value.team)?.name : undefined) ??
    teams.find((team) => team.active)?.name;
  // The size the chat starts with when it picks none (Settings > Machines > Default Machine Size).
  const defaultSize = useDefaultCloudSize();
  const sizeValue = cloudSizeCompact(isCloudSize(value.size) ? value.size : defaultSize);

  // The app's own Open Settings on the named page (`action.run` openSettings, on the person's click in the pane: a
  // pick in the popup panel counts too, AgentPaneView+Popup). A script-made `<scheme>://settings/…` link is only the
  // fallback for a page with no app (the gallery, the mock).
  // `environment`: Projects & Setup opens on that Cloud environment (the page's `?focus=<id>`).
  const openSettings = (section: SettingsSection, environment?: string) => {
    setOpen(false);
    call("action.run", { id: "openSettings", section, ...(environment ? { environment } : {}) }).catch(() =>
      openAppLink(settingsLink(environment ? `${SETTINGS_PATHS[section]}/${environment}` : SETTINGS_PATHS[section])),
    );
  };
  const openSettingsRef = useRef(openSettings);
  useEffect(() => {
    openSettingsRef.current = openSettings;
  });

  // The MCP section's "Manage" row: Settings > Integrations > Connections.
  useEffect(() => {
    if (!SHOW_MCP_SERVERS_SUBMENU) return;
    setMcpSettingsOpener(() => openSettingsRef.current("connections"));
    return () => setMcpSettingsOpener(undefined);
  }, []);

  const upgrade = (planId: CloudPlanId) => {
    setOpen(false);
    void call("cloud.plan.subscribe", { plan: planId }).catch(() => undefined);
  };

  return (
    <span
      className="acpmux-picker acpmux-cloud-options"
      data-fit-title={name}
      data-fit-title-unit="cloudOptions"
      data-plan-locked={locked || undefined}
    >
      <Menu
        open={open}
        onOpenChange={(next) => {
          setOpen(next);
          // The plan not read yet (or its read failed): read it now, so the size rows lock as the plan says while the
          // menu is open rather than at the next background read (https://github.com/manaflow-ai/cmux/issues/76080).
          if (next && plan.state === "unknown")
            void refreshCloudMachines(
              call === postNative ? cloudMachinesHost : (method, params) => call(method, params ?? {}),
            );
        }}
      >
        <MenuButton
          className="acpmux-picker-button acpmux-cloud-options-trigger"
          label={name}
          title={name}
          aria-haspopup="menu"
          data-menu="cloudOptions"
        >
          {locked && (
            <span className="acpmux-cloud-options-lock" data-plan-lock={entryPlan}>
              <LockIcon />
            </span>
          )}
          <span className="acpmux-cloud-options-icon" aria-hidden="true">
            <Icon name="site.info" size={14} row />
          </span>
        </MenuButton>
        <MenuPopup
          side={newTab ? "bottom" : "top"}
          align="start"
          label={label}
          className="acpmux-access-menu acpmux-cloud-options-menu"
        >
          {locked && (
            <>
              <MenuItem data-value="cloudOptions.subscribe" disabled={disabled} onSelect={() => upgrade(entryPlan)}>
                {t("cloudStart.sizeLocked.upgrade", { plan: CLOUD_PLANS[entryPlan].name })}
              </MenuItem>
              <MenuSeparator />
            </>
          )}
          {teams.length > 1 && (
            <>
              <Submenu
                className="acpmux-cloud-options-sub"
                popupClassName="acpmux-access-menu acpmux-cloud-options-submenu"
                label={<SubmenuRowLabel icon="team" label={t("cloudOptions.team")} value={currentTeam} />}
              >
                <TeamSection value={value} onChange={onChange} disabled={disabled} teams={teams} />
              </Submenu>
              <MenuSeparator />
            </>
          )}
          <Submenu
            className="acpmux-cloud-options-sub"
            popupClassName="acpmux-access-menu acpmux-cloud-options-submenu"
            label={<SubmenuRowLabel icon="database" label={t("cloudOptions.size")} value={sizeValue} />}
          >
            <MachineSizeSection
              value={value}
              onChange={handleChange}
              disabled={disabled}
              plan={plan}
              onUpgrade={upgrade}
              onChangeDefault={() => openSettings("machineSize")}
            />
          </Submenu>
          <MenuSeparator />
          <Submenu
            className="acpmux-cloud-options-sub"
            popupClassName="acpmux-access-menu acpmux-cloud-options-submenu"
            label={<SubmenuRowLabel icon="terminal" label={t("cloudOptions.snapshot")} value={snapshotName} />}
          >
            <SnapshotSection
              {...section}
              team={value.team}
              // The app's host unless Cloud v2 answers the list (cloudV2Catalog.ts); a caller's own `call` stays.
              load={(team) =>
                (call === postNative ? cloudCatalogHost : call)("cloud.snapshot.list", team ? { team } : {})
              }
              onLoaded={setSnapshots}
              onOpenSetup={() => {
                setOpen(false);
                const envId = environmentForStart(value.environment);
                openCloudEnvironment({ ...(envId ? { environmentId: envId } : {}), section: "script" });
              }}
              onOpenSettings={() => openSettings("cloud")}
            />
          </Submenu>
          <Submenu
            className="acpmux-cloud-options-sub"
            popupClassName="acpmux-access-menu acpmux-cloud-options-submenu-panel"
            label={<SubmenuRowLabel icon="credential.consent" label={t("cloudOptions.env.title")} />}
          >
            <EnvQuickSection
              {...section}
              call={call}
              onOpenSetup={(environment) => openSettings("projects", environment)}
            />
          </Submenu>
          {SHOW_MCP_SERVERS_SUBMENU && (
            <Submenu
              className="acpmux-cloud-options-sub"
              popupClassName="acpmux-access-menu acpmux-cloud-options-submenu-panel"
              label={<SubmenuRowLabel icon="extension" label={t("cloudOptions.mcp.title")} />}
            >
              <McpSection {...section} bare />
            </Submenu>
          )}
        </MenuPopup>
      </Menu>
    </span>
  );
}
