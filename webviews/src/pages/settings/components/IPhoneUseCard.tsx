// Settings > iPhone Use, its own page (plans/cmux-next/iphone-use.md): what agents may do with the
// real iPhones connected to this Mac (simulators are Computer Use's). The card draws the mode (the schema row `iphoneUse.mode`,
// which SectionView does not draw a second time: IPHONE_USE_ROWS) with a plain line per choice, and
// the saved iPhone approvals from the host lists' `iphone_use`, live through
// cmux.settings.host.changed, each with Forget, which runs the app action `phone.approval.forget`.
// The Bluetooth status row shows the connected iPhone and its one next step (or Ready), with Allow
// Bluetooth (the app action `phone.allowBluetooth`) when that is the step (then progress while its answer is read,
// `busy`), and under it the whole setup as a
// checklist (owner 2026-12-14: one line alone left people unsure what comes next): each step done, now, still to
// come, or one cmux can't read (AssistiveTouch). Still no window and no wizard; no permission rows here.
// Two connections reach the phone: Cable (USB through Xcode, real touches) and Bluetooth. The card draws the setting
// `iphoneUse.connection` (Automatic, Cable, Bluetooth) as a picker, and, once the app has read Cable's checks
// (`status.connection`), one line saying which connection the phone uses and why, then both options with what each
// needs, the one in use marked: Cable with its own checklist, Bluetooth with its status line and checklist.
// Cable also carries the live screen's Camera row (`status.camera`): the helper's grant and one button, Allow Camera
// (macOS asks once) or Open Camera Settings, both the app action `phone.allowCamera`, which runs only on the
// person's own click. Nothing here asks on its own.
import { useId } from "react";
import { Spinner } from "../../../agent-session/acpmux/conversation/Spinner";
import { Button } from "../../../ui/Button";
import { deepEqual, useRowState, useSettingsSelector, useStore } from "../context";
import type {
  IPhoneUseApproval,
  IPhoneUseCamera,
  IPhoneUseConnectionOption,
  IPhoneUseStatus,
  IPhoneUseStep,
} from "../ops";
import { rowsByKey } from "../schema";
import { t, text } from "../strings";
import { RowFrame, RowStatus } from "./SettingRow";
import { IPHONE_USE_CONNECTION, IPHONE_USE_MODE, IPHONE_USE_ROWS } from "../cardRows";
import "../iphoneSteps.css";

export { IPHONE_USE_CONNECTION, IPHONE_USE_MODE, IPHONE_USE_ROWS };

/** The modes in the order the picker lists them: most access first. */
export const IPHONE_USE_MODES = ["fullAccess", "approvedPhones", "askEveryTime", "off"] as const;
/** The connections in the order the picker lists them: the default first. */
export const IPHONE_USE_CONNECTIONS = ["automatic", "cable", "bluetooth"] as const;

/** The mode: one radio per mode, each with its plain line. */
function ModePicker({ focused }: { focused: boolean }) {
  const store = useStore();
  const row = rowsByKey.get(IPHONE_USE_MODE);
  const state = useRowState(IPHONE_USE_MODE);
  const labelId = useId();
  if (!row) return null;
  const disabled = !state.connected || !state.readable || state.managed !== null;
  const titles = new Map((row.choices ?? []).map((choice) => [choice.value, text(choice.title)]));
  return (
    <RowFrame settingKey={row.key} kind="iphone-use-mode" state={state}>
      <div className="row-main computer-use-mode-main">
        <div className="row-label">
          <div className="row-title" id={labelId}>
            {text(row.title)}
          </div>
          {row.help && <div className="row-help">{text(row.help)}</div>}
          <RowStatus settingKey={row.key} state={state} />
        </div>
      </div>
      <fieldset className="computer-use-modes" aria-labelledby={labelId} data-focused={focused ? "" : undefined}>
        {IPHONE_USE_MODES.map((mode) => (
          <label
            key={mode}
            className="computer-use-mode"
            data-iphone-mode={mode}
            data-checked={state.value === mode ? "" : undefined}
          >
            <input
              type="radio"
              name={`${labelId}-mode`}
              aria-label={titles.get(mode) ?? mode}
              value={mode}
              checked={state.value === mode}
              disabled={disabled}
              onChange={() => void store.set(row.key, mode)}
            />
            <span className="computer-use-mode-text">
              <span className="computer-use-mode-title">{titles.get(mode) ?? mode}</span>
              <span className="row-help">{t(`settingsWindow.iphoneUse.mode.${mode}.line`)}</span>
            </span>
          </label>
        ))}
      </fieldset>
    </RowFrame>
  );
}

/** The connection: Automatic, Cable or Bluetooth, each with its plain line. */
function ConnectionPicker({ focused }: { focused: boolean }) {
  const store = useStore();
  const row = rowsByKey.get(IPHONE_USE_CONNECTION);
  const state = useRowState(IPHONE_USE_CONNECTION);
  const labelId = useId();
  if (!row) return null;
  const disabled = !state.connected || !state.readable || state.managed !== null;
  const titles = new Map((row.choices ?? []).map((choice) => [choice.value, text(choice.title)]));
  const value = state.value ?? row.default ?? "automatic";
  return (
    <RowFrame settingKey={row.key} kind="iphone-use-connection" state={state}>
      <div className="row-main computer-use-mode-main">
        <div className="row-label">
          <div className="row-title" id={labelId}>
            {text(row.title)}
          </div>
          {row.help && <div className="row-help">{text(row.help)}</div>}
          <RowStatus settingKey={row.key} state={state} />
        </div>
      </div>
      <fieldset className="computer-use-modes" aria-labelledby={labelId} data-focused={focused ? "" : undefined}>
        {IPHONE_USE_CONNECTIONS.map((connection) => (
          <label
            key={connection}
            className="computer-use-mode"
            data-iphone-connection={connection}
            data-checked={value === connection ? "" : undefined}
          >
            <input
              type="radio"
              name={`${labelId}-connection`}
              aria-label={titles.get(connection) ?? connection}
              value={connection}
              checked={value === connection}
              disabled={disabled}
              onChange={() => void store.set(row.key, connection)}
            />
            <span className="computer-use-mode-text">
              <span className="computer-use-mode-title">{titles.get(connection) ?? connection}</span>
              <span className="row-help">{t(`settingsWindow.iphoneUse.connection.${connection}.line`)}</span>
            </span>
          </label>
        ))}
      </fieldset>
    </RowFrame>
  );
}

/** Saved iPhone Approvals: each phone's saved answer, with Forget. */
function Approvals({
  approvals,
  forget,
  disabled,
}: {
  approvals: IPhoneUseApproval[];
  forget: (phone: string) => void;
  disabled: boolean;
}) {
  const labelId = useId();
  return (
    <div className="row" data-iphone-approvals="" tabIndex={-1}>
      <div className="row-main">
        <div className="row-label">
          <div className="row-title" id={labelId}>
            {t("settingsWindow.iphoneUse.approvals")}
          </div>
          <div className="row-help">
            {approvals.length === 0
              ? t("settingsWindow.computerUse.approvalsEmpty")
              : t("settingsWindow.iphoneUse.approvals.help")}
          </div>
        </div>
      </div>
      {approvals.length > 0 && (
        <ul className="computer-use-list" aria-labelledby={labelId}>
          {approvals.map((approval) => (
            <li key={approval.phone_id} className="computer-use-list-row" data-iphone-approval={approval.phone_id}>
              <span className="computer-use-app">
                <span className="computer-use-app-name">{approval.name}</span>
                <span className="computer-use-app-id" data-iphone-decision={approval.decision}>
                  {t(`settingsWindow.computerUse.approval.${approval.decision === "always" ? "always" : "never"}`)}
                </span>
              </span>
              <span className="computer-use-approval-controls">
                <Button
                  type="button"
                  className="button"
                  data-iphone-forget={approval.phone_id}
                  aria-label={`${t("settingsWindow.computerUse.forget")} ${approval.name}`}
                  disabled={disabled}
                  onClick={() => forget(approval.phone_id)}
                >
                  {t("settingsWindow.computerUse.forget")}
                </Button>
              </span>
            </li>
          ))}
        </ul>
      )}
    </div>
  );
}

/** The setup checklist: every step in order, the current one marked, each with its one how-to line. */
function Steps({ steps, label }: { steps: IPhoneUseStep[]; label?: string }) {
  const labelId = useId();
  return (
    <div className="iphone-steps">
      <div className="iphone-steps-title" id={labelId}>
        {label ?? t("settingsWindow.iphoneUse.steps")}
      </div>
      <ol className="iphone-steps-list" aria-labelledby={labelId}>
        {steps.map((step) => (
          <li
            key={step.id}
            className="iphone-step"
            data-iphone-step={step.id}
            data-state={step.state}
            aria-current={step.state === "current" ? "step" : undefined}
          >
            <span className="iphone-step-mark" aria-label={t(`settingsWindow.iphoneUse.step.${step.state}`)}>
              {step.state === "done" ? "✓" : step.state === "unknown" ? "?" : ""}
            </span>
            <span className="iphone-step-text">
              <span className="iphone-step-title">{step.title}</span>
              <span className="row-help iphone-step-detail">{step.detail}</span>
            </span>
          </li>
        ))}
      </ol>
    </div>
  );
}

/** The Bluetooth status line, with progress while Allow Bluetooth's answer is read. */
function BluetoothLine({ status }: { status: IPhoneUseStatus }) {
  return (
    <div className="row-help iphone-status-line" data-iphone-status-line="" aria-busy={status.busy || undefined}>
      {status.busy && <Spinner size={12} loading className="iphone-status-spinner" />}
      {status.line}
    </div>
  );
}

/** Allow Bluetooth (the app action `phone.allowBluetooth`), only when that is the step. */
function AllowBluetooth({
  status,
  disabled,
  describedBy,
}: {
  status: IPhoneUseStatus;
  disabled: boolean;
  describedBy: string;
}) {
  const store = useStore();
  if (!status.allow_bluetooth) return null;
  return (
    <Button
      type="button"
      className="button"
      data-iphone-allow-bluetooth=""
      aria-describedby={describedBy}
      disabled={disabled}
      onClick={() => void store.runAction("phone.allowBluetooth", {})}
    >
      {t("settingsWindow.iphoneUse.allowBluetooth")}
    </Button>
  );
}

/** The live screen's Camera row: its line (progress while macOS's dialog is open) and Allow Camera or Open Camera
 * Settings (the app action `phone.allowCamera`, the person's own click). */
function CameraRow({ camera, disabled }: { camera: IPhoneUseCamera; disabled: boolean }) {
  const store = useStore();
  const titleId = useId();
  return (
    <div
      className="iphone-camera"
      data-iphone-camera={camera.state}
      data-ready={camera.ready ? "" : undefined}
      aria-labelledby={titleId}
      role="group"
    >
      <div className="iphone-connection-option-label">
        <div className="iphone-step-title" id={titleId}>
          {camera.title}
        </div>
        <div className="row-help iphone-status-line" data-iphone-camera-line="" aria-busy={camera.busy || undefined}>
          {camera.busy && <Spinner size={12} loading className="iphone-status-spinner" />}
          {camera.line}
        </div>
      </div>
      {camera.button && camera.button_title && (
        <Button
          type="button"
          className="button"
          data-iphone-camera-button={camera.button}
          aria-describedby={titleId}
          disabled={disabled}
          onClick={() => void store.runAction("phone.allowCamera", {})}
        >
          {camera.button_title}
        </Button>
      )}
    </div>
  );
}

/** One connection: its title (marked when in use), what it needs, and its checklist. Bluetooth's also carries its
 * status line and Allow Bluetooth; Cable's the live screen's Camera row. */
function ConnectionOption({
  option,
  status,
  disabled,
}: {
  option: IPhoneUseConnectionOption;
  status: IPhoneUseStatus;
  disabled: boolean;
}) {
  const titleId = useId();
  const bluetooth = option.id === "bluetooth";
  const steps = bluetooth ? status.steps : option.steps;
  return (
    <section
      className="iphone-connection-option"
      data-iphone-connection-option={option.id}
      data-active={option.active ? "" : undefined}
      data-ready={option.ready ? "" : undefined}
      aria-labelledby={titleId}
    >
      <div className="iphone-connection-option-head">
        <div className="iphone-connection-option-label">
          <div className="iphone-connection-option-title" id={titleId}>
            {option.title}
            {option.active && (
              <span className="iphone-connection-active" data-iphone-connection-active="">
                {t("settingsWindow.iphoneUse.connection.active")}
              </span>
            )}
          </div>
          <div className="row-help iphone-connection-needs">{option.needs}</div>
          {bluetooth && <BluetoothLine status={status} />}
        </div>
        {bluetooth && <AllowBluetooth status={status} disabled={disabled} describedBy={titleId} />}
      </div>
      {steps && steps.length > 0 && <Steps steps={steps} label={option.title} />}
      {option.id === "cable" && status.camera && <CameraRow camera={status.camera} disabled={disabled} />}
    </section>
  );
}

/** The status: the connected iPhone's name and, once Cable's checks are read, which connection it uses and why with
 * both options; before that (or from an older app), the Bluetooth line, Allow Bluetooth and its checklist alone. */
function StatusRow({ status, disabled }: { status: IPhoneUseStatus | null | undefined; disabled: boolean }) {
  const labelId = useId();
  if (!status) return null;
  const connection = status.connection;
  return (
    <div
      className="row"
      data-iphone-status=""
      data-iphone-ready={status.ready ? "" : undefined}
      data-iphone-connection-active-id={connection?.active}
      tabIndex={-1}
    >
      <div className="row-main">
        <div className="row-label">
          <div className="row-title" id={labelId}>
            {status.phone_name ?? t("settingsWindow.iphoneUse.status.none")}
          </div>
          {connection ? (
            <div
              className="row-help iphone-connection-line"
              data-iphone-connection-line=""
              data-reason={connection.reason}
            >
              {connection.line}
            </div>
          ) : (
            <BluetoothLine status={status} />
          )}
        </div>
        {!connection && <AllowBluetooth status={status} disabled={disabled} describedBy={labelId} />}
      </div>
      {connection ? (
        <div className="iphone-connection-options">
          {connection.options.map((option) => (
            <ConnectionOption key={option.id} option={option} status={status} disabled={disabled} />
          ))}
        </div>
      ) : (
        status.steps && status.steps.length > 0 && <Steps steps={status.steps} />
      )}
    </div>
  );
}

export function IPhoneUseCard({ focus = null }: { focus?: string | null }) {
  const store = useStore();
  // Only iPhone Use's part of the host state: a write elsewhere on the page does not render the card.
  const iphoneUse = useSettingsSelector((s) => s.host?.iphone_use, deepEqual);
  const mode = useRowState(IPHONE_USE_MODE);
  const approvals = iphoneUse?.approvals ?? [];
  const forget = (phone: string) => void store.runAction("phone.approval.forget", { phone });
  return (
    <section className="group" data-card="iphone-use" data-iphone-mode-value={String(mode.value ?? "")}>
      <div className="rows">
        <ModePicker focused={focus === IPHONE_USE_MODE} />
        <ConnectionPicker focused={focus === IPHONE_USE_CONNECTION} />
        <StatusRow status={iphoneUse?.status} disabled={!mode.connected} />
        <Approvals approvals={approvals} forget={forget} disabled={!mode.connected} />
      </div>
    </section>
  );
}
