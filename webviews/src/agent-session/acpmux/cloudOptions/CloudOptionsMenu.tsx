import { useContext, useEffect, useState } from "react";
import { Menu, MenuButton, MenuGroup, MenuItem, MenuPopup, MenuSeparator, Submenu } from "../../../ui/Menu";
import { useCloudPlan, useCloudTeams } from "../cloudMachines";
import { CLOUD_PLAN_IDS, CLOUD_PLANS, cloudPlanHoldsSend, isCloudSize, type CloudPlanId } from "../cloudPlans";
import { AUTO_ENVIRONMENT } from "../cloudEnvironmentChoice";
import { LockIcon } from "../GitHubIcons";
import { ChevronIcon } from "../ComposerPickers";
import { useT } from "../i18n";
import { postNative } from "../native";
import { OnNewTab } from "../newTabComposer";
import { cloudOptionsFace, type CloudSnapshotRow, cloudSizeShort } from "./cloudOptionsModel";
import { EnvVarsSection } from "./EnvVarsSection";
import { MachineSizeSection } from "./MachineSizeSection";
import { McpSection } from "./McpSection";
import { setMcpSettingsOpener } from "./mcpSettingsOpener";
import { SnapshotSection } from "./SnapshotSection";
import { TeamSection } from "./TeamSection";
import type { CloudOptionsPick, CloudOptionsState } from "./types";
import "./cloudOptionsLock.css";

type Call = (method: string, params: Record<string, unknown>) => Promise<unknown>;

/// The composer's Cloud options chip, beside the Where picker while a new chat runs on Cloud (or Auto, which may
/// land there): the team, machine size, snapshot, environment variables and MCP servers the Cloud start names
/// (`cloud.startChat`). The chip reads Cloud options until something is picked, then what was picked ("Acme · L").
export function CloudOptionsMenu({
  value,
  onChange,
  disabled = false,
  cwd,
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
  const face = cloudOptionsFace(value, teams, snapshotName) ?? label;
  // No Cloud plan (`plan.state` `none`; `unknown` never locks): Cloud itself is locked, so the chip shows a lock,
  // machine/snapshot/env/MCP sections are read-only, the menu leads with cmux NEXT Plus's Upgrade, and Team stays
  // pickable so someone with a paid team can switch to it directly.
  const locked = cloudPlanHoldsSend(plan);
  const entryPlan = CLOUD_PLAN_IDS[0];
  const handleChange = (patch: Partial<CloudOptionsState>) => {
    onChange(patch);
    if (isCloudSize(patch.size)) void call("cloud.spare.warm", { size: patch.size }).catch(() => undefined);
  };
  const section = { value, onChange: handleChange, disabled: disabled || locked };
  // The MCP section's "Manage" row: Settings > Integrations > Connections, through the host's cmux link path.
  useEffect(() => {
    setMcpSettingsOpener(() => {
      setOpen(false);
      const link = document.createElement("a");
      link.href = "cmux://settings/connections";
      link.click();
    });
    return () => setMcpSettingsOpener(undefined);
  }, []);
  // One row per group with what it is set to, each group in its own submenu (Leo, 2026-12-01, of the one long
  // menu: "we need better ui on this lmao"): the menu never scrolls, and the environment's and MCP servers'
  // controls sit in their own panel instead of between menu rows.
  const teamName =
    (value.team && teams.find((team) => team.id === value.team)?.name) || teams.find((team) => team.active)?.name;
  const sizeName = isCloudSize(value.size) ? cloudSizeShort(value.size) : t("cloudOptions.sizeDefault");
  const snapshotLabel = value.snapshot ? snapshotName : t("cloudOptions.snapshotNone");
  const environmentLabel =
    !value.environment || value.environment === AUTO_ENVIRONMENT ? t("composer.auto") : undefined;
  const row = (title: string, current?: string) => (
    <span className="acpmux-cloud-options-row">
      <span className="acpmux-menu-label">{title}</span>
      {current ? <span className="acpmux-cloud-options-value">{current}</span> : null}
    </span>
  );
  const group = (name: string) => `acpmux-cloud-options-group acpmux-cloud-options-${name}`;
  const panel = "acpmux-access-menu acpmux-cloud-options-panel";
  const upgrade = (planId: CloudPlanId) => {
    setOpen(false);
    void call("cloud.plan.subscribe", { plan: planId }).catch(() => undefined);
  };
  return (
    <span
      className="acpmux-picker acpmux-cloud-options"
      data-fit-title={face}
      data-fit-title-unit="cloudOptions"
      data-plan-locked={locked || undefined}
    >
      <Menu open={open} onOpenChange={setOpen}>
        <MenuButton
          className="acpmux-picker-button acpmux-cloud-options-trigger"
          label={label}
          aria-haspopup="menu"
          data-menu="cloudOptions"
        >
          {locked && (
            <span className="acpmux-cloud-options-lock" data-plan-lock={entryPlan}>
              <LockIcon />
            </span>
          )}
          <span className="acpmux-options-text">{face}</span>
          <ChevronIcon />
        </MenuButton>
        <MenuPopup
          side={newTab ? "bottom" : "top"}
          align="start"
          label={label}
          className="acpmux-access-menu acpmux-cloud-options-menu"
        >
          {locked && (
            <>
              <MenuGroup label={t("cloudOptions.planNeeded", { plan: CLOUD_PLANS[entryPlan].name })}>
                <MenuItem data-value="cloudOptions.subscribe" disabled={disabled} onSelect={() => upgrade(entryPlan)}>
                  {t("cloudStart.sizeLocked.upgrade", { plan: CLOUD_PLANS[entryPlan].name })}
                </MenuItem>
              </MenuGroup>
              <MenuSeparator />
            </>
          )}
          {teams.length > 1 ? (
            <Submenu label={row(t("cloudOptions.team"), teamName)} className={group("team")}>
              <TeamSection value={value} onChange={onChange} disabled={disabled} teams={teams} />
            </Submenu>
          ) : null}
          <Submenu label={row(t("cloudOptions.size"), sizeName)} className={group("size")}>
            <MachineSizeSection {...section} plan={plan} onUpgrade={upgrade} />
          </Submenu>
          <Submenu label={row(t("cloudOptions.snapshot"), snapshotLabel)} className={group("snapshot")}>
            <SnapshotSection {...section} load={() => call("cloud.snapshot.list", {})} onLoaded={setSnapshots} />
          </Submenu>
          <MenuSeparator />
          <Submenu
            label={row(t("cloudOptions.env.title"), environmentLabel)}
            className={group("environment")}
            popupClassName={panel}
          >
            <EnvVarsSection {...section} cwd={cwd} />
          </Submenu>
          <Submenu label={row(t("cloudOptions.mcp.title"))} className={group("mcp")} popupClassName={panel}>
            <McpSection {...section} />
          </Submenu>
        </MenuPopup>
      </Menu>
    </span>
  );
}
