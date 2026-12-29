import { useContext, useEffect, useRef, useState } from "react";
import type { CloudEnvironment } from "../../../pages/cloud/environmentModel";
import { Menu, MenuButton, MenuItem, MenuPopup, MenuSeparator, Submenu } from "../../../ui/Menu";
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
import { folderDisplayName, matchingFolderEnvironment, publishCloudEnvironments, quickEnvironment } from "./envQuick";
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

/** Encodes a selected folder or repo that does not yet have a saved Cloud environment as an ASCII focus token
 *  (`project__<name>` or `repo__<owner>__<name>`) accepted by Swift `AgentPaneModel.settingsRoute`. */
const FOCUS_BAD_CHARS_RE = /[^A-Za-z0-9_-]+/g;
const FOCUS_EDGE_UNDERSCORE_RE = /^_+|_+$/g;

function cleanFocusPart(raw: string): string {
  return raw.trim().replace(FOCUS_BAD_CHARS_RE, "_").replace(FOCUS_EDGE_UNDERSCORE_RE, "");
}

function unconfiguredProjectFocus(cwd: string | undefined, repo: string | undefined): string | undefined {
  if (repo) {
    const slash = repo.indexOf("/");
    if (slash >= 0) {
      const nextSlash = repo.indexOf("/", slash + 1);
      const cleanOwner = cleanFocusPart(repo.slice(0, slash));
      const cleanName = cleanFocusPart(nextSlash < 0 ? repo.slice(slash + 1) : repo.slice(slash + 1, nextSlash));
      if (cleanOwner && cleanName) return `repo__${cleanOwner}__${cleanName}`.slice(0, 100);
    }
  }
  const folder = folderDisplayName(cwd);
  if (folder) {
    const clean = cleanFocusPart(folder);
    if (clean) return `project__${clean}`.slice(0, 100);
  }
  return undefined;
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
  };
  let currentTeam: string | undefined;
  let activeTeam: string | undefined;
  for (let i = 0; i < teams.length; i += 1) {
    const team = teams[i]!;
    if (value.team && team.id === value.team) {
      currentTeam = team.name;
      break;
    }
    if (activeTeam === undefined && team.active) activeTeam = team.name;
  }
  if (currentTeam === undefined) currentTeam = activeTeam;
  // The size the chat starts with when it picks none (Settings > Machines > Default Machine Size).
  const defaultSize = useDefaultCloudSize();
  const sizeValue = cloudSizeCompact(isCloudSize(value.size) ? value.size : defaultSize);

  const envScopeKey = `${value.environment ?? ""}|${cwd ?? ""}|${repo ?? ""}`;
  const [envLookup, setEnvLookup] = useState<{
    key: string;
    matched: CloudEnvironment | null;
    active: CloudEnvironment | null;
  } | null>(null);
  const [networkSaving, setNetworkSaving] = useState(false);
  const envReadSeq = useRef(0);
  const activeEnv = envLookup?.key === envScopeKey ? envLookup.active : null;
  const matchedEnv = envLookup?.key === envScopeKey ? envLookup.matched : null;

  useEffect(() => {
    if (!open || locked) return;
    const mine = ++envReadSeq.current;
    const scopeKey = envScopeKey;
    void call("cloud.environment.list", {})
      .then((list) => {
        if (mine !== envReadSeq.current) return;
        const environments = Array.isArray(list) ? (list as CloudEnvironment[]) : [];
        publishCloudEnvironments(environments);
        const matched = matchingFolderEnvironment(environments, cwd, repo) ?? null;
        const active = quickEnvironment(environments, value.environment, cwd, repo) ?? null;
        setEnvLookup({ key: scopeKey, matched, active });
      })
      .catch(() => {
        if (mine === envReadSeq.current) setEnvLookup({ key: scopeKey, matched: null, active: null });
      });
  }, [call, cwd, envScopeKey, locked, open, repo, value.environment]);

  // The app's own Open Settings on the named page (`action.run` openSettings, on the person's click in the pane: a
  // pick in the popup panel counts too, AgentPaneView+Popup). A script-made `<scheme>://settings/…` link is only the
  // fallback for a page with no app (the gallery, the mock).
  // `environment`: Settings > Environments opens directly on that project's subpage and exact section (`?focus=<token>`).
  const openSettings = (section: SettingsSection, environment?: string) => {
    setOpen(false);
    const params: Record<string, unknown> = { id: "openSettings", section };
    if (environment) params.environment = environment;
    call("action.run", params).catch(() =>
      openAppLink(settingsLink(environment ? `${SETTINGS_PATHS[section]}/${environment}` : SETTINGS_PATHS[section])),
    );
  };

  // Opens Settings > Environments directly on the chat's selected project/folder (or Default when No folder)
  // and scrolls straight to the requested section.
  // Always call `openSettings` synchronously inside the user's click gesture: awaiting `cloud.environment.list`
  // before `action.run` (`openSettings`) drops/races the gesture on the first click while EnvironmentsSetup
  // already resolves `project__<name>`, `repo__<owner>__<name>`, and bare section tokens against saved environments.
  const openEnvironmentSetup = (part: ProjectSetupPart) => {
    setOpen(false);
    const target =
      value.environment && value.environment !== AUTO_ENVIRONMENT
        ? value.environment
        : envLookup?.key === envScopeKey
          ? (matchedEnv?.id ??
            unconfiguredProjectFocus(cwd, repo) ??
            activeEnv?.id ??
            environmentForStart(value.environment))
          : (unconfiguredProjectFocus(cwd, repo) ?? environmentForStart(value.environment));
    openSettings("projects", projectFocusToken(target, part));
  };

  const toggleNetworkAccess = (fullAccess: boolean) => {
    if (!activeEnv || disabled || networkSaving) return;
    const previous = activeEnv;
    const scopeKey = envScopeKey;
    const nextNetwork = { ...previous.network, mode: fullAccess ? ("full" as const) : ("limited" as const) };
    const optimistic = { ...previous, network: nextNetwork };
    setEnvLookup((current) =>
      current && current.key === scopeKey
        ? {
            ...current,
            active: optimistic,
            matched: current.matched?.id === previous.id ? optimistic : current.matched,
          }
        : current,
    );
    setNetworkSaving(true);
    void call("cloud.environment.update", {
      id: previous.id,
      patch: { network: nextNetwork },
    })
      .then((updated) => {
        if (updated && typeof updated === "object" && "id" in updated && "network" in updated) {
          const next = updated as CloudEnvironment;
          setEnvLookup((current) =>
            current && current.key === scopeKey
              ? {
                  ...current,
                  active: next,
                  matched: current.matched?.id === next.id ? next : current.matched,
                }
              : current,
          );
        }
      })
      .catch(() => {
        setEnvLookup((current) =>
          current && current.key === scopeKey
            ? {
                ...current,
                active: previous,
                matched: current.matched?.id === previous.id ? previous : current.matched,
              }
            : current,
        );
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
          <MenuItem
            data-value="cloudOptions.network"
            className="acpmux-cloud-options-sub acpmux-cloud-options-network-item"
            closeOnClick={false}
            disabled={disabled || locked || !activeEnv || networkSaving}
            onSelect={() => {
              const currentFull = activeEnv ? activeEnv.network.mode === "full" : true;
              toggleNetworkAccess(!currentFull);
            }}
            trailing={
              <span
                className="ui-switch acpmux-cloud-options-network-switch"
                data-size="sm"
                data-checked={activeEnv ? (activeEnv.network.mode === "full" ? "" : undefined) : ""}
                data-disabled={disabled || locked || !activeEnv || networkSaving ? "" : undefined}
                data-cloud-options-network-toggle=""
                aria-hidden="true"
              >
                <span className="ui-switch-thumb" />
              </span>
            }
          >
            <SubmenuRowLabel icon="network" label={t("cloudOptions.network")} />
          </MenuItem>
        </MenuPopup>
      </Menu>
    </span>
  );
}
