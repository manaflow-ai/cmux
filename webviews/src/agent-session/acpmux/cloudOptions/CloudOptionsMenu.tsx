import { useContext, useEffect, useRef, useState } from "react";
import type { CloudEnvironment } from "../../../pages/cloud/environmentModel";
import { Menu, MenuButton, MenuItem, MenuPopup, MenuSeparator, Submenu } from "../../../ui/Menu";
import { Switch } from "../../../ui/Switch";
import { cloudMachinesHost, refreshCloudMachines, useCloudPlan, useCloudTeams } from "../cloudMachines";
import { AUTO_ENVIRONMENT, environmentForStart } from "../cloudEnvironmentChoice";
import { CLOUD_PLAN_IDS, CLOUD_PLANS, cloudPlanHoldsSend, isCloudSize, type CloudPlanId } from "../cloudPlans";
import { LockIcon } from "../GitHubIcons";
import { useT } from "../i18n";
import { openAppLink, settingsLink } from "../links";
import { Icon } from "../icons/Icon";
import { postNative } from "../native";
import { OnNewTab } from "../newTabComposer";
import { cloudOptionsFace, cloudSizeCompact } from "./cloudOptionsModel";
import { useDefaultCloudSize } from "./defaultSize";
import { MachineSizeSection } from "./MachineSizeSection";
import { quickEnvironment } from "./envQuick";
import { TeamSection } from "./TeamSection";
import type { CloudOptionsPick, CloudOptionsState } from "./types";
import "./cloudOptionsLock.css";

type Call = (method: string, params: Record<string, unknown>) => Promise<unknown>;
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

type ProjectSetupPart = "variables" | "script" | "secrets" | "network";

function projectFocusToken(environment: string | undefined, part: ProjectSetupPart): string {
  return environment ? `${environment}-${part}` : part;
}

/// The composer's Cloud options trigger, right beside the Cloud picker while a new chat runs on Cloud (or Auto,
/// which may land there): a compact sliders icon that opens team and machine-size overrides plus direct links to
/// each Projects & Setup section (`cloud.startChat`). Icon only, in every state: no team, size or snapshot is ever
/// drawn beside it (Austin, cmux#75258: "make sure there are never text that go alongside this icon"). An overridden
/// option ("Acme · M") is in its accessible name and hover tooltip only.
export function CloudOptionsMenu({
  value,
  onChange,
  disabled = false,
  cwd,
  repo,
  call = postNative,
}: CloudOptionsPick & { disabled?: boolean; cwd?: string; repo?: string; call?: Call }) {
  const t = useT();
  const newTab = useContext(OnNewTab);
  const [open, setOpen] = useState(false);
  const teams = useCloudTeams();
  const plan = useCloudPlan();
  const label = t("cloudOptions.label");
  const pickedFace = cloudOptionsFace(value, teams);
  const name = pickedFace ? `${label}: ${pickedFace}` : label;
  // No Cloud plan (`plan.state` `none`; `unknown` never locks): Cloud itself is locked, so the trigger shows a lock,
  // the menu leads with cmux NEXT Plus's Upgrade, and Team stays pickable so someone with a paid team can switch to
  // it directly.
  const locked = cloudPlanHoldsSend(plan);
  const entryPlan = CLOUD_PLAN_IDS[0];
  const handleChange = (patch: Partial<CloudOptionsState>) => {
    onChange(patch);
    if (isCloudSize(patch.size)) void call("cloud.spare.warm", { size: patch.size }).catch(() => undefined);
  };
  const currentTeam =
    (value.team ? teams.find((team) => team.id === value.team)?.name : undefined) ??
    teams.find((team) => team.active)?.name;
  // The size the chat starts with when it picks none (Settings > Machines > Default Machine Size).
  const defaultSize = useDefaultCloudSize();
  const sizeValue = cloudSizeCompact(isCloudSize(value.size) ? value.size : defaultSize);

  const [activeEnv, setActiveEnv] = useState<CloudEnvironment | null>(null);
  const [networkSaving, setNetworkSaving] = useState(false);
  const envReadSeq = useRef(0);

  useEffect(() => {
    if (!open || locked) return;
    const mine = ++envReadSeq.current;
    void call("cloud.environment.list", {})
      .then((list) => {
        if (mine !== envReadSeq.current) return;
        const environments = Array.isArray(list) ? (list as CloudEnvironment[]) : [];
        setActiveEnv(quickEnvironment(environments, value.environment, cwd, repo) ?? null);
      })
      .catch(() => {
        if (mine === envReadSeq.current) setActiveEnv(null);
      });
  }, [call, cwd, locked, open, repo, value.environment]);

  // The app's own Open Settings on the named page (`action.run` openSettings, on the person's click in the pane: a
  // pick in the popup panel counts too, AgentPaneView+Popup). A script-made `<scheme>://settings/…` link is only the
  // fallback for a page with no app (the gallery, the mock).
  // `environment`: Settings > Environments opens directly on that project's subpage and exact section (`?focus=<token>`).
  const openSettings = (section: SettingsSection, environment?: string) => {
    setOpen(false);
    call("action.run", { id: "openSettings", section, ...(environment ? { environment } : {}) }).catch(() =>
      openAppLink(settingsLink(environment ? `${SETTINGS_PATHS[section]}/${environment}` : SETTINGS_PATHS[section])),
    );
  };

  // Opens Settings > Environments directly on the chat's environment subpage and requested section.
  const openEnvironmentSetup = (part: ProjectSetupPart) => {
    setOpen(false);
    if (value.environment && value.environment !== AUTO_ENVIRONMENT) {
      openSettings("projects", projectFocusToken(value.environment, part));
      return;
    }
    if (activeEnv) {
      openSettings("projects", projectFocusToken(activeEnv.id, part));
      return;
    }
    void call("cloud.environment.list", {})
      .then((list) => {
        const environments = Array.isArray(list) ? (list as CloudEnvironment[]) : [];
        const matched = quickEnvironment(environments, value.environment, cwd, repo);
        const target = matched?.id ?? environmentForStart(value.environment);
        openSettings("projects", projectFocusToken(target, part));
      })
      .catch(() => openSettings("projects", projectFocusToken(environmentForStart(value.environment), part)));
  };

  const toggleNetworkAccess = (fullAccess: boolean) => {
    if (!activeEnv || disabled || networkSaving) return;
    const previous = activeEnv;
    const nextNetwork = { ...previous.network, mode: fullAccess ? ("full" as const) : ("limited" as const) };
    setActiveEnv({ ...previous, network: nextNetwork });
    setNetworkSaving(true);
    void call("cloud.environment.update", {
      id: previous.id,
      patch: { network: nextNetwork },
    })
      .then((updated) => {
        if (updated && typeof updated === "object" && "id" in updated && "network" in updated) {
          setActiveEnv(updated as CloudEnvironment);
        }
      })
      .catch(() => {
        setActiveEnv(previous);
      })
      .finally(() => {
        setNetworkSaving(false);
      });
  };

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
          <MenuItem
            data-value="cloudOptions.env"
            className="acpmux-cloud-options-sub"
            onSelect={() => openEnvironmentSetup("variables")}
          >
            <SubmenuRowLabel icon="credential.consent" label={t("cloudOptions.env.title")} />
          </MenuItem>
          <MenuItem
            data-value="cloudOptions.script"
            className="acpmux-cloud-options-sub"
            onSelect={() => openEnvironmentSetup("script")}
          >
            <SubmenuRowLabel icon="terminal" label={t("cloudOptions.script")} />
          </MenuItem>
          <MenuItem
            data-value="cloudOptions.secrets"
            className="acpmux-cloud-options-sub"
            onSelect={() => openEnvironmentSetup("secrets")}
          >
            <SubmenuRowLabel icon="security.lock" label={t("cloudOptions.secrets")} />
          </MenuItem>
          <div className="acpmux-cloud-options-network-row">
            <MenuItem
              data-value="cloudOptions.network"
              className="acpmux-cloud-options-sub acpmux-cloud-options-network-item"
              onSelect={() => openEnvironmentSetup("network")}
            >
              <SubmenuRowLabel icon="network" label={t("cloudOptions.network")} />
            </MenuItem>
            <span className="acpmux-cloud-options-network-toggle">
              <Switch
                size="sm"
                checked={activeEnv ? activeEnv.network.mode === "full" : true}
                disabled={disabled || locked || !activeEnv || networkSaving}
                aria-label={t("cloudOptions.network")}
                data-cloud-options-network-toggle=""
                onPointerDown={(event) => event.stopPropagation()}
                onPointerUp={(event) => event.stopPropagation()}
                onClick={(event) => event.stopPropagation()}
                onCheckedChange={toggleNetworkAccess}
              />
            </span>
          </div>
        </MenuPopup>
      </Menu>
    </span>
  );
}
