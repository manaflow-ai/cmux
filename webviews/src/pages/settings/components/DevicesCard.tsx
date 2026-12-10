// Settings > Devices: this Mac and the person's other hardware devices on the device hub
// (docs/device-hub), who may use Mac Screen on this Mac, team join consent switches, and recent
// Mac Screen activity. Cloud VMs belong in Settings > Cloud and are excluded from Other Devices.
// The host sends the screen as data with every text localized (`cmux.settings.devices.state`, live
// through `cmux.settings.devices.changed`) and runs each gesture (`cmux.settings.devices.run`).
import { useCallback, useEffect, useId, useMemo, useRef, useState } from "react";
import { RemoteHostsExperiment } from "./RemoteHostsExperiment";
import { EmptyCallout } from "./EmptyCallout";
import { Button } from "../../../ui/Button";
import { DEVICE_SYMBOLS, deviceKindOf, type DeviceKind } from "../../../ui/deviceKinds";
import type { CloudMachine } from "../../cloud/ops";
import { Icon } from "../icons";
import { Input } from "../../../ui/Input";
import { Menu, MenuButton, MenuItem, MenuPopup, MenuSeparator } from "../../../ui/Menu";
import { useSettingsState, useStore } from "../context";
import { revealRow } from "../keyboard";
import { joinConsentKey } from "../search";
import { cloudMachinesQuery } from "../sectionQueries";
import type { SettingsStore } from "../store";
import { t } from "../strings";
import { Select } from "../editors/Select";
import { Switch } from "../editors/ToggleEditor";
import type {
  DevicesDevice,
  DevicesJoinState,
  DevicesLabels,
  DevicesRun,
  DevicesRunResult,
  DevicesState,
} from "../ops";
import { Highlight } from "./Highlight";
import { isCloudOtherDevice } from "./devicesFilter";

function stripEllipsis(label: string): string {
  return label.replace(/(\.\.\.|…)+$/u, "").trim();
}

function HubMark() {
  return (
    <span className="accounts-service-icon" aria-hidden="true">
      <Icon name="display" />
    </span>
  );
}

function deviceIconName(kind: DeviceKind): string {
  switch (kind) {
    case "iphone":
      return "iphone";
    case "ipad":
      return "ipad";
    case "macbook":
      return "macbook";
    case "mac-mini":
      return "mac-mini";
    case "linux-server":
      return "server.rack";
    case "cloud":
      return "cloud";
    default:
      return "display";
  }
}

/** Unified 16x16 1.4px outline stroke device icon matching the rest of Settings. */
function SettingsDeviceGlyph({ kind, offline }: { kind?: string | null; offline: boolean }) {
  const resolved: DeviceKind = deviceKindOf(kind) ?? "generic";
  return (
    <span
      className="devices-glyph-host"
      data-device={resolved}
      data-symbol={DEVICE_SYMBOLS[resolved]}
      data-offline={offline || undefined}
      aria-hidden="true"
    >
      <Icon name={deviceIconName(resolved)} className="ui-device-glyph devices-glyph" />
    </span>
  );
}

/** Exact Computer Use parity checkmark + "Allowed" text (no pill badge). */
function AllowedGrant({ label }: { label: string }) {
  return (
    <span className="computer-use-status-text" data-granted="true">
      <svg
        className="agent-tools-check"
        width="14"
        height="14"
        viewBox="0 0 14 14"
        fill="none"
        stroke="currentColor"
        strokeWidth="1.75"
        strokeLinecap="round"
        strokeLinejoin="round"
        aria-hidden="true"
      >
        <path d="M2.8 7.4 5.7 10.3 11.2 4.2" />
      </svg>
      {label}
    </span>
  );
}

/** `focus` is the route's focused key: a join consent switch's (`devices.join.control`) is revealed,
 * scrolled to with its switch focused. */
export function DevicesCard({ focus = null }: { focus?: string | null }) {
  const store = useStore();
  const { devices, host } = useSettingsState();
  const join = host?.devices_join ?? null;
  // Like Accounts: the host reads again when the card mounts (a stable callback ref runs once per mount).
  const mounted = useCallback(
    (node: HTMLDivElement | null) => {
      if (node) void store.runDevices({ action: "refresh" });
    },
    [store],
  );
  return (
    <div className="devices" data-card="devices" ref={mounted}>
      {devices && <DevicesBody state={devices} join={join} focus={focus} />}
      {!devices && join && <JoinGroup join={join} focus={focus} />}
      <RemoteHostsExperiment />
    </div>
  );
}

/**
 * This Mac joined to a team with the one-line join: what it joined as, and its Screen sharing and
 * Control switches, off until the person turns one on here (the host takes an on only from the
 * person's own click, then over a line acpmux proves as the person; off always works).
 */
export function JoinGroup({
  join,
  focus = null,
  only = null,
}: {
  join: DevicesJoinState;
  focus?: string | null;
  only?: ReadonlySet<string> | null;
}) {
  const store = useStore();
  const [setting, setSetting] = useState<string | null>(null);
  const [refusal, setRefusal] = useState<string | null>(null);
  const errors = [refusal, join.error].filter(
    (text, index, all): text is string => !!text && all.indexOf(text) === index,
  );
  const titleId = useId();
  return (
    <section className="group" data-devices-group="join">
      <h3 className="group-title">{join.title}</h3>
      <div className="rows">
        {!only && (
          <div className="row">
            <div className="row-main">
              <div className="row-label">
                <div className="row-title" data-devices-join="">
                  {join.joined}
                </div>
                <div className="row-help">{join.help}</div>
              </div>
            </div>
          </div>
        )}
        {join.switches
          .filter((item) => !only || only.has(joinConsentKey(item.surface)))
          .map((item) => (
            <div
              className="row"
              key={item.surface}
              data-devices-join-consent={item.surface}
              data-row-key={joinConsentKey(item.surface)}
              tabIndex={-1}
              ref={focus === joinConsentKey(item.surface) ? revealRow : undefined}
            >
              <div className="row-main">
                <div className="row-label">
                  <div className="row-title" id={`${titleId}-${item.surface}`}>
                    <Highlight text={item.title} />
                  </div>
                  <div className="row-help">
                    <Highlight text={item.help} />
                  </div>
                </div>
                <div className="row-control">
                  <Switch
                    checked={item.on}
                    disabled={join.busy || !join.known || setting !== null}
                    labelId={`${titleId}-${item.surface}`}
                    onToggle={(on) => {
                      setSetting(item.surface);
                      setRefusal(null);
                      void store
                        .setJoinConsent(item.surface, on)
                        .then(setRefusal)
                        .finally(() => setSetting(null));
                    }}
                  />
                </div>
              </div>
            </div>
          ))}
        {errors.map((error) => (
          <div className="row" key={error}>
            <div className="row-help" role="alert">
              {error}
            </div>
          </div>
        ))}
        {join.revoke_all && !only && (
          <div className="row">
            <div className="row-main">
              <div className="row-label" />
              <div className="row-control">
                <Button
                  type="button"
                  className="button"
                  data-devices-join-action="revokeAll"
                  disabled={join.busy || setting !== null}
                  onClick={() => {
                    setSetting("all");
                    void (async () => {
                      for (const item of join.switches) await store.setJoinConsent(item.surface, false);
                    })().finally(() => setSetting(null));
                  }}
                >
                  {join.revoke_all}
                </Button>
              </div>
            </div>
          </div>
        )}
      </div>
    </section>
  );
}

/** One gesture with its failure kept for the control that sent it. */
function useRun(): [string | null, (run: DevicesRun) => Promise<DevicesRunResult>, (error: string | null) => void] {
  const store = useStore();
  const [error, setError] = useState<string | null>(null);
  const run = useCallback(
    async (gesture: DevicesRun) => {
      const result = await store.runDevices(gesture);
      setError(result.error ?? null);
      return result;
    },
    [store],
  );
  return [error, run, setError];
}

function RunError({ error }: { error: string | null }) {
  return error ? (
    <div className="row-error" data-devices-error="">
      {error}
    </div>
  ) : null;
}

function useCloudMachines(store: SettingsStore, enabled: boolean): readonly CloudMachine[] | null {
  const options = useMemo(() => cloudMachinesQuery(store), [store]);
  const readCached = useCallback(
    () => store.queryClient.getQueryData<CloudMachine[] | null>(options.queryKey) ?? null,
    [store, options],
  );
  const [machines, setMachines] = useState<readonly CloudMachine[] | null>(readCached);
  useEffect(() => {
    let active = true;
    setMachines(readCached());
    const unsubscribe = store.queryClient.getQueryCache().subscribe((event) => {
      if (
        active &&
        event.query.queryKey[0] === options.queryKey[0] &&
        event.query.queryKey[1] === options.queryKey[1]
      ) {
        setMachines(readCached());
      }
    });
    if (enabled) {
      void store.queryClient
        .ensureQueryData({ ...options, revalidateIfStale: true })
        .then((data) => {
          if (active) setMachines(data ?? null);
        })
        .catch(() => undefined);
    }
    return () => {
      active = false;
      unsubscribe();
    };
  }, [store, options, enabled, readCached]);
  return machines;
}

function DevicesBody({
  state,
  join,
  focus,
}: {
  state: DevicesState;
  join: DevicesJoinState | null;
  focus: string | null;
}) {
  const store = useStore();
  const [error, run] = useRun();
  const cloudMachines = useCloudMachines(store, state.available);
  // Cloud VMs live under Settings > Cloud; Other Devices stays focused on persistent personal hardware.
  const otherDevices = useMemo(
    () => state.others.filter((device) => !isCloudOtherDevice(device, cloudMachines)),
    [state.others, cloudMachines],
  );
  const { labels } = state;
  const needsBannerCard = !state.available || Boolean(state.signIn) || Boolean(state.error) || Boolean(error);

  const header = needsBannerCard ? (
    <section className="group" data-devices-header="">
      <div className="rows">
        <div className="row accounts-row">
          <div className="row-main">
            <HubMark />
            <div className="row-label">
              <div className="row-title" data-devices-status="">
                {state.status.text}
              </div>
              {state.available && state.error && (
                <div className="row-error" data-devices-state-error="">
                  {state.error}
                </div>
              )}
              <RunError error={error} />
            </div>
            {state.available && state.signIn && (
              <div className="row-control accounts-buttons">
                <Button
                  type="button"
                  variant="solid"
                  className="button accounts-primary-btn"
                  data-devices-action="signIn"
                  onClick={() => void run({ action: "signIn" })}
                >
                  {state.signIn}
                </Button>
              </div>
            )}
          </div>
        </div>
      </div>
    </section>
  ) : null;

  // Without a device hub in this build the card says so; a joined Mac's consent still shows.
  if (!state.available)
    return (
      <>
        {header}
        {join && <JoinGroup join={join} focus={focus} />}
      </>
    );

  return (
    <>
      {header}
      {state.thisDevice && (
        <section className="group" data-devices-group="this">
          <h3 className="group-title">{state.labels.thisDeviceSection}</h3>
          <div className="rows">
            <DeviceRow device={state.thisDevice} labels={labels} />
          </div>
        </section>
      )}
      {join && <JoinGroup join={join} focus={focus} />}
      {state.sharing && <SharingGroup sharing={state.sharing} labels={labels} />}
      <section className="group" data-devices-group="others">
        <h3 className="group-title">{labels.othersSection}</h3>
        {otherDevices.length === 0 ? (
          <div className="rows">
            <div className="row row-callout">
              <EmptyCallout icon="devices" body={labels.noOthers} bodyAttr={{ "data-devices-empty": "others" }} />
            </div>
          </div>
        ) : (
          <div className="rows">
            {otherDevices.map((device) => (
              <DeviceRow key={device.id} device={device} labels={labels} />
            ))}
          </div>
        )}
      </section>
      {state.history.length > 0 && <HistoryGroup state={state} />}
    </>
  );
}

/** Removal asks first, inline, with the host's texts. */
function Confirm({
  title,
  body,
  confirm,
  cancel,
  onConfirm,
  onCancel,
}: {
  title: string;
  body: string;
  confirm: string;
  cancel: string;
  onConfirm: () => void;
  onCancel: () => void;
}) {
  return (
    // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role
    <div className="accounts-form devices-inline-panel" data-devices-confirm="" role="group" aria-label={title}>
      <div className="row-title">{title}</div>
      {body && <div className="row-help">{body}</div>}
      <div className="accounts-buttons">
        <Button
          danger
          type="button"
          className="button danger"
          data-devices-confirm-action="confirm"
          onClick={onConfirm}
        >
          {confirm}
        </Button>
        <Button type="button" className="button" data-devices-confirm-action="cancel" onClick={onCancel}>
          {cancel}
        </Button>
      </div>
    </div>
  );
}

function DeviceRow({ device, labels }: { device: DevicesDevice; labels: DevicesLabels }) {
  const store = useStore();
  const [error, run, setError] = useRun();
  const [mode, setMode] = useState<"rename" | "remove" | null>(null);
  const [name, setName] = useState(device.name);
  const [copied, setCopied] = useState(false);
  const copyTimer = useRef<number | null>(null);
  const titleId = useId();
  useEffect(
    () => () => {
      if (copyTimer.current !== null) window.clearTimeout(copyTimer.current);
    },
    [],
  );
  const rename = async () => {
    const result = await run({ action: "rename", id: device.id, name: name.trim() });
    if (!result.error) setMode(null);
  };
  const remove = async () => {
    const result = await run({ action: "remove", id: device.id });
    if (!result.error) setMode(null);
  };
  const copyFingerprint = async () => {
    const full = device.fingerprintFull ?? device.fingerprint;
    if (!full) return;
    await store.copy(full);
    setCopied(true);
    if (copyTimer.current !== null) window.clearTimeout(copyTimer.current);
    copyTimer.current = window.setTimeout(() => {
      copyTimer.current = null;
      setCopied(false);
    }, 1600);
  };
  const renameLabel = stripEllipsis(labels.rename);
  const removeLabel = stripEllipsis(labels.remove);
  const copyFingerprintLabel = copied
    ? t("settingsPage.tailnet.copied")
    : `${labels.copy} ${labels.fingerprint.toLowerCase()}`;

  return (
    <div
      className="row accounts-row devices-device"
      data-device={device.id}
      data-this-device={device.thisDevice ? "" : undefined}
    >
      <div className="row-main">
        <span
          className="accounts-service-icon devices-service-icon"
          data-offline={!device.online || undefined}
          aria-hidden="true"
        >
          <SettingsDeviceGlyph kind={device.kind} offline={!device.online} />
        </span>
        <div className="row-label">
          <div className="accounts-title-line devices-title" id={titleId}>
            <span className="row-title" data-device-name="">
              {device.name}
            </span>
            {!device.thisDevice && device.online && (
              <span className="devices-online-inline">
                <span className="devices-meta-sep" aria-hidden="true">
                  ·
                </span>
                <span className="devices-online-dot" aria-hidden="true" />
                <span data-device-presence="online">{device.presence}</span>
              </span>
            )}
          </div>
          <div className="row-help devices-meta">
            <span>{device.platform}</span>
            {!device.thisDevice && !device.online && (
              <>
                <span className="devices-meta-sep" aria-hidden="true">
                  ·
                </span>
                <span data-device-presence="offline">{device.presence}</span>
              </>
            )}
            {device.sharesText && (
              <>
                <span className="devices-meta-sep" aria-hidden="true">
                  ·
                </span>
                <span data-device-shares="">{device.sharesText}</span>
              </>
            )}
          </div>
        </div>
        <div className="row-control devices-controls accounts-buttons">
          {device.screenAction && !device.screenAction.disabled && (
            <Button
              type="button"
              className="button devices-screen-action"
              aria-label={device.screenAction.title}
              title={device.screenAction.title}
              data-device-action={device.screenAction.kind === "share" ? "shareScreen" : "viewScreen"}
              aria-describedby={titleId}
              onClick={() =>
                void run(
                  device.screenAction!.kind === "share"
                    ? { action: "shareThisMac", id: device.id }
                    : { action: "openScreen", id: device.id },
                )
              }
            >
              <Icon name={device.screenAction.kind === "share" ? "arrow.up.to.line" : "eye"} />
              <span>{device.screenAction.title}</span>
            </Button>
          )}
          {!device.thisDevice && device.access !== null && (
            <span className="devices-access" data-device-access="">
              <span className="visually-hidden" id={`${titleId}-access`}>
                {labels.access}
              </span>
              <Select
                value={device.access}
                disabled={false}
                labelId={`${titleId}-access`}
                onChange={(scope) =>
                  void run({ action: "setAccess", id: device.id, scope: scope as NonNullable<DevicesDevice["access"]> })
                }
              >
                {labels.accessOptions.map((option) => (
                  <option key={option.value} value={option.value}>
                    {option.title}
                  </option>
                ))}
              </Select>
            </span>
          )}
          <Menu>
            <MenuButton
              variant="ghost"
              size="sm"
              className="ui-btn models-more"
              aria-haspopup="menu"
              label={device.name}
              data-menu={`device-${device.id}`}
            >
              <Icon name="ellipsis" />
            </MenuButton>
            <MenuPopup align="end" className="models-row-menu" label={device.name}>
              {(device.fingerprintFull || device.fingerprint) && (
                <MenuItem
                  data-value="copyFingerprint"
                  onSelect={() => {
                    void copyFingerprint();
                  }}
                >
                  {copyFingerprintLabel}
                </MenuItem>
              )}
              <MenuItem
                data-value="rename"
                onSelect={() => {
                  setName(device.name);
                  setError(null);
                  setMode("rename");
                }}
              >
                {renameLabel}
              </MenuItem>
              <MenuSeparator />
              <MenuItem
                destructive
                data-value="remove"
                onSelect={() => {
                  setError(null);
                  setMode("remove");
                }}
              >
                {removeLabel}
              </MenuItem>
            </MenuPopup>
          </Menu>
        </div>
      </div>
      {(mode !== null || error) && (
        <div className="accounts-body accounts-body-flush">
          {mode === "rename" && (
            <form
              className="accounts-form devices-form devices-inline-panel"
              data-device-rename=""
              onSubmit={(event) => {
                event.preventDefault();
                if (name.trim()) void rename();
              }}
            >
              <div className="row-title">{labels.renameTitle}</div>
              <div className="devices-rename-row">
                <Input
                  className="field"
                  type="text"
                  aria-label={labels.nameField}
                  placeholder={labels.nameField}
                  value={name}
                  onChange={(event) => setName(event.target.value)}
                />
                <div className="accounts-buttons">
                  <Button
                    type="submit"
                    variant="solid"
                    className="button accounts-primary-btn"
                    data-device-action="saveName"
                    disabled={!name.trim()}
                  >
                    {labels.save}
                  </Button>
                  <Button
                    type="button"
                    className="button"
                    data-device-action="cancelRename"
                    onClick={() => setMode(null)}
                  >
                    {labels.cancel}
                  </Button>
                </div>
              </div>
            </form>
          )}
          {mode === "remove" && (
            <Confirm
              title={device.removeConfirm.title}
              body={device.removeConfirm.body}
              confirm={device.removeConfirm.confirm}
              cancel={labels.cancel}
              onConfirm={() => void remove()}
              onCancel={() => setMode(null)}
            />
          )}
          <RunError error={error} />
        </div>
      )}
    </div>
  );
}

function SharingGroup({ sharing, labels }: { sharing: NonNullable<DevicesState["sharing"]>; labels: DevicesLabels }) {
  const [error, run] = useRun();
  const [agentsError, runAgents] = useRun();
  const titleId = useId();
  const agentsTitleId = useId();
  return (
    <section className="group" data-devices-group="sharing">
      <h3 className="group-title">{labels.sharingSection}</h3>
      <div className="rows">
        <div className="row" data-devices-sharing="">
          <div className="row-main">
            <div className="row-label">
              <div className="row-title" id={titleId}>
                {labels.sharingToggle}
              </div>
              <div className="row-help">{labels.sharingDetail}</div>
            </div>
            <div className="row-control">
              <Switch
                checked={sharing.on}
                disabled={sharing.busy}
                labelId={titleId}
                onToggle={(on) => void run({ action: "setSharing", on })}
              />
            </div>
          </div>
          <RunError error={error} />
        </div>
        {/* The account's standing permission: one click here is the person's consent (the hub audits it). */}
        <div className="row" data-devices-agents="">
          <div className="row-main">
            <div className="row-label">
              <div className="row-title" id={agentsTitleId}>
                {labels.agentsToggle}
              </div>
              <div className="row-help">{labels.agentsDetail}</div>
            </div>
            <div className="row-control">
              <Switch
                checked={sharing.agentsMayShare}
                disabled={sharing.busy}
                labelId={agentsTitleId}
                onToggle={(on) => void runAgents({ action: "setAgentsMayShare", on })}
              />
            </div>
          </div>
          <RunError error={agentsError} />
        </div>
        {sharing.on &&
          sharing.permissions.map((permission) => (
            <div className="row" key={permission.id} data-devices-permission={permission.id}>
              <div className="row-main">
                <div className="row-label">
                  <div className="row-title">{permission.title}</div>
                  <div className="row-help">{permission.detail}</div>
                </div>
                <div className="row-control">
                  {permission.granted ? (
                    <AllowedGrant label={labels.allowed} />
                  ) : (
                    <Button
                      type="button"
                      className="button"
                      data-devices-action="openPermission"
                      onClick={() => void run({ action: "openPermission", id: permission.id })}
                    >
                      {labels.openSettings}
                    </Button>
                  )}
                </div>
              </div>
            </div>
          ))}
      </div>
    </section>
  );
}

function HistoryGroup({ state }: { state: DevicesState }) {
  const { labels } = state;
  return (
    <section className="group" data-devices-group="history">
      <h3 className="group-title">{labels.historySection}</h3>
      <div className="rows">
        {state.history.map((row) => {
          const details = [row.scope, row.detail, row.duration].filter(Boolean).join(" · ");
          return (
            <div className="row" key={row.id} data-history={row.id}>
              <div className="row-main">
                <div className="row-label">
                  <div className="row-title">
                    {row.eventText} · {row.device}
                  </div>
                  {details && <div className="row-help">{details}</div>}
                </div>
                <div className="row-control devices-time">{row.time}</div>
              </div>
            </div>
          );
        })}
      </div>
    </section>
  );
}
