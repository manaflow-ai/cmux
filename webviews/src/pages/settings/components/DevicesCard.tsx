// Settings > Devices: this Mac and the person's other devices on the device hub (docs/device-hub),
// who may use Mac Screen on this Mac, the relays this Mac knows and the access history. The host
// sends the screen as data with every text localized (`cmux.settings.devices.state`, live through
// `cmux.settings.devices.changed`) and runs each gesture (`cmux.settings.devices.run`); the page
// only draws and forwards. A relay secret typed in the editor lives in that form's state until it
// is sent, never in the store, is cleared after Save, and is never drawn back.
import { useCallback, useEffect, useId, useRef, useState, type ReactNode } from "react";
import { RemoteHostsExperiment } from "./RemoteHostsExperiment";
import { EmptyCallout } from "./EmptyCallout";
import { Button } from "../../../ui/Button";
import { DeviceGlyph } from "../../../ui/DeviceGlyph";
import { deviceKindOf } from "../../../ui/deviceKinds";
import { Icon } from "../icons";
import { Input } from "../../../ui/Input";
import { useSettingsState, useStore } from "../context";
import { revealRow } from "../keyboard";
import { joinConsentKey } from "../search";
import { t } from "../strings";
import { Highlight } from "./Highlight";
import { Select } from "../editors/Select";
import { Switch } from "../editors/ToggleEditor";
import type {
  DevicesDevice,
  DevicesJoinState,
  DevicesLabels,
  DevicesRelay,
  DevicesRelayDraft,
  DevicesRelayMode,
  DevicesRun,
  DevicesRunResult,
  DevicesState,
  DevicesTone,
} from "../ops";
import { WithFacts } from "../../../agent-session/acpmux/chips/FactsHoverCard";

function statusToneOf(tone: DevicesTone): string {
  switch (tone) {
    case "success":
      return "success";
    case "attention":
      return "attention";
    case "danger":
      return "danger";
    default:
      return "quiet";
  }
}

function HubMark() {
  return (
    <span className="accounts-service-icon" aria-hidden="true">
      <svg
        viewBox="0 0 18 18"
        width="20"
        height="20"
        fill="none"
        stroke="currentColor"
        strokeWidth="1.45"
        strokeLinecap="round"
        strokeLinejoin="round"
      >
        <rect x="2.25" y="3.5" width="13.5" height="9" rx="1.75" />
        <path d="M1.25 14.5h15.5" />
      </svg>
    </span>
  );
}

function RelayMark() {
  return (
    <span className="accounts-service-icon" aria-hidden="true">
      <svg
        viewBox="0 0 18 18"
        width="20"
        height="20"
        fill="none"
        stroke="currentColor"
        strokeWidth="1.45"
        strokeLinecap="round"
        strokeLinejoin="round"
      >
        <circle cx="9" cy="9" r="6.5" />
        <path d="M2.75 9h12.5" />
        <path d="M9 2.5a9.5 9.5 0 0 1 2.75 6.5A9.5 9.5 0 0 1 9 15.5 9.5 9.5 0 0 1 6.25 9 9.5 9.5 0 0 1 9 2.5Z" />
      </svg>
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
 * person's own click, then over a line acpmux proves as the person; off always works). Each switch's row
 * is the place a deep link or Settings search opens (`devices.join.<surface>`, Swift `SettingsPageAnchor`):
 * the focused one is revealed. In search results only the matching switches show (`only`), with the
 * query marked, and neither the joined line nor Turn All Off.
 */
export function JoinGroup({
  join,
  focus = null,
  only = null,
  query = "",
}: {
  join: DevicesJoinState;
  focus?: string | null;
  only?: ReadonlySet<string> | null;
  query?: string;
}) {
  const store = useStore();
  const [setting, setSetting] = useState<string | null>(null);
  // The host's refusal of the last switch press itself (not the person's own click): shown, never silent.
  const [refusal, setRefusal] = useState<string | null>(null);
  // Both when they differ: a later host error (a failed read) never hides behind an older refusal.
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
                    <Highlight text={item.title} query={query} />
                  </div>
                  <div className="row-help">
                    <Highlight text={item.help} query={query} />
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
                {/* Off always works, from any input: turning every switch off needs no record to be read. */}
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

function Status({ tone, children }: { tone: DevicesTone; children: ReactNode }) {
  return (
    <span className="accounts-status devices-status-pill" data-status={statusToneOf(tone)} data-tone={tone}>
      {children}
    </span>
  );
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
  const [error, run] = useRun();
  const [showAdvanced, setShowAdvanced] = useState(false);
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
            {state.available && (
              <div className="row-control accounts-buttons">
                {state.signIn && (
                  <Button
                    type="button"
                    variant="solid"
                    className="button accounts-primary-btn"
                    data-devices-action="signIn"
                    onClick={() => void run({ action: "signIn" })}
                  >
                    {state.signIn}
                  </Button>
                )}
                <Button
                  type="button"
                  variant="ghost"
                  size="sm"
                  className="accounts-sec-action"
                  data-devices-action="refresh"
                  onClick={() => void run({ action: "refresh" })}
                >
                  {labels.refresh}
                </Button>
              </div>
            )}
          </div>
        </div>
      </div>
    </section>
  ) : (
    <div className="devices-topbar" data-devices-header="">
      <Status tone={state.status.tone}>
        <span data-devices-status="">{state.status.text}</span>
      </Status>
      <Button
        type="button"
        variant="ghost"
        size="sm"
        className="accounts-sec-action"
        data-devices-action="refresh"
        onClick={() => void run({ action: "refresh" })}
      >
        {labels.refresh}
      </Button>
    </div>
  );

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
        {state.others.length === 0 ? (
          <div className="rows">
            <div className="row row-callout">
              <EmptyCallout icon="devices" body={labels.noOthers} bodyAttr={{ "data-devices-empty": "others" }} />
            </div>
          </div>
        ) : (
          <div className="rows">
            {state.others.map((device) => (
              <DeviceRow key={device.id} device={device} labels={labels} />
            ))}
          </div>
        )}
      </section>
      <div className="devices-advanced-bar">
        <Button
          bare
          type="button"
          className="devices-advanced-toggle"
          aria-expanded={showAdvanced}
          data-devices-advanced-toggle=""
          onClick={() => setShowAdvanced((was) => !was)}
        >
          <span>{showAdvanced ? "Hide relays and history" : "Relays and history"}</span>
          <svg
            className="bg-shelf-chevron"
            width="12"
            height="12"
            viewBox="0 0 16 16"
            fill="none"
            stroke="currentColor"
            strokeWidth="1.65"
            strokeLinecap="round"
            strokeLinejoin="round"
            aria-hidden="true"
          >
            <path d="m4.2 6.2 3.8 3.8 3.8-3.8" />
          </svg>
        </Button>
      </div>
      {showAdvanced && (
        <>
          <RelaysGroup relays={state.relays} labels={labels} />
          <HistoryGroup state={state} />
        </>
      )}
    </>
  );
}

/** Removal and relay deletion ask first, inline, with the host's texts. */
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
    if (!device.fingerprintFull) return;
    await store.copy(device.fingerprintFull);
    setCopied(true);
    if (copyTimer.current !== null) window.clearTimeout(copyTimer.current);
    copyTimer.current = window.setTimeout(() => {
      copyTimer.current = null;
      setCopied(false);
    }, 1600);
  };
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
          <DeviceGlyph
            kind={deviceKindOf(device.kind) ?? "generic"}
            className="devices-glyph"
            width={20}
            height={20}
            offline={!device.online}
          />
        </span>
        <div className="row-label">
          <div className="accounts-title-line devices-title" id={titleId}>
            <span className="row-title" data-device-name="">
              {device.name}
            </span>
            {device.thisDevice && (
              <span className="accounts-badge devices-badge" data-device-badge="">
                {labels.thisDeviceBadge}
              </span>
            )}
            {!device.thisDevice && (
              <Status tone={device.online ? "success" : "neutral"}>
                <span data-device-presence={device.online ? "online" : "offline"}>{device.presence}</span>
              </Status>
            )}
          </div>
          <div className="row-help devices-meta">
            <span>{device.platform}</span>
            {device.sharesText && (
              <>
                <span className="devices-meta-sep" aria-hidden="true">
                  ·
                </span>
                <span data-device-shares="">{device.sharesText}</span>
              </>
            )}
          </div>
          {device.fingerprint && (
            <div className="devices-fingerprint-row" data-device-fingerprint="">
              <span className="devices-fingerprint-label">{labels.fingerprint}</span>
              <WithFacts facts={[{ value: device.fingerprintFull ?? "", code: true }]}>
                {(facts) => (
                  <code {...facts} className="devices-fingerprint-code font-mono selectable">
                    {device.fingerprint}
                  </code>
                )}
              </WithFacts>
              {device.fingerprintFull && (
                <Button
                  type="button"
                  variant="ghost"
                  size="sm"
                  className="devices-copy"
                  data-device-copy-fingerprint=""
                  onClick={() => void copyFingerprint()}
                >
                  {copied ? t("settingsPage.tailnet.copied") : labels.copy}
                </Button>
              )}
            </div>
          )}
        </div>
        <div className="row-control devices-controls accounts-buttons">
          {device.screenAction && (
            <Button
              type="button"
              className="button devices-screen-action"
              aria-label={device.screenAction.title}
              title={device.screenAction.title}
              data-device-action={device.screenAction.kind === "share" ? "shareScreen" : "viewScreen"}
              aria-describedby={titleId}
              disabled={device.screenAction.disabled}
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
              <span className="devices-access-label" id={`${titleId}-access`}>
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
          <Button
            type="button"
            className="button"
            data-device-action="rename"
            aria-describedby={titleId}
            onClick={() => {
              setName(device.name);
              setError(null);
              setMode("rename");
            }}
          >
            {labels.rename}
          </Button>
          <Button
            danger
            variant="ghost"
            type="button"
            className="button accounts-ghost-danger"
            data-device-action="remove"
            aria-describedby={titleId}
            onClick={() => {
              setError(null);
              setMode("remove");
            }}
          >
            {labels.remove}
          </Button>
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
                    <Status tone="success">{labels.allowed}</Status>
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

function RelaysGroup({ relays, labels }: { relays: DevicesRelay[]; labels: DevicesLabels }) {
  // `null`: no editor; `"new"`: Add Relay…; else the id of the relay being edited.
  const [editing, setEditing] = useState<string | null>(null);
  const edited = editing && editing !== "new" ? (relays.find((relay) => relay.id === editing) ?? null) : null;
  return (
    <section className="group" data-devices-group="relays">
      <div className="accounts-sec-head">
        <h3 className="group-title">{labels.relaysSection}</h3>
        <Button
          type="button"
          variant="ghost"
          size="sm"
          className="accounts-sec-action"
          data-devices-action="addRelay"
          disabled={editing === "new"}
          onClick={() => setEditing("new")}
        >
          {labels.addRelay}
        </Button>
      </div>
      {labels.relaysHelp && <p className="accounts-sec-desc">{labels.relaysHelp}</p>}
      <div className="rows">
        {editing === "new" && (
          <div className="row accounts-row">
            <RelayEditor key="new" relay={null} labels={labels} onDone={() => setEditing(null)} />
          </div>
        )}
        {relays.length === 0 ? (
          <div className="row row-callout">
            <EmptyCallout icon="link" body={labels.relaysEmpty} bodyAttr={{ "data-devices-empty": "relays" }} />
          </div>
        ) : (
          relays.map((relay) => (
            <RelayRow key={relay.id} relay={relay} labels={labels} onEdit={() => setEditing(relay.id)}>
              {edited?.id === relay.id && (
                <RelayEditor key={relay.id} relay={relay} labels={labels} onDone={() => setEditing(null)} />
              )}
            </RelayRow>
          ))
        )}
      </div>
    </section>
  );
}

function RelayRow({
  relay,
  labels,
  onEdit,
  children,
}: {
  relay: DevicesRelay;
  labels: DevicesLabels;
  onEdit: () => void;
  children: ReactNode;
}) {
  const [error, run, setError] = useRun();
  const [confirming, setConfirming] = useState(false);
  const [checked, setChecked] = useState<string | null>(null);
  const titleId = useId();
  const check = async () => {
    setChecked(null);
    const result = await run({ action: "checkRelay", id: relay.id });
    setChecked(result.text ?? null);
  };
  const remove = async () => {
    const result = await run({ action: "deleteRelay", id: relay.id });
    if (!result.error) setConfirming(false);
  };
  const hasExpansion = confirming || Boolean(children) || Boolean(error);
  return (
    <div className="row accounts-row" data-relay={relay.id}>
      <div className="row-main">
        <RelayMark />
        <div className="row-label">
          <div className="accounts-title-line devices-title" id={titleId}>
            <span className="row-title">{relay.name}</span>
            {!relay.enabled && (
              <span className="accounts-badge devices-badge" data-relay-off="">
                {labels.relayOff}
              </span>
            )}
          </div>
          <div className="row-help selectable devices-relay-urls" data-relay-urls="">
            {relay.urls.join(", ")}
          </div>
          <div className="row-help">{relay.modeText}</div>
          {checked !== null ? (
            <div className="row-help" data-relay-check="">
              {checked}
            </div>
          ) : (
            relay.check && (
              <div className={relay.check.tone === "danger" ? "row-error" : "row-help"} data-relay-check="">
                <Status tone={relay.check.tone}>{relay.check.text}</Status>
              </div>
            )
          )}
        </div>
        <div className="row-control devices-controls accounts-buttons">
          <Button
            type="button"
            className="button"
            data-relay-action="check"
            aria-describedby={titleId}
            disabled={relay.checking || !relay.hasSecret}
            onClick={() => void check()}
          >
            {labels.checkRelay}
          </Button>
          <Button type="button" className="button" data-relay-action="edit" aria-describedby={titleId} onClick={onEdit}>
            {labels.editRelay}
          </Button>
          <Button
            danger
            variant="ghost"
            type="button"
            className="button accounts-ghost-danger"
            data-relay-action="delete"
            aria-describedby={titleId}
            onClick={() => {
              setError(null);
              setConfirming(true);
            }}
          >
            {labels.deleteRelay}
          </Button>
        </div>
      </div>
      {hasExpansion && (
        <div className="accounts-body accounts-body-flush">
          {confirming && (
            <Confirm
              title={labels.deleteRelayTitle}
              body={labels.deleteRelayBody}
              confirm={labels.deleteRelay}
              cancel={labels.cancel}
              onConfirm={() => void remove()}
              onCancel={() => setConfirming(false)}
            />
          )}
          {children}
          <RunError error={error} />
        </div>
      )}
    </div>
  );
}

/** The relay URLs as typed: one per line or comma separated, trimmed, blanks dropped. */
export function relayURLs(text: string): string[] {
  return text
    .split(/[\n,]/)
    .map((url) => url.trim())
    .filter((url) => url !== "");
}

/** Add Relay… (`relay` null) or Edit… of one relay. Credentials are only ever typed here: an empty
 * secret (or username and password) on edit keeps the saved one, so the draft leaves it out. */
function RelayEditor({
  relay,
  labels,
  onDone,
}: {
  relay: DevicesRelay | null;
  labels: DevicesLabels;
  onDone: () => void;
}) {
  const [error, run] = useRun();
  const [name, setName] = useState(relay?.name ?? "");
  const [urls, setUrls] = useState(relay?.urls.join("\n") ?? "");
  const [mode, setMode] = useState<DevicesRelayMode>(relay?.mode ?? labels.modeOptions[0]?.value ?? "shared_secret");
  const [secret, setSecret] = useState("");
  const [username, setUsername] = useState("");
  const [password, setPassword] = useState("");
  const [enabled, setEnabled] = useState(relay?.enabled ?? true);
  const [priority, setPriority] = useState(String(relay?.priority ?? 0));
  const [checked, setChecked] = useState<string | null>(null);
  const enabledId = useId();
  const modeId = useId();
  const urlsHelpId = useId();
  const priorityHelpId = useId();
  const editing = relay !== null;
  const draft = (): DevicesRelayDraft => {
    const out: DevicesRelayDraft = {
      name: name.trim(),
      urls: relayURLs(urls),
      mode,
      enabled,
      priority: Number.parseInt(priority, 10) || 0,
    };
    if (relay) out.id = relay.id;
    if (mode === "shared_secret") {
      if (secret !== "") out.secret = secret;
    } else if (username !== "" || password !== "") {
      out.username = username;
      out.password = password;
    }
    return out;
  };
  const clearSecrets = () => {
    setSecret("");
    setUsername("");
    setPassword("");
  };
  const save = async () => {
    const relayDraft = draft();
    clearSecrets();
    const result = await run({ action: "saveRelay", relay: relayDraft });
    if (!result.error) onDone();
  };
  const check = async () => {
    setChecked(null);
    // On edit the id lets the host use the saved secret when none is typed.
    const relayDraft = draft();
    const result = await run(
      relay ? { action: "checkRelay", id: relay.id, relay: relayDraft } : { action: "checkRelay", relay: relayDraft },
    );
    setChecked(result.text ?? null);
  };
  const keep = editing ? labels.relaySecretKeep : undefined;
  return (
    <form
      className="accounts-form devices-form devices-inline-panel"
      data-relay-editor={relay?.id ?? "new"}
      onSubmit={(event) => {
        event.preventDefault();
        void save();
      }}
    >
      <div className="row-title">{editing ? labels.editRelay : labels.addRelay}</div>
      <label className="devices-field">
        <span className="devices-field-label">{labels.relayName}</span>
        <Input
          className="field"
          type="text"
          data-relay-field="name"
          aria-label={labels.relayName}
          value={name}
          onChange={(event) => setName(event.target.value)}
        />
      </label>
      <label className="devices-field">
        <span className="devices-field-label">{labels.relayURLs}</span>
        <textarea
          className="field devices-urls font-mono"
          data-relay-field="urls"
          aria-label={labels.relayURLs}
          aria-describedby={urlsHelpId}
          rows={3}
          spellCheck={false}
          value={urls}
          onChange={(event) => setUrls(event.target.value)}
        />
        <span className="row-help" id={urlsHelpId}>
          {labels.relayURLsHelp}
        </span>
      </label>
      <div className="devices-field-grid">
        <div className="devices-field" data-relay-field="mode">
          <span className="devices-field-label" id={modeId}>
            {labels.relayMode}
          </span>
          <Select
            value={mode}
            disabled={false}
            labelId={modeId}
            onChange={(value) => setMode(value as DevicesRelayMode)}
          >
            {labels.modeOptions.map((option) => (
              <option key={option.value} value={option.value}>
                {option.title}
              </option>
            ))}
          </Select>
        </div>
        <label className="devices-field">
          <span className="devices-field-label">{labels.relayPriority}</span>
          <Input
            className="field devices-priority"
            type="number"
            step={1}
            data-relay-field="priority"
            aria-label={labels.relayPriority}
            aria-describedby={priorityHelpId}
            value={priority}
            onChange={(event) => setPriority(event.target.value)}
          />
          <span className="row-help" id={priorityHelpId}>
            {labels.relayPriorityHelp}
          </span>
        </label>
      </div>
      {mode === "shared_secret" ? (
        <label className="devices-field">
          <span className="devices-field-label">{labels.relaySecret}</span>
          <Input
            className="field"
            type="password"
            autoComplete="off"
            data-relay-field="secret"
            aria-label={labels.relaySecret}
            placeholder={keep}
            value={secret}
            onChange={(event) => setSecret(event.target.value)}
          />
        </label>
      ) : (
        <div className="devices-field-grid">
          <label className="devices-field">
            <span className="devices-field-label">{labels.relayUsername}</span>
            <Input
              className="field"
              type="text"
              autoComplete="off"
              spellCheck={false}
              data-relay-field="username"
              aria-label={labels.relayUsername}
              placeholder={keep}
              value={username}
              onChange={(event) => setUsername(event.target.value)}
            />
          </label>
          <label className="devices-field">
            <span className="devices-field-label">{labels.relayPassword}</span>
            <Input
              className="field"
              type="password"
              autoComplete="off"
              data-relay-field="password"
              aria-label={labels.relayPassword}
              placeholder={keep}
              value={password}
              onChange={(event) => setPassword(event.target.value)}
            />
          </label>
        </div>
      )}
      <div className="devices-field devices-field-inline" data-relay-field="enabled">
        <span className="devices-field-label" id={enabledId}>
          {labels.relayEnabled}
        </span>
        <Switch checked={enabled} disabled={false} labelId={enabledId} onToggle={setEnabled} />
      </div>
      {checked !== null && (
        <div className="row-help" data-relay-check="">
          {checked}
        </div>
      )}
      <RunError error={error} />
      <div className="accounts-buttons">
        <Button
          type="submit"
          variant="solid"
          className="button accounts-primary-btn"
          data-relay-action="save"
          disabled={name.trim() === "" || relayURLs(urls).length === 0}
        >
          {labels.save}
        </Button>
        <Button
          type="button"
          className="button"
          data-relay-action="checkDraft"
          disabled={relayURLs(urls).length === 0}
          onClick={() => void check()}
        >
          {labels.checkRelay}
        </Button>
        <Button type="button" className="button" data-relay-action="cancel" onClick={onDone}>
          {labels.cancel}
        </Button>
      </div>
    </form>
  );
}

function HistoryGroup({ state }: { state: DevicesState }) {
  const { labels } = state;
  const columns = labels.historyColumns;
  return (
    <section className="group" data-devices-group="history">
      <h3 className="group-title">{labels.historySection}</h3>
      {state.history.length === 0 ? (
        <div className="rows">
          <div className="row">
            <div className="row-help" data-devices-empty="history">
              {labels.historyEmpty}
            </div>
          </div>
        </div>
      ) : (
        <div className="rows devices-history-scroll">
          <table className="devices-history devices-history-fixed">
            {/* Fixed columns keep the table inside its card at any page width. */}
            <colgroup>
              <col className="devices-col-time" />
              <col className="devices-col-event" />
              <col className="devices-col-device" />
              <col className="devices-col-device" />
              <col className="devices-col-scope" />
              <col className="devices-col-detail" />
              <col className="devices-col-duration" />
            </colgroup>
            <thead>
              <tr>
                <th scope="col">{columns.time}</th>
                <th scope="col">{columns.event}</th>
                <th scope="col">{columns.device}</th>
                <th scope="col">{columns.host}</th>
                <th scope="col">{columns.scope}</th>
                <th scope="col">{columns.detail}</th>
                <th scope="col">{columns.duration}</th>
              </tr>
            </thead>
            <tbody>
              {state.history.map((row) => (
                <tr key={row.id} data-history={row.id}>
                  <td className="devices-time">{row.time}</td>
                  <td>
                    <span className="devices-pill" data-tone={row.tone} data-event={row.event}>
                      {row.eventText}
                    </span>
                  </td>
                  <td className="devices-wrap">{row.device}</td>
                  <td className="devices-wrap">{row.host}</td>
                  <td>{row.scope}</td>
                  <td className="devices-wrap devices-detail">{row.detail}</td>
                  <td className="devices-nowrap">{row.duration}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </section>
  );
}
